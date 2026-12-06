import Foundation

/// A repository with at least one environment that asks for a reviewer.
struct ProtectedRepository: Equatable, Sendable {
    var name: String
    var environments: [String]
}

/// Per account and organization: the repositories with a reviewer-protected environment,
/// and when the listing or the approval check last failed.
actor DeploymentCheckState {
    /// Environment settings change rarely, so a listing is reused for an hour.
    static let listingMaxAge: TimeInterval = 3_600
    /// Failures are not retried on every refresh, because a retry may page through every
    /// repository's environments again.
    static let retryDelay: TimeInterval = 900

    enum Listing: Equatable, Sendable {
        /// `rebuildFailed`: the listing is due for a rebuild that failed, so it may miss newly
        /// protected environments.
        case ready([ProtectedRepository], fetchedAt: Date, rebuildFailed: Bool)
        /// The first listing is still being built.
        case building
        case failed
    }

    private var listings: [String: (fetchedAt: Date, repositories: [ProtectedRepository])] = [:]
    private var listingFailures: [String: Date] = [:]
    private var checkFailures: [String: Date] = [:]
    private var builds: [String: Task<Void, Never>] = [:]

    static func key(login: String, organization: String) -> String {
        "\(login.lowercased())@\(organization.lowercased())"
    }

    /// The listing to check with. A missing or hour-old listing is rebuilt in the background,
    /// so a large organization never holds back the pull request lists. Until a rebuild
    /// finishes, the previous listing is used.
    func listing(_ key: String, now: Date, clock: @escaping @Sendable () -> Date,
                 build: @escaping @Sendable () async throws -> [ProtectedRepository]) -> Listing {
        let current = listings[key]
        let isDue = current.map { !Self.isRecent($0.fetchedAt, now: now, within: Self.listingMaxAge) } ?? true
        let recentlyFailed = listingFailures[key].map { Self.isRecent($0, now: now, within: Self.retryDelay) } ?? false
        if isDue, !recentlyFailed, builds[key] == nil {
            // Not tied to the refresh: a cancelled refresh does not discard the work.
            builds[key] = Task {
                do {
                    let repositories = try await build()
                    self.finishBuild(key, repositories: repositories, at: clock())
                } catch {
                    if Task.isCancelled { self.builds[key] = nil }
                    else { self.finishBuild(key, repositories: nil, at: clock()) }
                }
            }
        }
        // The last build failed until one succeeds, including while a retry is running.
        let rebuildFailed = isDue && listingFailures[key] != nil
        if let current { return .ready(current.repositories, fetchedAt: current.fetchedAt, rebuildFailed: rebuildFailed) }
        return recentlyFailed ? .failed : .building
    }

    private func finishBuild(_ key: String, repositories: [ProtectedRepository]?, at date: Date) {
        builds[key] = nil
        if let repositories {
            listings[key] = (date, repositories)
            listingFailures[key] = nil
        } else {
            listingFailures[key] = date
        }
    }

    /// A repository in the listing is gone: rebuild, still using the listing meanwhile. Only
    /// the listing that was checked is expired, not one a rebuild has just replaced it with.
    func expireListing(_ key: String, fetchedAt: Date) {
        guard listings[key]?.fetchedAt == fetchedAt else { return }
        listings[key]?.fetchedAt = .distantPast
    }

    /// Stops listings in progress while auto-refresh is off.
    func cancelBuilds() {
        for build in builds.values { build.cancel() }
    }

    func isBackingOff(_ key: String, now: Date) -> Bool {
        checkFailures[key].map { Self.isRecent($0, now: now, within: Self.retryDelay) } ?? false
    }

    func checkFailed(_ key: String, at date: Date) { checkFailures[key] = date }
    func checkSucceeded(_ key: String) { checkFailures[key] = nil }

    /// Waits for background listings; tests use it to observe a finished build.
    func waitForBuilds() async {
        for build in Array(builds.values) { await build.value }
    }

    /// A date up to a minute after `now` counts as recent: callers read the clock before
    /// entering the actor, and a build may record a later time in between. A larger gap
    /// means the clock moved back, and must not pause checks until it catches up.
    private static func isRecent(_ date: Date, now: Date, within interval: TimeInterval) -> Bool {
        let age = now.timeIntervalSince(date)
        return age > -60 && age < interval
    }
}

extension GitHubService {
    static let repositoriesPerQuery = 20
    static let deploymentsPerQuery = 10
    /// The GitHub Actions app on github.com. Its check suites are workflow runs.
    static let actionsAppID = 15368

    /// Approvals must not hold back the pull request lists, so a failure becomes a warning.
    /// So does an outdated listing, which may miss newly protected environments.
    func deploymentCheck(scope: RepositoryScope, login: String) async -> (deployments: [PendingDeployment], warning: ReviewWarning?) {
        do {
            let result = try await pendingDeployments(scope: scope, login: login)
            return (result.deployments, result.listingOutdated ? ReviewWarning(reason: .deploymentsOutdated) : nil)
        } catch {
            return ([], ReviewWarning(reason: .deploymentsUnavailable))
        }
    }

    /// Runs in `scope` that wait for the viewer's approval. GitHub records a waiting job as a
    /// deployment in the WAITING state, so only repositories with a protected environment are
    /// checked, and only waiting deployments are followed to their workflow runs.
    func pendingDeployments(scope: RepositoryScope, login: String) async throws -> (deployments: [PendingDeployment], listingOutdated: Bool) {
        let key = DeploymentCheckState.key(login: login, organization: scope.organization)
        if await deploymentState.isBackingOff(key, now: clock()) { throw ReviewError.deploymentsUnavailable }
        let organization = scope.organization
        let listing = await deploymentState.listing(key, now: clock(), clock: clock) { [self] in
            try await listProtectedRepositories(organization: organization)
        }
        switch listing {
        case let .ready(repositories, fetchedAt, rebuildFailed):
            do {
                let result = try await check(scope: scope, key: key, repositories: repositories, fetchedAt: fetchedAt)
                await deploymentState.checkSucceeded(key)
                return (result, rebuildFailed)
            } catch {
                if !Task.isCancelled, !(error is CancellationError) { await deploymentState.checkFailed(key, at: clock()) }
                throw error
            }
        // Approvals appear once the first listing is ready.
        case .building: return ([], false)
        case .failed: throw ReviewError.deploymentsUnavailable
        }
    }

    public func cancelBackgroundWork() async { await deploymentState.cancelBuilds() }

    private func check(scope: RepositoryScope, key: String, repositories: [ProtectedRepository],
                       fetchedAt: Date) async throws -> [PendingDeployment] {
        let candidates = repositories.filter { scope.contains(owner: scope.organization, name: $0.name) }
        var waiting = Set<String>()
        var missingRepository = false
        for chunk in candidates.chunked(into: Self.repositoriesPerQuery) {
            try Task.checkCancellation()
            let found = try await waitingDeploymentIDs(owner: scope.organization, repositories: chunk)
            waiting.formUnion(found.ids)
            missingRepository = missingRepository || found.missingRepository
        }
        if missingRepository { await deploymentState.expireListing(key, fetchedAt: fetchedAt) }
        var result: [String: PendingDeployment] = [:]
        for chunk in waiting.sorted().chunked(into: Self.deploymentsPerQuery) {
            try Task.checkCancellation()
            for deployment in try await approvals(deploymentIDs: chunk)
            where scope.contains(owner: deployment.repositoryOwner, name: deployment.repository) {
                // Several waiting deployments can lead to one run and environment (re-runs, other
                // workflows on the commit). The run has waited since the earliest of them.
                if let existing = result[deployment.id], existing.waitingSince <= deployment.waitingSince { continue }
                result[deployment.id] = deployment
            }
        }
        return result.values.sorted {
            $0.waitingSince == $1.waitingSince ? $0.id < $1.id : $0.waitingSince > $1.waitingSince
        }
    }

    func listProtectedRepositories(organization: String) async throws -> [ProtectedRepository] {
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

    /// Names travel as variables, never inside the query text. A renamed or deleted repository
    /// comes back as null and is skipped, so the others are still checked.
    private func waitingDeploymentIDs(owner: String, repositories: [ProtectedRepository]) async throws -> (ids: [String], missingRepository: Bool) {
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
        let response: [String: WaitingRepository?] = try await execute(query, variables, allowingNotFound: true)
        let found = response.values.compactMap { $0 }
        let ids = found.flatMap(\.deployments.values).filter { $0.state == "WAITING" }.map(\.id)
        return (ids, found.count < repositories.count)
    }

    /// A deployment that disappeared after the previous step comes back as null and is skipped.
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
        let response: ApprovalsResponse = try await execute(query, variables, allowingNotFound: true)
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
      commit { checkSuites(last: 50, filterBy: {appId: \(actionsAppID)}) { nodes { workflowRun {
        databaseId runNumber displayTitle url workflow { name }
        pendingDeploymentRequests(first: 50) { nodes { currentUserCanApprove environment { name } } }
      } } } }
    }
    """
}

private extension Array {
    func chunked(into size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}
