import Foundation
import Testing
@testable import ReviewCore

private var end: [String: Any] { ["hasNextPage": false, "endCursor": NSNull()] }

private func actor(_ login: String, bot: Bool = false) -> [String: Any] {
    ["__typename": bot ? "Bot" : "User", "login": login]
}
private func review(_ login: String, _ state: String, day: Int = 1, bot: Bool = false) -> [String: Any] {
    ["id": "\(login)-\(day)", "state": state, "submittedAt": String(format: "2026-01-%02dT00:00:00Z", day), "author": actor(login, bot: bot)]
}
private func fixture(id: String = "PR_1", owner: String = "example-org", repo: String = "app", author: String = "alex",
                     state: String = "OPEN", decision: String? = nil, reviews: [[String: Any]] = [],
                     requested: [String] = [], moreReviews: Bool = false) -> [String: Any] {
    ["id": id, "number": 42, "title": "A synthetic pull request", "url": "https://github.com/\(owner)/\(repo)/pull/42",
     "state": state, "updatedAt": "2026-01-02T00:00:00Z", "isDraft": false,
     "author": actor(author), "repository": ["name": repo, "owner": ["login": owner], "isPrivate": true],
     "reviewDecision": decision as Any? ?? NSNull(), "mergeable": "MERGEABLE",
     "reviews": ["nodes": reviews, "pageInfo": moreReviews ? ["hasNextPage": true, "endCursor": "review-cursor"] : end],
     "reviewRequests": ["nodes": requested.map { ["requestedReviewer": actor($0)] }, "pageInfo": end],
     "commits": ["nodes": [["commit": ["statusCheckRollup": ["state": "SUCCESS"]]]]]]
}
private func data(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
private func raw(_ object: [String: Any]) throws -> RawPullRequest {
    let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode(RawPullRequest.self, from: data(object))
}
private func searchData(_ nodes: [[String: Any]], more: Bool = false, total: Int? = nil) throws -> Data {
    try data(["data": ["search": ["issueCount": total ?? nodes.count, "nodes": nodes,
                                         "pageInfo": more ? ["hasNextPage": true, "endCursor": "next-page"] : end]]])
}
private let identity = Data(#"{"data":{"viewer":{"login":"you"},"organization":{"login":"example-org"}}}"#.utf8)

private actor MockTransport: GitHubTransport {
    let handler: @Sendable (String, [String: String]) throws -> Data
    var variables: [[String: String]] = []
    var queries: [String] = []
    init(_ handler: @escaping @Sendable (String, [String: String]) throws -> Data) { self.handler = handler }
    func request(query: String, variables: [String: String]) async throws -> Data {
        self.variables.append(variables)
        queries.append(query)
        return try handler(query, variables)
    }
    func count(_ operation: String) -> Int { queries.filter { $0.contains("query \(operation)") }.count }
    func calls(_ operation: String) -> [(query: String, variables: [String: String])] {
        zip(queries, variables).filter { $0.0.contains("query \(operation)") }.map { ($0.0, $0.1) }
    }
}

@Test func organizationIsAnUnconditionalBoundary() {
    for mode in RepositoryMode.allCases {
        let scope = RepositoryScope(organization: "example-org", mode: mode, includedRepositories: ["app"])
        #expect(!scope.contains(owner: "personal-user", name: "app"))
    }
    #expect(RepositoryScope(organization: "Example-Org").contains(owner: "example-org", name: "anything"))
}

@Test func selectedRepositoriesHaveExplicitEmptyAndExclusionSemantics() {
    let empty = RepositoryScope(organization: "example-org", mode: .selected)
    #expect(empty.isEmptySelection)
    #expect(!empty.contains(owner: "example-org", name: "app"))
    let selection = RepositoryScope(organization: "example-org", mode: .selected,
                                    includedRepositories: ["App", "api"], excludedRepositories: ["API"])
    #expect(selection.contains(owner: "example-org", name: "app"))
    #expect(!selection.contains(owner: "example-org", name: "api"))
    #expect(!selection.contains(owner: "example-org", name: "other"))
    #expect(!selection.isEmptySelection)
}

@Test func individualEditsAndAllModePreserveCustomSelection() throws {
    var selection = RepositoryScope(organization: "example-org", mode: .selected)
    selection.setIncluded(true, repository: "App")
    selection.setIncluded(true, repository: "api")
    selection.setIncluded(false, repository: "APP")
    #expect(!selection.contains(owner: "example-org", name: "app"))
    #expect(selection.contains(owner: "example-org", name: "api"))
    selection.mode = .all
    #expect(selection.contains(owner: "example-org", name: "app"))
    #expect(!selection.contains(owner: "personal-user", name: "api"))
    // All mode must also persist the saved selection for a later switch back.
    selection = try JSONDecoder().decode(RepositoryScope.self, from: JSONEncoder().encode(selection))
    selection.mode = .selected
    #expect(!selection.contains(owner: "example-org", name: "app"))
    #expect(selection.contains(owner: "example-org", name: "api"))
    selection.setIncluded(true, repository: "app")
    #expect(selection.excludedRepositories.isEmpty)
    #expect(selection.contains(owner: "example-org", name: "APP"))
}

@Test func selectingAllAllowsIndividualExceptionsAndNewRepositories() {
    var selection = RepositoryScope(organization: "example-org", mode: .selected)
    selection.setAllIncluded(true)
    selection.setIncluded(false, repository: "legacy")
    #expect(selection.mode == .selected)
    #expect(!selection.contains(owner: "example-org", name: "legacy"))
    #expect(selection.contains(owner: "example-org", name: "new-repo"))
    selection.setAllIncluded(false)
    #expect(selection.isEmptySelection)
    #expect(!selection.contains(owner: "example-org", name: "new-repo"))
}

@Test func checkboxStatesAndLegacyAllEditsFollowVisibleSelection() {
    var scope = RepositoryScope(organization: "example-org", mode: .all, excludedRepositories: ["api"])
    let names = ["app", "api"]
    #expect(scope.selectionState(repositoryNames: names) == .all)
    scope.setIncluded(false, repository: "app")
    #expect(scope.selectionState(repositoryNames: names) == .some)
    #expect(scope.contains(owner: "example-org", name: "api"))
    scope.setIncluded(true, repository: "app")
    #expect(scope.selectionState(repositoryNames: names) == .all)
    scope.setAllIncluded(false)
    #expect(scope.selectionState(repositoryNames: names) == .none)
    #expect(scope.isEmptySelection)
    scope.setIncluded(true, repository: "api")
    #expect(scope.selectionState(repositoryNames: names) == .some)
    #expect(!scope.contains(owner: "example-org", name: "future"))
    scope.setAllIncluded(true)
    #expect(scope.contains(owner: "example-org", name: "future"))
}

@Test func multipleOrganizationsKeepSameNamedRepositoriesAndSeparateSelections() async throws {
    let first = try searchData([fixture(id: "FIRST", requested: ["you"]),
                                fixture(id: "EXCLUDED", repo: "legacy", requested: ["you"])])
    let second = try searchData([fixture(id: "SECOND", owner: "another-org", author: "you"),
                                 fixture(id: "OUTSIDE", owner: "personal-user", author: "you")])
    let empty = try searchData([])
    let transport = MockTransport { query, variables in
        if query.contains("query Identity") { return identity }
        let search = variables["search"] ?? ""
        if search.contains("org:example-org"), search.contains("user-review-requested:") { return first }
        if search.contains("org:another-org"), search.contains("author:") { return second }
        return empty
    }
    let result = try await GitHubService(transport: transport).fetch(scopes: [
        RepositoryScope(organization: "example-org", mode: .selected,
                        excludedRepositories: ["legacy"], includeUnspecifiedRepositories: true),
        RepositoryScope(organization: "another-org", mode: .selected, includedRepositories: ["app"])
    ])
    #expect(Set(result.pullRequests.map(\.id)) == ["FIRST", "SECOND"])
    #expect(Set(result.pullRequests.map(\.repositoryFullName)) == ["example-org/app", "another-org/app"])
    #expect(result.pullRequests.filter { $0.incomingStatus?.needsReview == true }.count == 1)
    #expect(result.pullRequests.filter(\.isAuthored).count == 1)
}

@Test func failedOrganizationDoesNotPublishPartialCounts() async throws {
    let empty = try searchData([])
    let service = GitHubService(transport: MockTransport { query, variables in
        if variables["organization"] == "unavailable-org" { throw ReviewError.organizationUnavailable }
        if query.contains("query Identity") { return identity }
        return empty
    })
    await #expect(throws: ReviewError.organizationUnavailable) {
        try await service.fetch(scopes: [RepositoryScope(organization: "example-org"), RepositoryScope(organization: "unavailable-org")])
    }
    await #expect(throws: ReviewError.invalidOrganization) {
        try await service.fetch(scopes: [RepositoryScope(organization: "example-org"), RepositoryScope(organization: "EXAMPLE-ORG")])
    }
}

@Test func oldMonitoringModesMigrateWithoutChangingTheirScope() throws {
    for (oldMode, appIncluded, otherIncluded) in [("all", true, true), ("include", true, false), ("exclude", false, true)] {
        let saved = try data(["organization": "example-org", "mode": oldMode, "repositories": ["app"]])
        let migrated = try JSONDecoder().decode(RepositoryScope.self, from: saved)
        #expect(migrated.mode == (oldMode == "all" ? .all : .selected))
        #expect(migrated.contains(owner: "example-org", name: "app") == appIncluded)
        #expect(migrated.contains(owner: "example-org", name: "other") == otherIncluded)
        #expect(!migrated.contains(owner: "personal-user", name: "other"))
        #expect(try JSONDecoder().decode(RepositoryScope.self, from: JSONEncoder().encode(migrated)) == migrated)
    }
}

@Test(arguments: ["", "org another:qualifier", "../personal", "org/repo", "-org", "org-", "org\n"])
func organizationRejectsSearchInjection(value: String) {
    #expect(!RepositoryScope(organization: value).isValid)
}

@Test func requestedAgainOverridesOldApproval() throws {
    let pr = try raw(fixture(reviews: [review("you", "APPROVED")], requested: ["you"]))
    let mapped = ReviewClassifier.map(pr, viewer: "you", directlyRequested: true)
    #expect(mapped.incomingStatus == .rereview)
    #expect(mapped.reviewers.first?.status == .rereview)
}

@Test func aCommentDoesNotOverrideAnOpinion() throws {
    for (state, expected) in [("APPROVED", ReviewStatus.approved), ("CHANGES_REQUESTED", .changes)] {
        let pr = try raw(fixture(reviews: [review("you", state), review("you", "COMMENTED", day: 2)]))
        #expect(ReviewClassifier.map(pr, viewer: "you", directlyRequested: false).incomingStatus == expected)
    }
}

@Test func dismissedReviewIsNotAnApproval() throws {
    let pr = try raw(fixture(reviews: [review("you", "APPROVED"), review("you", "DISMISSED", day: 2)]))
    let result = ReviewClassifier.map(pr, viewer: "you", directlyRequested: false)
    #expect(result.incomingStatus == .dismissed)
    #expect(result.outgoingStatus != .approved)
}

@Test func pendingDraftReviewIsNotSubmitted() throws {
    let pr = try raw(fixture(reviews: [review("you", "PENDING")], requested: ["you"]))
    #expect(ReviewClassifier.map(pr, viewer: "you", directlyRequested: true).incomingStatus == .waiting)
}

@Test func oneApprovalDoesNotHideAnotherPendingReviewer() throws {
    let pr = try raw(fixture(author: "you", decision: "APPROVED", reviews: [review("alex", "APPROVED")], requested: ["sam"]))
    let result = ReviewClassifier.map(pr, viewer: "you", directlyRequested: false)
    #expect(result.outgoingStatus == .waiting)
    #expect(result.outgoingStatus(approveWithOneApproval: false) == .waiting)
    #expect(result.outgoingStatus(approveWithOneApproval: true) == .approved)
    #expect(result.reviewers.count == 2)
    #expect(result.isAuthored)
}

@Test(arguments: [false, true])
func singleApprovalOptionAppliesWithOrWithoutOutstandingRequests(requested: Bool) throws {
    for decision in [nil, "APPROVED", "REVIEW_REQUIRED"] as [String?] {
        let pr = try raw(fixture(author: "you", decision: decision,
                                 reviews: [review("alex", "APPROVED"), review("sam", "COMMENTED")],
                                 requested: requested ? ["sam"] : []))
        let result = ReviewClassifier.map(pr, viewer: "you", directlyRequested: false)
        #expect(result.outgoingStatus(approveWithOneApproval: true) == .approved)
        #expect(result.outgoingStatus(approveWithOneApproval: false) == result.outgoingStatus)
        #expect(result.reviewers.first { $0.name == "sam" }?.status == (requested ? .rereview : .commented))
    }
}

@Test func singleApprovalOptionPreservesChangesRequested() throws {
    for input in [
        fixture(author: "you", reviews: [review("alex", "APPROVED"), review("sam", "CHANGES_REQUESTED")], requested: ["ren"]),
        fixture(author: "you", decision: "CHANGES_REQUESTED", reviews: [review("alex", "APPROVED")], requested: ["sam"])
    ] {
        let result = ReviewClassifier.map(try raw(input), viewer: "you", directlyRequested: false)
        #expect(result.outgoingStatus(approveWithOneApproval: true) == .changes)
    }
}

@Test func singleApprovalOptionRequiresACurrentHumanApproval() throws {
    for input in [
        fixture(author: "you", requested: ["alex", "sam"]),
        fixture(author: "you", reviews: [review("alex", "COMMENTED")], requested: ["sam"]),
        fixture(author: "you", reviews: [review("alex", "PENDING")], requested: ["sam"]),
        fixture(author: "you", reviews: [review("robot", "APPROVED", bot: true)], requested: ["sam"]),
        fixture(author: "you", reviews: [review("alex", "APPROVED"), review("alex", "DISMISSED", day: 2)], requested: ["sam"]),
        fixture(author: "you", decision: "APPROVED", reviews: [review("alex", "APPROVED")], requested: ["alex", "sam"])
    ] {
        let result = ReviewClassifier.map(try raw(input), viewer: "you", directlyRequested: false)
        #expect(result.outgoingStatus(approveWithOneApproval: true) == .waiting)
    }
}

@Test func changesRequestedTakesPriorityOverWaiting() throws {
    let pr = try raw(fixture(author: "you", reviews: [review("alex", "CHANGES_REQUESTED")], requested: ["sam"]))
    #expect(ReviewClassifier.map(pr, viewer: "you", directlyRequested: false).outgoingStatus == .changes)
}

@Test func rerequestedChangesReturnOwnPRToWaiting() throws {
    let pr = try raw(fixture(author: "you", decision: "CHANGES_REQUESTED",
                             reviews: [review("alex", "CHANGES_REQUESTED"), review("alex", "COMMENTED", day: 2)],
                             requested: ["alex"]))
    let result = ReviewClassifier.map(pr, viewer: "you", directlyRequested: false)
    #expect(result.outgoingStatus == .waiting)
    #expect(result.reviewers.first?.status == .rereview)
}

@Test(arguments: [false, true])
func allChangesRequestersMustBeAskedToReviewAgain(allRequested: Bool) throws {
    let pr = try raw(fixture(author: "you", decision: "CHANGES_REQUESTED",
                             reviews: [review("alex", "CHANGES_REQUESTED"), review("sam", "CHANGES_REQUESTED")],
                             requested: allRequested ? ["alex", "sam"] : ["alex"]))
    let result = ReviewClassifier.map(pr, viewer: "you", directlyRequested: false)
    #expect(result.outgoingStatus == (allRequested ? .waiting : .changes))
}

@Test func changesRemainUntilReviewIsRequestedAgain() throws {
    let pr = try raw(fixture(author: "you", decision: "CHANGES_REQUESTED",
                             reviews: [review("alex", "CHANGES_REQUESTED")]))
    #expect(ReviewClassifier.map(pr, viewer: "you", directlyRequested: false).outgoingStatus == .changes)
}

@Test func githubChangesDecisionIsPreservedWithoutAKnownChangesRequester() throws {
    let pr = try raw(fixture(author: "you", decision: "CHANGES_REQUESTED",
                             reviews: [review("alex", "APPROVED")], requested: ["alex"]))
    let result = ReviewClassifier.map(pr, viewer: "you", directlyRequested: false)
    #expect(result.outgoingStatus == .changes)
    #expect(result.reviewers.first?.status == .rereview)
}

@Test func githubRequiredDecisionIsNotMistakenForApproval() throws {
    let pr = try raw(fixture(author: "you", decision: "REVIEW_REQUIRED", reviews: [review("alex", "APPROVED")]))
    #expect(ReviewClassifier.map(pr, viewer: "you", directlyRequested: false).outgoingStatus == .required)
}

@Test func botApprovalAloneDoesNotApproveThePullRequest() throws {
    let pr = try raw(fixture(author: "you", reviews: [review("robot", "APPROVED", bot: true)]))
    #expect(ReviewClassifier.map(pr, viewer: "you", directlyRequested: false).outgoingStatus != .approved)
}

@Test func unrequestedAndBotOnlyPRsAreClassifiedAsUnrequested() throws {
    for input in [fixture(author: "you"), fixture(author: "you", reviews: [review("robot", "COMMENTED", bot: true)])] {
        #expect(ReviewClassifier.map(try raw(input), viewer: "you", directlyRequested: false).outgoingStatus == .unrequested)
    }
}

@Test func teamRequestsRemainVisible() throws {
    var object = fixture(author: "you")
    object["reviewRequests"] = ["nodes": [["requestedReviewer": ["__typename": "Team", "slug": "engineers", "name": "Engineers", "organization": ["login": "example-org"]]]], "pageInfo": end]
    let result = ReviewClassifier.map(try raw(object), viewer: "you", directlyRequested: false)
    #expect(result.reviewers.first?.name == "example-org/engineers")
    #expect(result.reviewers.first?.isTeam == true)
    #expect(result.outgoingStatus == .waiting)
}

@Test func servicePaginatesDeduplicatesAndRejectsOutsideOrganization() async throws {
    let first = try searchData([fixture(requested: ["you"])], more: true)
    let second = try searchData([fixture(id: "PR_2", repo: "api", requested: ["you"])])
    let reviewed = try searchData([fixture(requested: ["you"])])
    let own = try searchData([fixture(id: "PRIVATE_PERSONAL", owner: "personal-user", author: "you"), fixture(id: "CLOSED", author: "you", state: "MERGED")])
    let transport = MockTransport { query, variables in
        if query.contains("query Identity") { return identity }
        if variables["search"]?.contains("user-review-requested:") == true { return variables["cursor"] == nil ? first : second }
        if variables["search"]?.contains("reviewed-by:") == true { return reviewed }
        return own
    }
    let result = try await GitHubService(transport: transport).fetch(scope: RepositoryScope(organization: "example-org"))
    #expect(Set(result.pullRequests.map(\.id)) == ["PR_1", "PR_2"])
    #expect(result.pullRequests.allSatisfy { $0.incomingStatus == .waiting })
    let calls = await transport.variables
    #expect(calls.compactMap { $0["search"] }.allSatisfy { $0.contains("org:example-org") && $0.contains("is:open") })
}

@Test func serviceAppliesIncludeAndExclude() async throws {
    let page = try searchData([fixture(repo: "app", requested: ["you"]), fixture(id: "PR_2", repo: "api", requested: ["you"])])
    let empty = try searchData([])
    let transport = MockTransport { query, variables in
        if query.contains("query Identity") { return identity }
        return variables["search"]?.contains("user-review-requested:") == true ? page : empty
    }
    let scopes = [
        RepositoryScope(organization: "example-org", mode: .selected, includedRepositories: ["app"]),
        RepositoryScope(organization: "example-org", mode: .selected, excludedRepositories: ["app"], includeUnspecifiedRepositories: true)
    ]
    for (scope, expected) in zip(scopes, ["app", "api"]) {
        let snapshot = try await GitHubService(transport: transport).fetch(scope: scope)
        #expect(snapshot.pullRequests.map(\.repository) == [expected])
    }
}

@Test func nestedReviewPaginationPreservesLatestReview() async throws {
    let page = try searchData([fixture(reviews: [review("you", "APPROVED")], moreReviews: true)])
    let next = try data(["data": ["node": ["reviews": ["nodes": [review("you", "CHANGES_REQUESTED", day: 2)], "pageInfo": end]]]])
    let empty = try searchData([])
    let transport = MockTransport { query, variables in
        if query.contains("query Identity") { return identity }
        if query.contains("query MoreReviews") { return next }
        return variables["search"]?.contains("reviewed-by:") == true ? page : empty
    }
    let result = try await GitHubService(transport: transport).fetch(scope: RepositoryScope(organization: "example-org"))
    #expect(result.pullRequests.first?.incomingStatus == .changes)
}

@Test func repositoryListingPaginatesAndOmitsArchivedRepositories() async throws {
    let first = try data(["data": ["organization": ["repositories": ["nodes": [["name": "private-app", "isPrivate": true, "isArchived": false]], "pageInfo": ["hasNextPage": true, "endCursor": "repo-next"]]]]])
    let second = try data(["data": ["organization": ["repositories": ["nodes": [["name": "old-app", "isPrivate": true, "isArchived": true], ["name": "api", "isPrivate": false, "isArchived": false]], "pageInfo": end]]]])
    let service = GitHubService(transport: MockTransport { _, variables in variables["cursor"] == nil ? first : second })
    let repos = try await service.repositories(organization: "example-org")
    #expect(repos.map(\.name) == ["api", "private-app"])
    #expect(repos.last?.isPrivate == true)
}

@Test func partialGraphQLErrorsDoNotLookLikeSuccessfulEmptyResults() async {
    let service = GitHubService(transport: MockTransport { _, _ in Data(#"{"data":null,"errors":[{"type":"RATE_LIMITED"}]}"#.utf8) })
    await #expect(throws: ReviewError.rateLimited) { try await service.fetch(scope: RepositoryScope(organization: "example-org")) }
}

@Test func emptySelectionDoesNotFetchPullRequests() async throws {
    let transport = MockTransport { _, _ in identity }
    let result = try await GitHubService(transport: transport).fetch(scope: RepositoryScope(organization: "example-org", mode: .selected))
    #expect(result.pullRequests.isEmpty)
    #expect(await transport.variables.count == 1)
}

// MARK: - Deployments awaiting approval

private func environment(_ name: String, _ rules: [String]) -> [String: Any] {
    ["name": name, "protectionRules": ["nodes": rules.map { ["type": $0] }]]
}
private func environmentsData(_ repositories: [[String: Any]], next: String? = nil) throws -> Data {
    try data(["data": ["organization": ["repositories": ["nodes": repositories,
                                                         "pageInfo": next.map { ["hasNextPage": true, "endCursor": $0] } ?? end]]]])
}
private func protectedRepository(_ name: String, _ environments: [(String, [String])],
                                 moreEnvironments: Bool = false, archived: Bool = false) -> [String: Any] {
    ["name": name, "isArchived": archived,
     "environments": ["nodes": environments.map { environment($0.0, $0.1) },
                      "pageInfo": moreEnvironments ? ["hasNextPage": true, "endCursor": "more-environments"] : end]]
}
private func moreEnvironmentsData(_ environments: [(String, [String])], next: String? = nil) throws -> Data {
    try data(["data": ["repository": ["environments": [
        "nodes": environments.map { environment($0.0, $0.1) },
        "pageInfo": next.map { ["hasNextPage": true, "endCursor": $0] } ?? end]]]])
}
/// `nil` stands for a repository GitHub no longer finds; it adds a NOT_FOUND error.
private func waitingData(_ repositories: [String: [(String, String)]?]) throws -> Data {
    var body: [String: Any] = ["data": repositories.mapValues { deployments -> Any in
        guard let deployments else { return NSNull() }
        return ["deployments": ["nodes": deployments.map { ["id": $0.0, "state": $0.1] }]]
    }]
    if repositories.values.contains(where: { $0 == nil }) { body["errors"] = [["type": "NOT_FOUND"]] }
    return try data(body)
}
/// A waiting deployment to `environment` whose run has pending requests for `requests`.
private func approval(environment: String, repo: String = "app", owner: String = "example-org", runID: Int = 501,
                      requests: [(String, Bool)]? = nil, title: String? = "Synthetic release", url: String? = nil) -> [String: Any] {
    let run: [String: Any] = [
        "databaseId": runID, "runNumber": 7, "displayTitle": title as Any? ?? NSNull(),
        "url": url ?? "https://github.com/\(owner)/\(repo)/actions/runs/\(runID)", "workflow": ["name": "Release"],
        "pendingDeploymentRequests": ["nodes": (requests ?? [(environment, true)]).map {
            ["currentUserCanApprove": $0.1, "environment": ["name": $0.0]]
        }]
    ]
    return ["environment": environment, "createdAt": "2026-01-03T00:00:00Z",
            "repository": ["name": repo, "isPrivate": true, "owner": ["login": owner]],
            "commit": ["checkSuites": ["nodes": [["workflowRun": NSNull()], ["workflowRun": run]]]]]
}
private func approvalsData(_ nodes: [Any], notFound: Bool = false) throws -> Data {
    try data(["data": ["nodes": nodes]].merging(notFound ? ["errors": [["type": "NOT_FOUND"]]] : [:]) { a, _ in a })
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_800_000_000)
    func now() -> Date { lock.lock(); defer { lock.unlock() }; return date }
    func advance(_ seconds: TimeInterval) { lock.lock(); defer { lock.unlock() }; date += seconds }
}

/// The first refresh starts the environment listing in the background; return the next one.
private func fetchAfterListing(_ service: GitHubService, _ scope: RepositoryScope) async throws -> (first: ReviewSnapshot, next: ReviewSnapshot) {
    let first = try await service.fetch(scopes: [scope])
    await service.deploymentState.waitForBuilds()
    return (first, try await service.fetch(scopes: [scope]))
}

@Test func pendingDeploymentsListOnlyRunsTheViewerCanApprove() async throws {
    let environments = try environmentsData([
        protectedRepository("app", [("production", ["REQUIRED_REVIEWERS", "BRANCH_POLICY"]), ("qa", ["REQUIRED_REVIEWERS"]), ("preview", [])]),
        protectedRepository("docs", [("preview", ["WAIT_TIMER"])]),
        protectedRepository("web", [("preview-1", [])], moreEnvironments: true),
        protectedRepository("old", [("production", ["REQUIRED_REVIEWERS"])], archived: true),
        protectedRepository("legacy", [("production", ["REQUIRED_REVIEWERS"])])
    ])
    let moreEnvironments = try moreEnvironmentsData([("preview-2", []), ("web-production", ["REQUIRED_REVIEWERS"])])
    let waiting = try waitingData(["r0": [("DEP_APP", "WAITING"), ("DEP_QA", "WAITING"), ("DEP_DONE", "ACTIVE")],
                                   "r1": [("DEP_WEB", "WAITING")]])
    let approvals = try approvalsData([
        approval(environment: "production"),
        // A deployment that disappeared after it was seen waiting.
        NSNull(),
        // Run 503 waits on two environments; this deployment stands for qa only.
        approval(environment: "qa", runID: 503, requests: [("production", true), ("qa", true)], title: nil),
        approval(environment: "web-production", repo: "web", runID: 502, requests: [("web-production", false)]),
        approval(environment: "production", owner: "personal-user", runID: 504),
        ["environment": "production", "createdAt": "2026-01-03T00:00:00Z",
         "repository": ["name": "app", "isPrivate": true, "owner": ["login": "example-org"]], "commit": ["checkSuites": NSNull()]]
    ], notFound: true)
    let empty = try searchData([])
    let transport = MockTransport { query, _ in
        if query.contains("query Identity") { return identity }
        if query.contains("query ProtectedEnvironments") { return environments }
        if query.contains("query MoreEnvironments") { return moreEnvironments }
        if query.contains("query WaitingDeployments") { return waiting }
        if query.contains("query DeploymentApprovals") { return approvals }
        return empty
    }
    let (first, result) = try await fetchAfterListing(GitHubService(transport: transport), RepositoryScope(
        organization: "example-org", mode: .selected, excludedRepositories: ["legacy"], includeUnspecifiedRepositories: true))
    // The listing must not hold back the first refresh, and building it is not a failure.
    #expect(first.deployments.isEmpty && first.warnings.isEmpty)
    #expect(result.warnings.isEmpty)
    #expect(result.deployments.map(\.id) == ["example-org/app#501:production", "example-org/app#503:qa"])
    let deployment = try #require(result.deployments.first)
    #expect(deployment.runNumber == 7 && deployment.workflow == "Release" && deployment.title == "Synthetic release")
    #expect(deployment.repositoryFullName == "example-org/app" && deployment.isPrivate)
    #expect(deployment.url.absoluteString == "https://github.com/example-org/app/actions/runs/501")
    // A run without a title shows its workflow name.
    #expect(result.deployments.last?.title == "Release")
    let page = try #require(await transport.calls("MoreEnvironments").first)
    #expect(page.variables == ["owner": "example-org", "name": "web", "cursor": "more-environments"])
    // Only repositories with a reviewer-protected environment are checked, filtered by those
    // environments. Names are variables, never part of the query text.
    let check = try #require(await transport.calls("WaitingDeployments").first)
    #expect(check.variables == ["owner": "example-org", "n0": "app", "e0_0": "production", "e0_1": "qa",
                                "n1": "web", "e1_0": "web-production"])
    #expect(!check.query.contains("\""))
    #expect(check.query.contains("environments: [$e0_0, $e0_1]"))
    let lookup = try #require(await transport.calls("DeploymentApprovals").first)
    #expect(lookup.variables == ["d0": "DEP_APP", "d1": "DEP_QA", "d2": "DEP_WEB"])
    #expect(lookup.query.contains("filterBy: {appId: 15368}"))
}

@Test func protectedEnvironmentListIsReusedForAnHourAndRebuiltInTheBackground() async throws {
    let environments = try environmentsData([protectedRepository("app", [("production", ["REQUIRED_REVIEWERS"])])])
    let waiting = try waitingData(["r0": []])
    let empty = try searchData([])
    let transport = MockTransport { query, _ in
        if query.contains("query Identity") { return identity }
        if query.contains("query ProtectedEnvironments") { return environments }
        if query.contains("query WaitingDeployments") { return waiting }
        return empty
    }
    let clock = TestClock()
    let service = GitHubService(transport: transport, clock: { clock.now() })
    let scope = RepositoryScope(organization: "example-org")
    _ = try await fetchAfterListing(service, scope)
    clock.advance(3_599)
    _ = try await service.fetch(scope: scope)
    #expect(await transport.count("ProtectedEnvironments") == 1)
    #expect(await transport.count("WaitingDeployments") == 2)
    // Nothing is waiting, so no run is looked up.
    #expect(await transport.count("DeploymentApprovals") == 0)
    // An hour-old listing is still used while a new one is built.
    clock.advance(1)
    _ = try await service.fetch(scope: scope)
    #expect(await transport.count("WaitingDeployments") == 3)
    await service.deploymentState.waitForBuilds()
    #expect(await transport.count("ProtectedEnvironments") == 2)
}

@Test func listingPagesThroughRepositoriesAndRejectsRepeatedCursors() async throws {
    let firstPage = try environmentsData([protectedRepository("app-a", [("production", ["REQUIRED_REVIEWERS"])])], next: "repos-2")
    let secondPage = try environmentsData([protectedRepository("app-b", [("preview", [])], moreEnvironments: true)])
    let environmentsPage2 = try moreEnvironmentsData([("preview-2", [])], next: "environments-3")
    let environmentsPage3 = try moreEnvironmentsData([("production", ["REQUIRED_REVIEWERS"])])
    let empty = try searchData([])
    let transport = MockTransport { query, variables in
        if query.contains("query Identity") { return identity }
        if query.contains("query ProtectedEnvironments") { return variables["cursor"] == nil ? firstPage : secondPage }
        if query.contains("query MoreEnvironments") { return variables["cursor"] == "more-environments" ? environmentsPage2 : environmentsPage3 }
        if query.contains("query WaitingDeployments") { return try waitingData(["r0": [], "r1": []]) }
        return empty
    }
    _ = try await fetchAfterListing(GitHubService(transport: transport), RepositoryScope(organization: "example-org"))
    #expect(await transport.calls("ProtectedEnvironments").map { $0.variables["cursor"] } == [nil, "repos-2"])
    #expect(await transport.calls("MoreEnvironments").map { $0.variables["cursor"] } == ["more-environments", "environments-3"])
    let check = try #require(await transport.calls("WaitingDeployments").first)
    #expect(check.variables["n0"] == "app-a" && check.variables["n1"] == "app-b" && check.variables["e1_0"] == "production")

    // A page that points back at its own cursor would loop forever: the listing fails instead.
    let looping = try moreEnvironmentsData([("preview-2", [])], next: "more-environments")
    let failing = MockTransport { query, _ in
        if query.contains("query Identity") { return identity }
        if query.contains("query ProtectedEnvironments") { return secondPage }
        if query.contains("query MoreEnvironments") { return looping }
        return empty
    }
    let (first, next) = try await fetchAfterListing(GitHubService(transport: failing), RepositoryScope(organization: "example-org"))
    #expect(first.warnings.isEmpty)
    #expect(next.warnings == [ReviewWarning(reason: .deploymentsUnavailable, organization: "example-org")])
    #expect(await failing.count("WaitingDeployments") == 0)
}

@Test func failedCheckWarnsKeepsPullRequestsAndPauses() async throws {
    let environments = try environmentsData([protectedRepository("app", [("production", ["REQUIRED_REVIEWERS"])])])
    let page = try searchData([fixture(requested: ["you"])])
    let empty = try searchData([])
    let transport = MockTransport { query, variables in
        if query.contains("query Identity") { return identity }
        if query.contains("query ProtectedEnvironments") { return environments }
        if query.contains("query WaitingDeployments") { throw ReviewError.api }
        return variables["search"]?.contains("user-review-requested:") == true ? page : empty
    }
    let clock = TestClock()
    let service = GitHubService(transport: transport, clock: { clock.now() })
    let scope = RepositoryScope(organization: "example-org")
    let (_, result) = try await fetchAfterListing(service, scope)
    #expect(result.pullRequests.map(\.id) == ["PR_1"])
    #expect(result.deployments.isEmpty)
    #expect(result.warnings == [ReviewWarning(reason: .deploymentsUnavailable, organization: "example-org")])
    // Retrying on every refresh could page through every environment again: wait first.
    clock.advance(DeploymentCheckState.retryDelay - 1)
    let paused = try await service.fetch(scope: scope)
    #expect(paused.warnings == [ReviewWarning(reason: .deploymentsUnavailable)])
    #expect(await transport.count("WaitingDeployments") == 1)
    clock.advance(1)
    _ = try await service.fetch(scope: scope)
    #expect(await transport.count("WaitingDeployments") == 2)
    // An API error is not a sign of renamed repositories, so the listing is kept.
    #expect(await transport.count("ProtectedEnvironments") == 1)
}

@Test func missingRepositoryIsSkippedAndTheListingRebuilt() async throws {
    let environments = try environmentsData([protectedRepository("gone", [("production", ["REQUIRED_REVIEWERS"])]),
                                             protectedRepository("app", [("production", ["REQUIRED_REVIEWERS"])])])
    let waiting = try waitingData(["r0": nil, "r1": [("DEP_APP", "WAITING")]])
    let approvals = try approvalsData([approval(environment: "production")])
    let empty = try searchData([])
    let transport = MockTransport { query, _ in
        if query.contains("query Identity") { return identity }
        if query.contains("query ProtectedEnvironments") { return environments }
        if query.contains("query WaitingDeployments") { return waiting }
        if query.contains("query DeploymentApprovals") { return approvals }
        return empty
    }
    let service = GitHubService(transport: transport)
    let (_, result) = try await fetchAfterListing(service, RepositoryScope(organization: "example-org"))
    #expect(result.warnings.isEmpty)
    #expect(result.deployments.map(\.repository) == ["app"])
    // The next refresh still checks with the old listing while a new one is built.
    let next = try await service.fetch(scope: RepositoryScope(organization: "example-org"))
    #expect(next.deployments.map(\.repository) == ["app"])
    await service.deploymentState.waitForBuilds()
    #expect(await transport.count("ProtectedEnvironments") == 2)
}

@Test func failedRunLookupKeepsTheEnvironmentListing() async throws {
    let environments = try environmentsData([protectedRepository("app", [("production", ["REQUIRED_REVIEWERS"])])])
    let waiting = try waitingData(["r0": [("DEP_APP", "WAITING")]])
    let empty = try searchData([])
    let transport = MockTransport { query, _ in
        if query.contains("query Identity") { return identity }
        if query.contains("query ProtectedEnvironments") { return environments }
        if query.contains("query WaitingDeployments") { return waiting }
        if query.contains("query DeploymentApprovals") { throw ReviewError.api }
        return empty
    }
    let clock = TestClock()
    let service = GitHubService(transport: transport, clock: { clock.now() })
    let (_, result) = try await fetchAfterListing(service, RepositoryScope(organization: "example-org"))
    #expect(result.warnings == [ReviewWarning(reason: .deploymentsUnavailable, organization: "example-org")])
    clock.advance(DeploymentCheckState.retryDelay)
    _ = try await service.fetch(scope: RepositoryScope(organization: "example-org"))
    #expect(await transport.count("ProtectedEnvironments") == 1)
    #expect(await transport.count("DeploymentApprovals") == 2)
}

@Test func untrustedRunURLIsNotListed() async throws {
    let environments = try environmentsData([protectedRepository("app", [("production", ["REQUIRED_REVIEWERS"])])])
    let waiting = try waitingData(["r0": [("DEP_APP", "WAITING")]])
    let approvals = try approvalsData([approval(environment: "production", url: "https://example.com/runs/501")])
    let empty = try searchData([])
    let service = GitHubService(transport: MockTransport { query, _ in
        if query.contains("query Identity") { return identity }
        if query.contains("query ProtectedEnvironments") { return environments }
        if query.contains("query WaitingDeployments") { return waiting }
        if query.contains("query DeploymentApprovals") { return approvals }
        return empty
    })
    let (_, result) = try await fetchAfterListing(service, RepositoryScope(organization: "example-org"))
    #expect(result.deployments.isEmpty)
    #expect(result.warnings == [ReviewWarning(reason: .deploymentsUnavailable, organization: "example-org")])
}

@Test func repositoriesWithoutProtectedEnvironmentsAreNotChecked() async throws {
    let environments = try environmentsData([protectedRepository("docs", [("preview", ["WAIT_TIMER"])]),
                                             protectedRepository("app", [])])
    let empty = try searchData([])
    let transport = MockTransport { query, _ in
        if query.contains("query Identity") { return identity }
        if query.contains("query ProtectedEnvironments") { return environments }
        return empty
    }
    let (_, result) = try await fetchAfterListing(GitHubService(transport: transport), RepositoryScope(organization: "example-org"))
    #expect(result.deployments.isEmpty && result.warnings.isEmpty)
    #expect(await transport.count("WaitingDeployments") == 0)
}

@Test func manyRepositoriesAndWaitingDeploymentsAreCheckedInBatches() async throws {
    let names = (1...21).map { "app-\($0)" }
    let environments = try environmentsData(names.map { protectedRepository($0, [("production", ["REQUIRED_REVIEWERS"])]) })
    let waiting = try waitingData(["r0": (1...11).map { (String(format: "DEP_%02d", $0), "WAITING") }])
    let empty = try searchData([])
    let transport = MockTransport { query, variables in
        if query.contains("query Identity") { return identity }
        if query.contains("query ProtectedEnvironments") { return environments }
        if query.contains("query WaitingDeployments") { return variables["n0"] == "app-1" ? waiting : try waitingData(["r0": []]) }
        if query.contains("query DeploymentApprovals") { return try approvalsData([]) }
        return empty
    }
    _ = try await fetchAfterListing(GitHubService(transport: transport), RepositoryScope(organization: "example-org"))
    let checks = await transport.calls("WaitingDeployments")
    #expect(checks.map { $0.variables.keys.filter { $0.hasPrefix("n") }.count } == [20, 1])
    #expect(checks.last?.variables["n0"] == "app-21")
    let lookups = await transport.calls("DeploymentApprovals")
    #expect(lookups.map(\.variables.count) == [10, 1])
    #expect(lookups.last?.variables == ["d0": "DEP_11"])
}

@Test func failedRebuildKeepsCheckingWithTheOldListingAndWarns() async throws {
    let environments = try environmentsData([protectedRepository("app", [("production", ["REQUIRED_REVIEWERS"])])])
    let waiting = try waitingData(["r0": [("DEP_APP", "WAITING")]])
    let approvals = try approvalsData([approval(environment: "production")])
    let empty = try searchData([])
    let transport = MockTransport { query, _ in
        if query.contains("query Identity") { return identity }
        // FailAfterFirst makes every listing after the first fail.
        if query.contains("query ProtectedEnvironments") { return environments }
        if query.contains("query WaitingDeployments") { return waiting }
        if query.contains("query DeploymentApprovals") { return approvals }
        return empty
    }
    let failing = FailAfterFirst(transport, operation: "ProtectedEnvironments")
    let clock = TestClock()
    let service = GitHubService(transport: failing, clock: { clock.now() })
    let scope = RepositoryScope(organization: "example-org")
    _ = try await fetchAfterListing(service, scope)
    clock.advance(DeploymentCheckState.listingMaxAge)
    let rebuilding = try await service.fetch(scope: scope)
    #expect(rebuilding.deployments.count == 1 && rebuilding.warnings.isEmpty)
    await service.deploymentState.waitForBuilds()
    // Newly protected environments could be missing, so say so, but keep the known approvals.
    let outdated = try await service.fetch(scope: scope)
    #expect(outdated.deployments.count == 1)
    #expect(outdated.warnings == [ReviewWarning(reason: .deploymentsOutdated)])
    #expect(await transport.count("ProtectedEnvironments") == 2)
    // The warning stays while the retry runs, until a rebuild succeeds.
    clock.advance(DeploymentCheckState.retryDelay)
    let retrying = try await service.fetch(scope: scope)
    #expect(retrying.warnings == [ReviewWarning(reason: .deploymentsOutdated)])
    await service.deploymentState.waitForBuilds()
    #expect(await transport.count("ProtectedEnvironments") == 3)
}

@Test func concurrentRefreshesShareOneListingBuild() async throws {
    let state = DeploymentCheckState()
    let gate = AsyncStream<Void>.makeStream()
    let builds = TestCounter()
    let build: @Sendable () async throws -> [ProtectedRepository] = {
        builds.increment()
        for await _ in gate.stream { break }
        return [ProtectedRepository(name: "app", environments: ["production"])]
    }
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    #expect(await state.listing("key", now: now, clock: { now }, build: build) == .building)
    #expect(await state.listing("key", now: now, clock: { now }, build: build) == .building)
    gate.continuation.yield()
    await state.waitForBuilds()
    #expect(builds.value == 1)
    #expect(await state.listing("key", now: now, clock: { now }, build: build)
            == .ready([ProtectedRepository(name: "app", environments: ["production"])], fetchedAt: now, rebuildFailed: false))
    // A listing recorded a moment after the caller read the clock is still current.
    #expect(await state.listing("key", now: now.addingTimeInterval(-1), clock: { now }, build: build)
            == .ready([ProtectedRepository(name: "app", environments: ["production"])], fetchedAt: now, rebuildFailed: false))
    #expect(builds.value == 1)
}

@Test func onlyPartialResponsesWithTypedErrorsPassThroughAFailedExit() {
    #expect(GitHubCLITransport.isPartialGraphQLResponse(Data(#"{"data":{"a":null},"errors":[{"type":"NOT_FOUND"}]}"#.utf8)))
    // A GraphQL timeout has no type and keeps its retry classification from gh's message.
    #expect(!GitHubCLITransport.isPartialGraphQLResponse(Data(#"{"data":{"a":null},"errors":[{"message":"timeout"}]}"#.utf8)))
    #expect(!GitHubCLITransport.isPartialGraphQLResponse(Data(#"{"data":null,"errors":[{"type":"RATE_LIMITED"}]}"#.utf8)))
    #expect(!GitHubCLITransport.isPartialGraphQLResponse(Data(#"{"message":"Bad credentials","status":"401"}"#.utf8)))
    #expect(!GitHubCLITransport.isPartialGraphQLResponse(Data("gh: not json".utf8)))
}

@Test func otherErrorsBesideNotFoundStillFailTheCheck() async throws {
    let environments = try environmentsData([protectedRepository("app", [("production", ["REQUIRED_REVIEWERS"])])])
    let waiting = try data(["data": ["r0": NSNull()], "errors": [["type": "NOT_FOUND"], ["type": "FORBIDDEN"]]])
    let empty = try searchData([])
    let transport = MockTransport { query, _ in
        if query.contains("query Identity") { return identity }
        if query.contains("query ProtectedEnvironments") { return environments }
        if query.contains("query WaitingDeployments") { return waiting }
        return empty
    }
    let (_, result) = try await fetchAfterListing(GitHubService(transport: transport), RepositoryScope(organization: "example-org"))
    #expect(result.warnings == [ReviewWarning(reason: .deploymentsUnavailable, organization: "example-org")])
}

@Test func organizationsKeepTheirOwnApprovalsAndWarnings() async throws {
    let environments = try environmentsData([protectedRepository("app", [("production", ["REQUIRED_REVIEWERS"])])])
    let waiting = try waitingData(["r0": [("DEP_APP", "WAITING")]])
    let approvals = try approvalsData([approval(environment: "production"),
                                       approval(environment: "production", owner: "another-org", runID: 601)])
    let empty = try searchData([])
    let transport = MockTransport { query, variables in
        if query.contains("query Identity") { return identity }
        if query.contains("query ProtectedEnvironments") { return environments }
        if query.contains("query WaitingDeployments") {
            if variables["owner"] == "another-org" { throw ReviewError.api }
            return waiting
        }
        if query.contains("query DeploymentApprovals") { return approvals }
        return empty
    }
    let service = GitHubService(transport: transport)
    let scopes = [RepositoryScope(organization: "example-org"), RepositoryScope(organization: "another-org")]
    _ = try await service.fetch(scopes: scopes)
    await service.deploymentState.waitForBuilds()
    let result = try await service.fetch(scopes: scopes)
    // The lookup answered with another organization's run as well; each scope keeps its own.
    #expect(result.deployments.map(\.repositoryFullName) == ["example-org/app"])
    #expect(result.warnings == [ReviewWarning(reason: .deploymentsUnavailable, organization: "another-org")])
}

@Test func onlyTheApprovalQueriesAcceptPartialErrors() async throws {
    let environments = try environmentsData([protectedRepository("gone", [("production", ["REQUIRED_REVIEWERS"])]),
                                             protectedRepository("app", [("production", ["REQUIRED_REVIEWERS"])])])
    let waiting = try waitingData(["r0": nil, "r1": [("DEP_APP", "WAITING")]])
    let approvals = try approvalsData([NSNull(), approval(environment: "production")], notFound: true)
    let empty = try searchData([])
    let base = MockTransport { query, _ in
        if query.contains("query Identity") { return identity }
        if query.contains("query ProtectedEnvironments") { return environments }
        if query.contains("query WaitingDeployments") { return waiting }
        if query.contains("query DeploymentApprovals") { return approvals }
        return empty
    }
    // Behaves like gh: any GraphQL error fails a plain request.
    let strict = StrictTransport(base)
    let service = GitHubService(transport: strict)
    let scope = RepositoryScope(organization: "example-org")
    _ = try await service.fetch(scope: scope)
    await service.deploymentState.waitForBuilds()
    let result = try await service.fetch(scope: scope)
    #expect(result.deployments.map(\.repository) == ["app"] && result.warnings.isEmpty)
    #expect(await strict.partialOperations == ["DeploymentApprovals", "WaitingDeployments"])
}

/// Like gh, fails a plain request whose response carries GraphQL errors.
private actor StrictTransport: GitHubTransport {
    let base: MockTransport
    var partialOperations = Set<String>()
    init(_ base: MockTransport) { self.base = base }
    func request(query: String, variables: [String: String]) async throws -> Data {
        let data = try await base.request(query: query, variables: variables)
        if let object = try JSONSerialization.jsonObject(with: data) as? [String: Any], object["errors"] != nil {
            throw ReviewError.api
        }
        return data
    }
    func requestAllowingPartialErrors(query: String, variables: [String: String]) async throws -> Data {
        if let name = query.firstMatch(of: /query (\w+)/)?.1 { partialOperations.insert(String(name)) }
        return try await base.request(query: query, variables: variables)
    }
}

/// Passes requests through, except that `operation` fails after its first success.
private actor FailAfterFirst: GitHubTransport {
    let base: MockTransport
    let operation: String
    var seen = 0
    init(_ base: MockTransport, operation: String) { self.base = base; self.operation = operation }
    func request(query: String, variables: [String: String]) async throws -> Data {
        let data = try await base.request(query: query, variables: variables)
        guard query.contains("query \(operation)") else { return data }
        seen += 1
        if seen > 1 { throw ReviewError.api }
        return data
    }
}

private final class TestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    func increment() { lock.lock(); defer { lock.unlock() }; count += 1 }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["PRCH_LIVE_ORG"] != nil))
func liveGitHubSmokeTest() async throws {
    let organization = try #require(ProcessInfo.processInfo.environment["PRCH_LIVE_ORG"])
    let service = GitHubService()
    let repos = try await service.repositories(organization: organization)
    let result = try await service.fetch(scopes: [RepositoryScope(organization: organization)])
    #expect(!result.login.isEmpty)
    #expect(result.avatarURL?.host == "avatars.githubusercontent.com")
    #expect(result.pullRequests.allSatisfy { $0.url.host == "github.com" })
    print("Live check: \(repos.count) accessible repositories, \(result.pullRequests.filter { $0.incomingStatus != nil && !$0.isAuthored }.count) incoming, \(result.pullRequests.filter(\.isAuthored).count) authored. No PR data saved.")
}
