import Foundation
import Testing
import ReviewCore
@testable import PRch

private struct StubService: ReviewService {
    func fetch(scope: RepositoryScope) async throws -> ReviewSnapshot { ReviewSnapshot(login: "you", pullRequests: []) }
    func repositories(organization: String) async throws -> [Repository] { [] }
}

@Test @MainActor func initializationUsesValidPreferencesDomain() {
    // Exercise the production (standard UserDefaults) initializer, without network/polling.
    let store = AppStore(service: StubService(), startsPolling: false)
    #expect(!store.isRefreshing)
}

@Test @MainActor func repositorySelectionSurvivesRestart() throws {
    let suite = "dev.prch.tests.\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let first = AppStore(service: StubService(), preferences: preferences, startsPolling: false)
    let selection = RepositoryScope(organization: "example-org", mode: .selected, excludedRepositories: ["legacy"], includeUnspecifiedRepositories: true)
    first.save(selection)
    let restarted = AppStore(service: StubService(), preferences: preferences, startsPolling: false)
    #expect(restarted.scope == selection)
    #expect(!restarted.showSettings)
}

@Test @MainActor func demoDoesNotOverwriteRealScope() throws {
    let suite = "dev.prch.tests.\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let real = RepositoryScope(organization: "real-example", mode: .selected, includedRepositories: ["selected"])
    preferences.set(try JSONEncoder().encode(real), forKey: "scope")
    let demo = AppStore(service: StubService(), isDemo: true, preferences: preferences)
    demo.save(RepositoryScope(organization: "example-org", mode: .selected, includedRepositories: ["sample-web"]))
    let restarted = AppStore(service: StubService(), preferences: preferences, startsPolling: false)
    #expect(restarted.scope == real)
    #expect(demo.snapshot?.pullRequests.isEmpty == false)
    #expect(demo.snapshot?.pullRequests.allSatisfy { $0.repository == "sample-web" } == true)
}

@Test @MainActor func menuBarPreferenceDefaultsAndSurvivesRestart() throws {
    let suite = "dev.prch.tests.\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let store = AppStore(service: StubService(), preferences: preferences, startsPolling: false)
    #expect(store.menuBarStyle == .separateCounts)
    #expect(!store.menuBarIncludesApproved)
    store.menuBarStyle = .dot
    store.menuBarIncludesApproved = true
    let restarted = AppStore(service: StubService(), preferences: preferences, startsPolling: false)
    #expect(restarted.menuBarStyle == .dot)
    #expect(restarted.menuBarIncludesApproved)
    restarted.menuBarIncludesApproved = false
    #expect(!AppStore(service: StubService(), preferences: preferences, startsPolling: false).menuBarIncludesApproved)
    preferences.set("unknown-style", forKey: "menuBarStyle")
    let recovered = AppStore(service: StubService(), preferences: preferences, startsPolling: false)
    #expect(recovered.menuBarStyle == .separateCounts)
}

@Test @MainActor func menuBarApprovedCountsFollowDisplayStatusPendingAndScope() throws {
    let suite = "dev.prch.tests.\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let store = AppStore(isDemo: true, preferences: preferences, startsPolling: false)
    store.language = .english
    let initial = MenuBarImageState(store: store, scale: 2)
    let snapshot = try #require(store.snapshot)
    let approved = try #require(store.activeOutgoing.first { $0.outgoingStatus == .approved })
    let changes = try #require(store.activeOutgoing.first { $0.outgoingStatus == .changes })
    #expect(initial.outgoing == 1)
    #expect(!store.menuBarSummary.contains("approved"))

    store.menuBarIncludesApproved = true
    #expect(store.menuBarOutgoingCount == 2)
    #expect(MenuBarImageState(store: store, scale: 2).outgoing == 2)
    #expect(MenuBarImageState(store: store, scale: 2).reviews == initial.reviews)
    #expect(store.menuBarSummary.contains("My PRs: 1 needing changes + 1 approved"))
    #expect(store.snapshot?.pullRequests == snapshot.pullRequests)
    #expect(store.snapshot?.fetchedAt == snapshot.fetchedAt)

    store.approveWithOneApproval = true
    #expect(store.menuBarOutgoingCount == 4)
    #expect(MenuBarImageState(store: store, scale: 2).outgoing == 4)
    #expect(store.unreadActivityCount == 0)
    store.approveWithOneApproval = false
    #expect(store.menuBarOutgoingCount == 2)
    store.setPending(true, for: approved)
    #expect(store.menuBarOutgoingCount == 1)
    #expect(store.menuBarSummary.contains("My PRs: 1 needing changes + 0 approved"))
    store.setPending(true, for: changes)
    #expect(MenuBarImageState(store: store, scale: 2).outgoing == 0)
    store.setPending(false, for: approved)
    #expect(MenuBarImageState(store: store, scale: 2).outgoing == 1)
    store.menuBarIncludesApproved = false
    #expect(MenuBarImageState(store: store, scale: 2).outgoing == 0)
    store.menuBarIncludesApproved = true
    store.setPending(false, for: changes)
    store.save(RepositoryScope(organization: "example-org", mode: .selected, includedRepositories: ["sample-web"]))
    #expect(store.menuBarOutgoingCount == 1)
    store.save(RepositoryScope(organization: "example-org", mode: .selected, includedRepositories: ["sample-api"]))
    #expect(store.menuBarOutgoingCount == 1)
    #expect(store.changesRequestedCount == 0)
    #expect(store.approvedCount == 1)
    #expect(store.unreadActivityCount == 0)
}

@Test @MainActor func singleApprovalPreferenceAppliesImmediatelyAndSurvivesRestart() throws {
    let suite = "dev.prch.tests.\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let store = AppStore(isDemo: true, preferences: preferences, startsPolling: false)
    let pr = try #require(store.outgoing.first { $0.outgoingStatus == .waiting })
    let snapshot = try #require(store.snapshot)
    let incomingCount = store.pendingCount
    let changesCount = store.changesRequestedCount
    #expect(!store.approveWithOneApproval)
    #expect(store.outgoingStatus(for: pr) == .waiting)

    store.approveWithOneApproval = true
    #expect(store.outgoingStatus(for: pr) == .approved)
    #expect(store.snapshot?.fetchedAt == snapshot.fetchedAt)
    #expect(store.snapshot?.pullRequests == snapshot.pullRequests)
    #expect(store.pendingCount == incomingCount)
    #expect(store.changesRequestedCount == changesCount)
    #expect(store.unreadActivityCount == 0)
    store.refresh()
    #expect(store.outgoingStatus(for: try #require(store.outgoing.first { $0.id == pr.id })) == .approved)
    #expect(store.unreadActivityCount == 0)

    store.setPending(true, for: pr)
    #expect(store.outgoingStatus(for: try #require(store.pendingOutgoing.first)) == .approved)
    let restarted = AppStore(isDemo: true, preferences: preferences, startsPolling: false)
    #expect(restarted.approveWithOneApproval)
    #expect(restarted.outgoingStatus(for: try #require(restarted.pendingOutgoing.first)) == .approved)
    restarted.approveWithOneApproval = false
    #expect(restarted.outgoingStatus(for: pr) == .waiting)
    restarted.refresh()
    #expect(restarted.unreadActivityCount == 0)
    #expect(!AppStore(isDemo: true, preferences: preferences, startsPolling: false).approveWithOneApproval)
}

@Test @MainActor func legacyScopeMigratesToIndependentOrganizations() throws {
    let suite = "dev.prch.tests.\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let legacy = RepositoryScope(organization: "example-org", mode: .selected,
                                 excludedRepositories: ["app"], includeUnspecifiedRepositories: true)
    preferences.set(try JSONEncoder().encode(legacy), forKey: "scope")
    let store = AppStore(service: StubService(), preferences: preferences, startsPolling: false)
    #expect(store.scopes == [legacy])
    let other = RepositoryScope(organization: "another-org", mode: .selected, includedRepositories: ["app"])
    store.save([legacy, other])
    let restarted = AppStore(service: StubService(), preferences: preferences, startsPolling: false)
    #expect(restarted.scopes == [legacy, other])
    #expect(!restarted.scopes[0].contains(owner: "example-org", name: "app"))
    #expect(restarted.scopes[1].contains(owner: "another-org", name: "app"))
    restarted.save([other])
    #expect(AppStore(service: StubService(), preferences: preferences, startsPolling: false).scopes == [other])
}

@Test @MainActor func pendingExcludesBothTabsFromCountsAndCanBeRestored() throws {
    let suite = "dev.prch.tests.\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let store = AppStore(isDemo: true, preferences: preferences, startsPolling: false)
    let pr = try #require(store.outgoing.first { $0.outgoingStatus == .changes })
    let incomingCount = store.pendingCount
    let outgoingCount = store.outgoing.count
    #expect(store.changesRequestedCount == 1)
    store.setPending(true, for: pr)
    store.setPending(true, for: pr)
    #expect(store.pendingOutgoing.map(\.id) == [pr.id])
    #expect(store.activeOutgoing.count == outgoingCount - 1)
    #expect(store.changesRequestedCount == 0)
    #expect(store.pendingCount == incomingCount)
    #expect(store.outgoing.first { $0.id == pr.id }?.outgoingStatus == .changes)
    let incoming = try #require(store.incoming.first)
    store.setPending(true, for: incoming)
    #expect(store.isPending(incoming))
    #expect(store.pendingIncoming.map(\.id) == [incoming.id])
    #expect(store.activeIncoming.count == store.incoming.count - 1)
    #expect(store.pendingCount == incomingCount - 1)
    #expect(store.pendingOutgoing.count == 1)
    store.setPending(false, for: incoming)
    #expect(store.pendingCount == incomingCount)
    #expect(store.pendingIncoming.isEmpty)
    store.setPending(false, for: pr)
    #expect(store.pendingOutgoing.isEmpty)
    #expect(store.activeOutgoing.count == outgoingCount)
    #expect(store.changesRequestedCount == 1)
}

@Test @MainActor func pendingPersistsAcrossRefreshRestartAndRepositorySelection() throws {
    let suite = "dev.prch.tests.\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let store = AppStore(isDemo: true, preferences: preferences, startsPolling: false)
    let pr = try #require(store.outgoing.first)
    store.setPending(true, for: pr)
    let incoming = try #require(store.incoming.first)
    store.setPending(true, for: incoming)
    store.refresh()
    #expect(store.isPending(pr))
    store.save(RepositoryScope(organization: "example-org", mode: .selected, includedRepositories: ["sample-api"]))
    #expect(store.pendingOutgoing.isEmpty)
    store.save(RepositoryScope(organization: "example-org"))
    #expect(store.pendingOutgoing.map(\.id) == [pr.id])
    let restarted = AppStore(isDemo: true, preferences: preferences, startsPolling: false)
    #expect(restarted.pendingOutgoing.map(\.id) == [pr.id])
    #expect(restarted.pendingIncoming.map(\.id) == [incoming.id])
    restarted.setPending(false, for: pr)
    #expect(AppStore(isDemo: true, preferences: preferences, startsPolling: false).pendingOutgoing.isEmpty)
}

private actor PendingService: ReviewService {
    var snapshot = DemoData.snapshot
    func update(login: String, prs: [PullRequest]) { snapshot = ReviewSnapshot(login: login, pullRequests: prs) }
    func fetch(scope: RepositoryScope) async throws -> ReviewSnapshot { snapshot }
    func repositories(organization: String) async throws -> [Repository] { [] }
}

@Test @MainActor func pendingIsAccountScopedAndUsesPRIdentity() async throws {
    let suite = "dev.prch.tests.\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let service = PendingService()
    let store = AppStore(service: service, preferences: preferences, startsPolling: false)
    store.save(RepositoryScope(organization: "example-org"))
    for await refreshing in store.$isRefreshing.values { if !refreshing { break } }
    let pr = try #require(store.outgoing.first)
    store.setPending(true, for: pr)
    var other = pr
    other.id = "another-pr-id"
    other.repositoryOwner = "another-org"
    #expect(!store.isPending(other)) // Same PR number, different node ID.
    await service.update(login: "another-user", prs: [pr])
    store.refresh()
    for await refreshing in store.$isRefreshing.values { if !refreshing { break } }
    #expect(!store.isPending(pr))
    #expect(store.pendingOutgoing.isEmpty)
    #expect(store.activeOutgoing == [pr])
    await service.update(login: "YOU", prs: [pr])
    store.refresh()
    for await refreshing in store.$isRefreshing.values { if !refreshing { break } }
    #expect(store.isPending(pr))
    #expect(store.pendingOutgoing == [pr])
    #expect(store.activeOutgoing.isEmpty)
    // A newer review state does not silently restore the user's deferred PR.
    var updated = pr
    updated.outgoingStatus = .changes
    await service.update(login: "you", prs: [updated])
    store.refresh()
    for await refreshing in store.$isRefreshing.values { if !refreshing { break } }
    #expect(store.pendingOutgoing.map(\.id) == [pr.id])
    #expect(store.pendingOutgoing.first?.outgoingStatus == .changes)
    #expect(store.changesRequestedCount == 0)
    await service.update(login: "you", prs: []) // Closed/merged PR is absent.
    store.refresh()
    for await refreshing in store.$isRefreshing.values { if !refreshing { break } }
    #expect(store.pendingOutgoing.isEmpty)
    #expect(store.activeOutgoing.isEmpty)
}

@Test @MainActor func changingScopeImmediatelyClearsAllCachedLists() async throws {
    let suite = "dev.prch.tests.\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let store = AppStore(service: PendingService(), preferences: preferences, startsPolling: false)
    store.save(RepositoryScope(organization: "example-org"))
    for await refreshing in store.$isRefreshing.values { if !refreshing { break } }
    let incoming = try #require(store.incoming.first)
    let outgoing = try #require(store.outgoing.first)
    store.setPending(true, for: incoming)
    store.setPending(true, for: outgoing)
    store.save(RepositoryScope(organization: "another-org"))
    #expect(store.snapshot == nil)
    #expect(store.incoming.isEmpty && store.outgoing.isEmpty)
    #expect(store.activeIncoming.isEmpty && store.activeOutgoing.isEmpty)
    #expect(store.pendingIncoming.isEmpty && store.pendingOutgoing.isEmpty)
    #expect(!store.isPending(incoming) && !store.isPending(outgoing))
    for await refreshing in store.$isRefreshing.values { if !refreshing { break } }
    #expect(store.incoming.isEmpty && store.outgoing.isEmpty)
}

@Test @MainActor func menuBarImageCacheTracksCountsStylesAndScale() throws {
    let suite = "dev.prch.tests.\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let store = AppStore(isDemo: true, preferences: preferences, startsPolling: false)
    let initial = MenuBarImageState(store: store, scale: 2)
    store.showSettings = true
    store.showCI = false
    store.language = .japanese
    store.toggleRepository("example-org/sample-web")
    #expect(MenuBarImageState(store: store, scale: 2) == initial)
    #expect(MenuBarImageState(store: store, scale: 1) != initial)
    let pr = try #require(store.activeIncoming.first { $0.incomingStatus?.needsReview == true })
    store.setPending(true, for: pr)
    #expect(MenuBarImageState(store: store, scale: 2) != initial)
    store.setPending(false, for: pr)
    #expect(MenuBarImageState(store: store, scale: 2) == initial)
    store.menuBarStyle = .dot
    #expect(MenuBarImageState(store: store, scale: 2) != initial)
    store.menuBarStyle = .separateCounts
    store.activityIndicatorStyle = .count
    #expect(MenuBarImageState(store: store, scale: 2) != initial)
}

@Test @MainActor func repositoryCollapsePersistsWithoutChangingCountsOrPendingState() throws {
    let suite = "dev.prch.tests.\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let store = AppStore(isDemo: true, preferences: preferences, startsPolling: false)
    let pr = try #require(store.incoming.first)
    let incomingIDs = store.activeIncoming.map(\.id)
    let outgoingIDs = store.activeOutgoing.map(\.id)
    let count = store.pendingCount
    store.toggleRepository(pr.repositoryFullName.uppercased())
    #expect(store.isRepositoryCollapsed(pr.repositoryFullName))
    #expect(!store.isRepositoryCollapsed("another-org/\(pr.repository)"))
    #expect(store.activeIncoming.map(\.id) == incomingIDs)
    #expect(store.activeOutgoing.map(\.id) == outgoingIDs)
    #expect(store.pendingCount == count)
    #expect(!store.isPending(pr))
    store.refresh()
    let restarted = AppStore(isDemo: true, preferences: preferences, startsPolling: false)
    #expect(restarted.isRepositoryCollapsed(pr.repositoryFullName))
    restarted.toggleRepository(pr.repositoryFullName)
    #expect(!AppStore(isDemo: true, preferences: preferences, startsPolling: false).isRepositoryCollapsed(pr.repositoryFullName))
}

@Test @MainActor func repositoryReorderingMovesBothWaysAndSurvivesRestart() throws {
    let suite = "dev.prch.tests.\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let store = AppStore(isDemo: true, preferences: preferences, startsPolling: false)
    let api = "example-org/sample-api", docs = "example-org/sample-docs", web = "example-org/sample-web"
    let ids = [web, api, docs, api.uppercased()]
    #expect(store.orderedRepositoryIDs(ids) == [api, docs, web])
    #expect(store.moveRepository(api.uppercased(), to: web))
    #expect(store.orderedRepositoryIDs(ids) == [docs, web, api])
    #expect(store.moveRepository(api, to: docs))
    #expect(store.orderedRepositoryIDs(ids) == [api, docs, web])
    #expect(store.moveRepository(web, to: api))
    store.refresh()
    let restarted = AppStore(isDemo: true, preferences: preferences, startsPolling: false)
    #expect(restarted.orderedRepositoryIDs(ids) == [web, api, docs])
    #expect(!restarted.moveRepository(web, to: web))
    #expect(!restarted.moveRepository("another-org/sample-web", to: api))
    #expect(!restarted.moveRepository(web, to: "another-org/sample-api"))
    #expect(restarted.orderedRepositoryIDs(ids) == [web, api, docs])
}

@Test @MainActor func repositoryLayoutRetainsHiddenRepositoriesAndAppendsNewOnes() throws {
    let suite = "dev.prch.tests.\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let store = AppStore(isDemo: true, preferences: preferences, startsPolling: false)
    let api = "example-org/sample-api", docs = "example-org/sample-docs", web = "example-org/sample-web"
    store.moveRepository(web, to: api)
    store.toggleRepository(docs)
    store.save(RepositoryScope(organization: "example-org", mode: .selected, includedRepositories: ["sample-api", "sample-web"]))
    #expect(store.orderedRepositoryIDs([api, web]) == [web, api])
    store.moveRepository(api, to: web)
    store.save(RepositoryScope(organization: "example-org"))
    #expect(store.orderedRepositoryIDs([api, docs, web]) == [api, web, docs])
    #expect(store.isRepositoryCollapsed(docs))
    let newIDs = ["example-org/sample-worker", "another-org/sample-api"]
    #expect(store.orderedRepositoryIDs([api, docs, web] + newIDs) == [api, web, docs] + newIDs.reversed())
    #expect(!store.isRepositoryCollapsed("another-org/sample-docs"))
}

@Test @MainActor func deploymentApprovalsCountTowardIncomingAndFollowScope() throws {
    let suite = "dev.prch.tests.\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let store = AppStore(isDemo: true, preferences: preferences, startsPolling: false)
    store.language = .english
    #expect(store.deploymentCount == 2)
    #expect(store.deployments.map(\.repository) == ["sample-api", "sample-web"])
    #expect(store.menuBarIncomingCount == store.pendingCount + 2)
    #expect(MenuBarImageState(store: store, scale: 2).reviews == store.menuBarIncomingCount)
    #expect(store.menuBarSummary.hasSuffix("\nDeployments awaiting your approval: 2"))
    // Local Pending applies to pull requests only; approvals keep counting.
    let review = try #require(store.activeIncoming.first { $0.incomingStatus?.needsReview == true })
    store.setPending(true, for: review)
    #expect(store.menuBarIncomingCount == store.pendingCount + 2)
    store.save(RepositoryScope(organization: "example-org", mode: .selected, includedRepositories: ["sample-web"]))
    #expect(store.deployments.map(\.repository) == ["sample-web"])
    store.save(RepositoryScope(organization: "example-org", mode: .selected, includedRepositories: ["sample-docs"]))
    #expect(store.deploymentCount == 0)
    #expect(!store.menuBarSummary.contains("Deployments awaiting"))
}

private actor CancelCountingService: ReviewService {
    var cancellations = 0
    func fetch(scope: RepositoryScope) async throws -> ReviewSnapshot { ReviewSnapshot(login: "you", pullRequests: []) }
    func repositories(organization: String) async throws -> [Repository] { [] }
    func cancelBackgroundWork() async { cancellations += 1 }
}

@Test @MainActor func pausedRefreshStopsBackgroundWorkItStarted() async throws {
    let suite = "dev.prch.tests.\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let service = CancelCountingService()
    let store = AppStore(service: service, preferences: preferences, startsPolling: false)
    store.save(RepositoryScope(organization: "example-org"))
    for await refreshing in store.$isRefreshing.values { if !refreshing { break } }
    #expect(await service.cancellations == 0)
    store.autoRefreshEnabled = false
    for _ in 0..<1_000 { if await service.cancellations > 0 { break }; await Task.yield() }
    #expect(await service.cancellations == 1)
    // A manual refresh while paused stops what it started in the background.
    store.refresh()
    for await refreshing in store.$isRefreshing.values { if !refreshing { break } }
    #expect(await service.cancellations == 2)
}

@Test func pullRequestInboxURLPointsAtGitHub() {
    let url = AppStore.pullRequestInboxURL
    #expect(url.scheme == "https")
    #expect(url.host == "github.com")
    #expect(url.path == "/pulls/inbox")
}
