import Foundation

/// A repository with at least one environment that asks for a reviewer.
struct ProtectedRepository: Equatable, Sendable {
    var name: String
    var environments: [String]
}

/// Per account and organization: the repositories with a reviewer-protected environment,
/// and when the last approval check failed.
actor DeploymentCheckState {
    /// Environment settings change rarely, so a listing is reused for an hour.
    static let listingMaxAge: TimeInterval = 3_600
    /// A failing check is not retried on every refresh, because a retry may page through
    /// every repository's environments again.
    static let retryDelay: TimeInterval = 900
    private var listings: [String: (fetchedAt: Date, repositories: [ProtectedRepository])] = [:]
    private var failures: [String: Date] = [:]

    static func key(login: String, organization: String) -> String {
        "\(login.lowercased())@\(organization.lowercased())"
    }

    func repositories(_ key: String, now: Date) -> [ProtectedRepository]? {
        guard let listing = listings[key], listing.fetchedAt <= now,
              now.timeIntervalSince(listing.fetchedAt) < Self.listingMaxAge else { return nil }
        return listing.repositories
    }

    func store(_ repositories: [ProtectedRepository], key: String, at date: Date) {
        listings[key] = (date, repositories)
    }

    func forgetRepositories(_ key: String) { listings[key] = nil }

    func isBackingOff(_ key: String, now: Date) -> Bool {
        guard let failedAt = failures[key] else { return false }
        return failedAt <= now && now.timeIntervalSince(failedAt) < Self.retryDelay
    }

    func failed(_ key: String, at date: Date) { failures[key] = date }
    func succeeded(_ key: String) { failures[key] = nil }
}

extension GitHubService {
    static let repositoriesPerQuery = 20
    static let deploymentsPerQuery = 20
    /// The GitHub Actions app on github.com. Its check suites are workflow runs.
    static let actionsAppID = 15368

    /// Approvals must not hold back the pull request lists, so a failure becomes a warning.
    func deploymentCheck(scope: RepositoryScope, login: String) async -> (deployments: [PendingDeployment], warning: ReviewWarning?) {
        do { return (try await pendingDeployments(scope: scope, login: login), nil) }
        catch { return ([], ReviewWarning(reason: .deploymentsUnavailable)) }
    }

    /// Runs in `scope` that wait for the viewer's approval. GitHub records a waiting job as a
    /// deployment in the WAITING state, so only repositories with a protected environment are
    /// checked, and only waiting deployments are followed to their workflow runs.
    func pendingDeployments(scope: RepositoryScope, login: String) async throws -> [PendingDeployment] {
        let key = DeploymentCheckState.key(login: login, organization: scope.organization)
        let now = clock()
        if await deploymentState.isBackingOff(key, now: now) { throw ReviewError.deploymentsUnavailable }
        do {
            let result = try await findPendingDeployments(scope: scope, key: key, now: now)
            await deploymentState.succeeded(key)
            return result
        } catch {
            if !Task.isCancelled { await deploymentState.failed(key, at: now) }
            throw error
        }
    }

    private func findPendingDeployments(scope: RepositoryScope, key: String, now: Date) async throws -> [PendingDeployment] {
        let candidates = try await protectedRepositories(organization: scope.organization, key: key, now: now)
            .filter { scope.contains(owner: scope.organization, name: $0.name) }
        var waiting = Set<String>()
        do {
            for chunk in candidates.chunked(into: Self.repositoriesPerQuery) {
                try Task.checkCancellation()
                waiting.formUnion(try await waitingDeploymentIDs(owner: scope.organization, repositories: chunk))
            }
        } catch {
            // A renamed or deleted repository keeps failing here until the listing is rebuilt.
            await deploymentState.forgetRepositories(key)
            throw error
        }
        var result: [String: PendingDeployment] = [:]
        for chunk in waiting.sorted().chunked(into: Self.deploymentsPerQuery) {
            try Task.checkCancellation()
            for deployment in try await approvals(deploymentIDs: chunk)
            where scope.contains(owner: deployment.repositoryOwner, name: deployment.repository) {
                result[deployment.id] = deployment
            }
        }
        return result.values.sorted {
            $0.waitingSince == $1.waitingSince ? $0.id < $1.id : $0.waitingSince > $1.waitingSince
        }
    }

    func protectedRepositories(organization: String, key: String, now: Date) async throws -> [ProtectedRepository] {
        if let cached = await deploymentState.repositories(key, now: now) { return cached }
        var variables = ["organization": organization]
        var result: [ProtectedRepository] = []
        var cursors = Set<String>()
        while true {
            try Task.checkCancellation()
            let response: ProtectedEnvironmentsResponse = try await execute(Self.protectedEnvironmentsQuery, variables)
            guard let repositories = response.organization?.repositories else { throw ReviewError.organizationUnavailable }
            for repository in repositories.values where !repository.isArchived {
                let environments = try await allEnvironments(owner: organization, repository: repository.name,
                                                             first: repository.environments)
                let protected = environments
                    .filter { $0.protectionRules.values.contains { $0.type == "REQUIRED_REVIEWERS" } }
                    .map(\.name)
                if !protected.isEmpty { result.append(ProtectedRepository(name: repository.name, environments: protected)) }
            }
            guard repositories.pageInfo.hasNextPage else { break }
            guard let cursor = repositories.pageInfo.endCursor, cursors.insert(cursor).inserted else {
                throw ReviewError.invalidResponse
            }
            variables["cursor"] = cursor
        }
        await deploymentState.store(result, key: key, at: now)
        return result
    }

    /// Preview environments can number in the hundreds; page through them so a protected
    /// environment is never missed and every check can filter by environment name.
    private func allEnvironments(owner: String, repository: String,
                                 first: Connection<EnvironmentNode>) async throws -> [EnvironmentNode] {
        var environments = first.values
        var page = first.pageInfo
        var cursors = Set<String>()
        while page.hasNextPage {
            try Task.checkCancellation()
            guard let cursor = page.endCursor, cursors.insert(cursor).inserted else { throw ReviewError.invalidResponse }
            let response: MoreEnvironmentsResponse = try await execute(Self.moreEnvironmentsQuery,
                                                                       ["owner": owner, "name": repository, "cursor": cursor])
            guard let connection = response.repository?.environments else { throw ReviewError.invalidResponse }
            environments += connection.values
            page = connection.pageInfo
        }
        return environments
    }

    /// Names travel as variables, never inside the query text.
    private func waitingDeploymentIDs(owner: String, repositories: [ProtectedRepository]) async throws -> [String] {
        var variables = ["owner": owner]
        var declarations = ["$owner: String!"]
        var fields: [String] = []
        for (index, repository) in repositories.enumerated() {
            variables["n\(index)"] = repository.name
            declarations.append("$n\(index): String!")
            let references = repository.environments.enumerated().map { offset, name in
                let variable = "e\(index)_\(offset)"
                variables[variable] = name
                declarations.append("$\(variable): String!")
                return "$\(variable)"
            }
            fields.append("r\(index): repository(owner: $owner, name: $n\(index)) { deployments(first: 50, environments: [\(references.joined(separator: ", "))], orderBy: {field: CREATED_AT, direction: DESC}) { nodes { id state } } }")
        }
        let query = "query WaitingDeployments(\(declarations.joined(separator: ", "))) {\n\(fields.joined(separator: "\n"))\n}"
        let response: [String: WaitingRepository?] = try await execute(query, variables)
        return response.values.compactMap { $0 }.flatMap(\.deployments.values)
            .filter { $0.state == "WAITING" }.map(\.id)
    }

    private func approvals(deploymentIDs: [String]) async throws -> [PendingDeployment] {
        var variables: [String: String] = [:]
        var declarations: [String] = []
        for (index, id) in deploymentIDs.enumerated() {
            variables["d\(index)"] = id
            declarations.append("$d\(index): ID!")
        }
        let references = deploymentIDs.indices.map { "$d\($0)" }.joined(separator: ", ")
        let query = """
        query DeploymentApprovals(\(declarations.joined(separator: ", "))) {
          nodes(ids: [\(references)]) { \(Self.approvalFields) }
        }
        """
        let response: ApprovalsResponse = try await execute(query, variables)
        var result: [PendingDeployment] = []
        for case let deployment? in response.nodes {
            guard let environment = deployment.environment, let createdAt = deployment.createdAt,
                  let repository = deployment.repository else { continue }
            for run in (deployment.commit?.checkSuites?.values ?? []).compactMap(\.workflowRun) {
                // A run can wait on several environments; this deployment stands for one of them.
                for request in run.pendingDeploymentRequests.values
                where request.currentUserCanApprove && request.environment.name.caseInsensitiveCompare(environment) == .orderedSame {
                    guard let runID = run.databaseId else { continue }
                    // Only follow trusted GitHub URLs when a user opens a row.
                    guard run.url.scheme == "https", run.url.host == "github.com" else { throw ReviewError.invalidResponse }
                    result.append(PendingDeployment(runID: runID, runNumber: run.runNumber, workflow: run.workflow.name,
                                                    title: run.displayTitle ?? run.workflow.name,
                                                    environment: request.environment.name, url: run.url,
                                                    repository: repository.name, repositoryOwner: repository.owner.login,
                                                    isPrivate: repository.isPrivate, waitingSince: createdAt))
                }
            }
        }
        return result
    }

    struct EnvironmentNode: Decodable, Sendable {
        var name: String
        var protectionRules: Nodes<Rule>
        struct Rule: Decodable, Sendable { var type: String }
    }
    private struct ProtectedEnvironmentsResponse: Decodable, Sendable {
        var organization: Organization?
        struct Organization: Decodable, Sendable { var repositories: Connection<RepositoryEnvironments> }
        struct RepositoryEnvironments: Decodable, Sendable {
            var name: String
            var isArchived: Bool
            var environments: Connection<EnvironmentNode>
        }
    }
    private struct MoreEnvironmentsResponse: Decodable, Sendable {
        var repository: Repository?
        struct Repository: Decodable, Sendable { var environments: Connection<EnvironmentNode> }
    }
    private struct WaitingRepository: Decodable, Sendable {
        var deployments: Nodes<Deployment>
        struct Deployment: Decodable, Sendable { var id: String; var state: String? }
    }
    private struct ApprovalsResponse: Decodable, Sendable {
        var nodes: [Deployment?]
        /// Every field is optional: a node of another type decodes as an empty object.
        struct Deployment: Decodable, Sendable {
            var environment: String?
            var createdAt: Date?
            var repository: RepositoryInfo?
            var commit: Commit?
        }
        struct Commit: Decodable, Sendable { var checkSuites: Nodes<CheckSuite>? }
        struct CheckSuite: Decodable, Sendable { var workflowRun: Run? }
        struct Run: Decodable, Sendable {
            var databaseId: Int?
            var runNumber: Int
            var displayTitle: String?
            var url: URL
            var workflow: Workflow
            var pendingDeploymentRequests: Nodes<Request>
        }
        struct Workflow: Decodable, Sendable { var name: String }
        struct Request: Decodable, Sendable {
            var currentUserCanApprove: Bool
            var environment: Environment
        }
        struct Environment: Decodable, Sendable { var name: String }
    }

    private static let environmentFields = """
    nodes { name protectionRules(first: 20) { nodes { type } } }
    pageInfo { hasNextPage endCursor }
    """
    private static let protectedEnvironmentsQuery = """
    query ProtectedEnvironments($organization: String!, $cursor: String) {
      organization(login: $organization) {
        repositories(first: 50, after: $cursor, orderBy: {field: NAME, direction: ASC}) {
          nodes { name isArchived environments(first: 25) { \(environmentFields) } }
          pageInfo { hasNextPage endCursor }
        }
      }
    }
    """
    private static let moreEnvironmentsQuery = """
    query MoreEnvironments($owner: String!, $name: String!, $cursor: String!) {
      repository(owner: $owner, name: $name) { environments(first: 100, after: $cursor) { \(environmentFields) } }
    }
    """
    private static let approvalFields = """
    ... on Deployment {
      environment createdAt
      repository { name isPrivate owner { login } }
      commit { checkSuites(last: 100, filterBy: {appId: \(actionsAppID)}) { nodes { workflowRun {
        databaseId runNumber displayTitle url workflow { name }
        pendingDeploymentRequests(first: 10) { nodes { currentUserCanApprove environment { name } } }
      } } } }
    }
    """
}

private extension Array {
    func chunked(into size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}
