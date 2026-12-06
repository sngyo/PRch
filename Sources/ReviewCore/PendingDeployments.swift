import Foundation

/// A repository with at least one environment that asks for a reviewer.
struct ProtectedRepository: Equatable, Sendable {
    var name: String
    /// Protected environment names, or nil when the repository has more environments than
    /// one page lists. Its deployments are then checked in every environment.
    var environments: [String]?
}

/// Environment settings change rarely. Reuse an organization's listing for an hour instead
/// of paging through every repository's environments on each refresh.
actor ProtectedEnvironmentCache {
    static let maxAge: TimeInterval = 3_600
    private var entries: [String: (fetchedAt: Date, repositories: [ProtectedRepository])] = [:]

    func repositories(organization: String, now: Date) -> [ProtectedRepository]? {
        guard let entry = entries[organization.lowercased()],
              entry.fetchedAt <= now, now.timeIntervalSince(entry.fetchedAt) < Self.maxAge else { return nil }
        return entry.repositories
    }

    func store(_ repositories: [ProtectedRepository], organization: String, at date: Date) {
        entries[organization.lowercased()] = (date, repositories)
    }

    func forget(organization: String) {
        entries[organization.lowercased()] = nil
    }
}

extension GitHubService {
    static let repositoriesPerQuery = 20
    static let deploymentsPerQuery = 20

    /// Runs in `scope` that wait for the viewer's approval. GitHub records a waiting job as a
    /// deployment in the WAITING state, so only repositories with a protected environment are
    /// checked, and only waiting deployments are followed to their workflow runs.
    func pendingDeployments(scope: RepositoryScope) async throws -> [PendingDeployment] {
        let candidates = try await protectedRepositories(organization: scope.organization)
            .filter { scope.contains(owner: scope.organization, name: $0.name) }
        var waiting = Set<String>()
        for chunk in candidates.chunked(into: Self.repositoriesPerQuery) {
            try Task.checkCancellation()
            waiting.formUnion(try await waitingDeploymentIDs(owner: scope.organization, repositories: chunk))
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

    func protectedRepositories(organization: String) async throws -> [ProtectedRepository] {
        let now = clock()
        if let cached = await environmentCache.repositories(organization: organization, now: now) { return cached }
        var variables = ["organization": organization]
        var result: [ProtectedRepository] = []
        var cursors = Set<String>()
        while true {
            try Task.checkCancellation()
            let response: ProtectedEnvironmentsResponse = try await execute(Self.protectedEnvironmentsQuery, variables)
            guard let repositories = response.organization?.repositories else { throw ReviewError.organizationUnavailable }
            for repository in repositories.values where !repository.isArchived {
                let protected = repository.environments.values
                    .filter { $0.protectionRules.values.contains { $0.type == "REQUIRED_REVIEWERS" } }
                    .map(\.name)
                if repository.environments.pageInfo.hasNextPage {
                    result.append(ProtectedRepository(name: repository.name, environments: nil))
                } else if !protected.isEmpty {
                    result.append(ProtectedRepository(name: repository.name, environments: protected))
                }
            }
            guard repositories.pageInfo.hasNextPage else { break }
            guard let cursor = repositories.pageInfo.endCursor, cursors.insert(cursor).inserted else {
                throw ReviewError.invalidResponse
            }
            variables["cursor"] = cursor
        }
        await environmentCache.store(result, organization: organization, at: now)
        return result
    }

    /// Names travel as variables, never inside the query text.
    private func waitingDeploymentIDs(owner: String, repositories: [ProtectedRepository]) async throws -> [String] {
        var variables = ["owner": owner]
        var declarations = ["$owner: String!"]
        var fields: [String] = []
        for (index, repository) in repositories.enumerated() {
            variables["n\(index)"] = repository.name
            declarations.append("$n\(index): String!")
            var arguments = "first: \(repository.environments == nil ? 30 : 10)"
            if let environments = repository.environments {
                let references = environments.enumerated().map { offset, name in
                    let variable = "e\(index)_\(offset)"
                    variables[variable] = name
                    declarations.append("$\(variable): String!")
                    return "$\(variable)"
                }
                arguments += ", environments: [\(references.joined(separator: ", "))]"
            }
            fields.append("r\(index): repository(owner: $owner, name: $n\(index)) { deployments(\(arguments), orderBy: {field: CREATED_AT, direction: DESC}) { nodes { id state } } }")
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
                  let repository = deployment.repository, let commit = deployment.commit else { continue }
            for run in commit.checkSuites.values.compactMap(\.workflowRun) {
                // A run can wait on several environments; this deployment stands for one of them.
                for request in run.pendingDeploymentRequests.values
                where request.currentUserCanApprove && request.environment.name.caseInsensitiveCompare(environment) == .orderedSame {
                    guard let runID = run.databaseId else { continue }
                    // Only follow trusted GitHub URLs when a user opens a row.
                    guard run.url.scheme == "https", run.url.host == "github.com" else { throw ReviewError.invalidResponse }
                    result.append(PendingDeployment(runID: runID, runNumber: run.runNumber, workflow: run.workflow.name,
                                                    title: run.displayTitle, environment: request.environment.name,
                                                    url: run.url, repository: repository.name,
                                                    repositoryOwner: repository.owner.login,
                                                    isPrivate: repository.isPrivate, waitingSince: createdAt))
                }
            }
        }
        return result
    }

    private struct ProtectedEnvironmentsResponse: Decodable, Sendable {
        var organization: Organization?
        struct Organization: Decodable, Sendable { var repositories: Connection<RepositoryEnvironments> }
        struct RepositoryEnvironments: Decodable, Sendable {
            var name: String
            var isArchived: Bool
            var environments: Connection<Environment>
        }
        struct Environment: Decodable, Sendable {
            var name: String
            var protectionRules: Nodes<Rule>
        }
        struct Rule: Decodable, Sendable { var type: String }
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
        struct Commit: Decodable, Sendable { var checkSuites: Nodes<CheckSuite> }
        struct CheckSuite: Decodable, Sendable { var workflowRun: Run? }
        struct Run: Decodable, Sendable {
            var databaseId: Int?
            var runNumber: Int
            var displayTitle: String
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

    private static let protectedEnvironmentsQuery = """
    query ProtectedEnvironments($organization: String!, $cursor: String) {
      organization(login: $organization) {
        repositories(first: 50, after: $cursor, orderBy: {field: NAME, direction: ASC}) {
          nodes {
            name isArchived
            environments(first: 25) {
              nodes { name protectionRules(first: 10) { nodes { type } } }
              pageInfo { hasNextPage endCursor }
            }
          }
          pageInfo { hasNextPage endCursor }
        }
      }
    }
    """
    private static let approvalFields = """
    ... on Deployment {
      environment createdAt
      repository { name isPrivate owner { login } }
      commit { checkSuites(last: 50) { nodes { workflowRun {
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
