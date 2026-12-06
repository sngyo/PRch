import AppKit
import Combine
import Foundation
import ReviewCore

enum ConnectionStatus: Equatable { case live, paused, failing }

@MainActor
final class AppStore: ObservableObject {
    @Published private(set) var scopes: [RepositoryScope]
    var scope: RepositoryScope { scopes.first ?? RepositoryScope() }
    @Published private(set) var snapshot: ReviewSnapshot? { didSet { rebuildPullRequestLists() } }
    @Published private(set) var isRefreshing = false
    @Published private(set) var failure: ReviewError?
    @Published private(set) var nextRefreshAt: Date?
    var error: String? { failure.map(l10n.error) }
    var l10n: L10n { L10n(language: language) }
    struct RepositoryListState {
        var repositories: [Repository] = []
        var isLoading = false
        var error: ReviewError?
    }
    @Published private(set) var repositoryLists: [String: RepositoryListState] = [:]
    @Published private(set) var repositoryOrder: [String] = []
    @Published private(set) var collapsedRepositories: Set<String> = []
    @Published private var pendingPRIDsByAccount: [String: [String]] = [:] { didSet { rebuildPullRequestLists() } }
    @Published private var starredPRIDsByAccount: [String: [String]] = [:] { didSet { rebuildPullRequestLists() } }
    @Published private(set) var activityTracker = ActivityTracker()
    @Published var activityIndicatorStyle = ActivityIndicatorStyle.dot { didSet { defaults.set(activityIndicatorStyle.rawValue, forKey: "activityIndicatorStyle") } }
    @Published var showSettings = false
    @Published var language = AppLanguage.system { didSet { defaults.set(language.rawValue, forKey: "language") } }
    @Published var defaultIncoming = "pending" { didSet { defaults.set(defaultIncoming, forKey: "defaultIncoming") } }
    @Published var showCI = true { didSet { defaults.set(showCI, forKey: "showCI") } }
    @Published var approveWithOneApproval = false { didSet { defaults.set(approveWithOneApproval, forKey: "approveWithOneApproval") } }
    @Published var menuBarStyle = MenuBarStyle.separateCounts { didSet { defaults.set(menuBarStyle.rawValue, forKey: "menuBarStyle") } }
    @Published var menuBarIncludesApproved = false { didSet { defaults.set(menuBarIncludesApproved, forKey: "menuBarIncludesApproved") } }
    @Published var refreshInterval = 120 {
        didSet {
            defaults.set(refreshInterval, forKey: "refreshInterval")
            if !isRefreshing { scheduleNextRefresh() }
        }
    }
    /// While off, PRch never contacts GitHub on its own: no polling and no retries.
    @Published var autoRefreshEnabled = true {
        didSet {
            defaults.set(autoRefreshEnabled, forKey: "autoRefreshEnabled")
            guard autoRefreshEnabled != oldValue else { return }
            if autoRefreshEnabled {
                refresh()
            } else {
                pollingTask?.cancel()
                nextRefreshAt = nil
                // An environment listing may still be paging through a large organization.
                Task { [service] in await service.cancelBackgroundWork() }
            }
        }
    }
    let isDemo: Bool
    let keyboard: KeyboardSettings
    private let defaults: UserDefaults
    private let service: any ReviewService
    private let pollsAutomatically: Bool
    private let refreshTiming: RefreshTiming
    private var refreshTask: Task<Void, Never>?
    private var pollingTask: Task<Void, Never>?
    private var repositoryTasks: [String: Task<Void, Never>] = [:]
    private var refreshID = UUID()
    private var repositoryRequestIDs: [String: UUID] = [:]
    private var failureCount = 0
    private var pullRequestLists = PullRequestLists()

    init(service: any ReviewService = GitHubService(), isDemo: Bool = false, preferences: UserDefaults? = nil, startsPolling: Bool = true, demoActivity: Bool = false,
         refreshTiming: RefreshTiming? = nil) {
        self.service = service
        self.isDemo = isDemo
        self.pollsAutomatically = startsPolling && !isDemo
        // Construct the MainActor-isolated default here: Swift 6.1 crashes when
        // an isolated default argument is used from a stored-property initializer.
        self.refreshTiming = refreshTiming ?? RefreshTiming()
        // A suite named after the running bundle can return nil. Use the application's
        // standard domain; a separate suite is only needed for synthetic demo data.
        defaults = preferences ?? (isDemo ? UserDefaults(suiteName: "dev.prch.demo") ?? .standard : .standard)
        keyboard = KeyboardSettings(defaults: defaults)
        if let saved = defaults.data(forKey: "scopes").flatMap({ try? JSONDecoder().decode([RepositoryScope].self, from: $0) }) {
            scopes = saved
        } else if let legacy = defaults.data(forKey: "scope").flatMap({ try? JSONDecoder().decode(RepositoryScope.self, from: $0) }), legacy.isValid {
            scopes = [legacy]
        } else {
            scopes = []
        }
        pendingPRIDsByAccount = defaults.dictionary(forKey: "pendingPRIDsByAccount") as? [String: [String]] ?? [:]
        starredPRIDsByAccount = defaults.dictionary(forKey: "starredPRIDsByAccount") as? [String: [String]] ?? [:]
        repositoryOrder = defaults.stringArray(forKey: "repositoryOrder") ?? []
        collapsedRepositories = Set(defaults.stringArray(forKey: "collapsedRepositories") ?? [])
        activityTracker = defaults.data(forKey: "activityTracker").flatMap { try? JSONDecoder().decode(ActivityTracker.self, from: $0) } ?? ActivityTracker()
        activityIndicatorStyle = defaults.string(forKey: "activityIndicatorStyle").flatMap(ActivityIndicatorStyle.init(rawValue:)) ?? .dot
        language = defaults.string(forKey: "language").flatMap(AppLanguage.init(rawValue:)) ?? .system
        defaultIncoming = defaults.string(forKey: "defaultIncoming") ?? "pending"
        showCI = defaults.object(forKey: "showCI") as? Bool ?? true
        approveWithOneApproval = defaults.bool(forKey: "approveWithOneApproval")
        menuBarStyle = defaults.string(forKey: "menuBarStyle").flatMap(MenuBarStyle.init(rawValue:)) ?? .separateCounts
        menuBarIncludesApproved = defaults.bool(forKey: "menuBarIncludesApproved")
        refreshInterval = max(60, defaults.integer(forKey: "refreshInterval") == 0 ? 120 : defaults.integer(forKey: "refreshInterval"))
        autoRefreshEnabled = defaults.object(forKey: "autoRefreshEnabled") as? Bool ?? true
        if isDemo {
            scopes = [RepositoryScope(organization: "example-org")]
            if demoActivity {
                activityTracker = ActivityTracker()
                activityTracker.ingest(DemoData.beforeActivity, scopes: scopes, pendingIDs: [])
            }
            acceptSnapshot(DemoData.snapshot)
        } else {
            showSettings = !scope.isValid
            if pollsAutomatically && autoRefreshEnabled { refresh() }
        }
    }

    deinit {
        pollingTask?.cancel()
        refreshTask?.cancel()
    }

    var incoming: [PullRequest] { pullRequestLists.incoming }
    var outgoing: [PullRequest] { pullRequestLists.outgoing }
    var activeIncoming: [PullRequest] { pullRequestLists.activeIncoming }
    var pendingIncoming: [PullRequest] { pullRequestLists.pendingIncoming }
    var activeOutgoing: [PullRequest] { pullRequestLists.activeOutgoing }
    var pendingOutgoing: [PullRequest] { pullRequestLists.pendingOutgoing }
    /// Runs waiting for this account's approval, newest first across organizations.
    private(set) var deployments: [PendingDeployment] = []

    // These partitions and local markers depend on fetched PRs and this account's saved IDs.
    // Reuse them across tab switches, hover updates and unrelated preferences.
    private func rebuildPullRequestLists() {
        pullRequestLists = PullRequestLists(snapshot: snapshot, pendingIDsByAccount: pendingPRIDsByAccount,
                                           starredIDsByAccount: starredPRIDsByAccount)
        deployments = (snapshot?.deployments ?? []).sorted {
            $0.waitingSince == $1.waitingSince ? $0.id < $1.id : $0.waitingSince > $1.waitingSince
        }
    }

    func outgoingStatus(for pr: PullRequest) -> ReviewStatus {
        pr.outgoingStatus(approveWithOneApproval: approveWithOneApproval)
    }

    // Full, case-insensitive names keep layout stable when scopes or display names change.
    func isRepositoryCollapsed(_ repositoryID: String) -> Bool {
        collapsedRepositories.contains(repositoryID.lowercased())
    }

    func toggleRepository(_ repositoryID: String) {
        let id = repositoryID.lowercased()
        if !collapsedRepositories.insert(id).inserted { collapsedRepositories.remove(id) }
        defaults.set(collapsedRepositories.sorted(), forKey: "collapsedRepositories")
    }

    func orderedRepositoryIDs(_ repositoryIDs: [String]) -> [String] {
        let positions = Dictionary(repositoryOrder.enumerated().map { ($0.element.lowercased(), $0.offset) },
                                   uniquingKeysWith: min)
        return Set(repositoryIDs.map { $0.lowercased() }).sorted {
            let a = positions[$0] ?? Int.max
            let b = positions[$1] ?? Int.max
            return a == b ? $0.localizedStandardCompare($1) == .orderedAscending : a < b
        }
    }

    @discardableResult
    func moveRepository(_ repositoryID: String, to targetID: String) -> Bool {
        let source = repositoryID.lowercased(), target = targetID.lowercased()
        let available = snapshot?.pullRequests.map { $0.repositoryFullName.lowercased() } ?? []
        guard source != target, available.contains(source), available.contains(target) else { return false }
        // Keep absent/filtered repositories in the saved order so they return to their place.
        var order = orderedRepositoryIDs(repositoryOrder + available)
        guard let from = order.firstIndex(of: source), let to = order.firstIndex(of: target) else { return false }
        order.remove(at: from)
        order.insert(source, at: to)
        repositoryOrder = order
        defaults.set(order, forKey: "repositoryOrder")
        return true
    }

    func isPending(_ pr: PullRequest) -> Bool {
        pullRequestLists.pendingIDs.contains(pr.id)
    }

    func isStarred(_ pr: PullRequest) -> Bool {
        pullRequestLists.starredIDs.contains(pr.id)
    }

    func setStarred(_ starred: Bool, for pr: PullRequest) {
        guard let snapshot,
              snapshot.pullRequests.contains(where: { $0.id == pr.id }) else { return }
        let login = snapshot.login.lowercased()
        var ids = Set(starredPRIDsByAccount[login] ?? [])
        if starred { ids.insert(pr.id) } else { ids.remove(pr.id) }
        starredPRIDsByAccount[login] = ids.sorted()
        // Retain markers across scope changes and absent PRs, storing no PR content.
        defaults.set(starredPRIDsByAccount, forKey: "starredPRIDsByAccount")
    }

    func setPending(_ pending: Bool, for pr: PullRequest) {
        guard let snapshot,
              snapshot.pullRequests.contains(where: { $0.id == pr.id }) else { return }
        let login = snapshot.login.lowercased()
        var ids = Set(pendingPRIDsByAccount[login] ?? [])
        if pending { ids.insert(pr.id) } else { ids.remove(pr.id) }
        pendingPRIDsByAccount[login] = ids.sorted()
        // Keep IDs when a repository is deselected or absent from a refresh.
        // Only opaque PR IDs and account keys persist, never PR content.
        defaults.set(pendingPRIDsByAccount, forKey: "pendingPRIDsByAccount")
        activityTracker.clear(id: pr.id, account: login)
        persistActivity()
    }

    func activity(for pr: PullRequest) -> PRActivity? {
        guard !isPending(pr), let login = snapshot?.login else { return nil }
        return activityTracker.activity(for: pr.id, account: login)
    }

    func activityReceipt(for pr: PullRequest) -> ActivityReceipt? {
        guard let activity = activity(for: pr), let login = snapshot?.login else { return nil }
        return ActivityReceipt(account: login.lowercased(), prID: pr.id, revision: activity.revision)
    }

    func activityReceipts(incoming: Bool) -> Set<ActivityReceipt> {
        Set((incoming ? activeIncoming : activeOutgoing).compactMap { activityReceipt(for: $0) })
    }

    var unreadActivityCount: Int {
        (incoming + outgoing).filter { activity(for: $0) != nil }.count
    }

    func acknowledgeActivity(_ receipts: Set<ActivityReceipt>) {
        guard !receipts.isEmpty else { return }
        activityTracker.acknowledge(receipts)
        persistActivity()
    }

    private func persistActivity() {
        if let data = try? JSONEncoder().encode(activityTracker) { defaults.set(data, forKey: "activityTracker") }
    }

    private func acceptSnapshot(_ result: ReviewSnapshot) {
        activityTracker.ingest(result, scopes: scopes,
                               pendingIDs: Set(pendingPRIDsByAccount[result.login.lowercased()] ?? []))
        snapshot = result
        persistActivity()
    }

    var pendingCount: Int { activeIncoming.filter { $0.incomingStatus?.needsReview == true }.count }
    var changesRequestedCount: Int { activeOutgoing.filter { $0.outgoingStatus == .changes }.count }
    var approvedCount: Int { activeOutgoing.filter { outgoingStatus(for: $0) == .approved }.count }
    var menuBarOutgoingCount: Int { changesRequestedCount + (menuBarIncludesApproved ? approvedCount : 0) }
    var deploymentCount: Int { snapshot?.deployments.count ?? 0 }
    /// ↓ counts everything waiting on this account: reviews and deployment approvals.
    var menuBarIncomingCount: Int { pendingCount + deploymentCount }
    var menuBarSummary: String {
        if !autoRefreshEnabled { return l10n.text("common.appMessage", l10n.text("autoRefresh.paused")) }
        if let error { return l10n.text("common.appMessage", error) }
        guard snapshot != nil else { return l10n.text("common.appMessage", l10n.text(isRefreshing ? "connection.loading" : "connection.disconnected")) }
        let organizations = scopes.map(\.organization).joined(separator: ", ")
        let summary = menuBarIncludesApproved
            ? l10n.text("menu.summaryIncludingApproved", pendingCount, changesRequestedCount, approvedCount, organizations)
            : l10n.text("menu.summary", pendingCount, changesRequestedCount, organizations)
        let deployments = deploymentCount > 0 ? "\n" + l10n.text("menu.summaryDeployments", deploymentCount) : ""
        // ↓ silently drops approvals that could not be checked, so say so here.
        let unchecked = (snapshot?.warnings ?? []).filter { [.deploymentsUnavailable, .deploymentsOutdated].contains($0.reason) }
            .map { "\n" + l10n.warning($0) }.joined()
        return summary + " · " + l10n.text("activity.unreadCount", unreadActivityCount) + deployments + unchecked
    }
    var hasStaleData: Bool { error != nil && snapshot != nil }
    /// Panel status; a pause outranks an error because no retry is running.
    var connectionStatus: ConnectionStatus { !autoRefreshEnabled ? .paused : failure != nil ? .failing : .live }
    /// Nothing has been fetched yet, so an empty list must not read as "no matching PRs".
    var showsNotLoadedMessage: Bool { snapshot == nil && (failure != nil || !autoRefreshEnabled) }

    func save(_ newScope: RepositoryScope) { save([newScope]) }

    func save(_ newScopes: [RepositoryScope]) {
        guard !newScopes.isEmpty, newScopes.allSatisfy(\.isValid),
              Set(newScopes.map { $0.organization.lowercased() }).count == newScopes.count else { return }
        let changed = newScopes != scopes
        scopes = newScopes
        if !isDemo, let data = try? JSONEncoder().encode(newScopes) { defaults.set(data, forKey: "scopes") }
        if changed {
            snapshot = nil
            failureCount = 0
            failure = nil
        }
        showSettings = false
        refresh()
    }

    func refresh() {
        guard !isDemo else {
            let demo = DemoData.snapshot
            acceptSnapshot(ReviewSnapshot(login: "you", pullRequests: demo.pullRequests.filter {
                pr in scopes.contains { $0.contains(owner: pr.repositoryOwner, name: pr.repository) }
            }, deployments: demo.deployments.filter { deployment in
                scopes.contains { $0.contains(owner: deployment.repositoryOwner, name: deployment.repository) }
            }))
            return
        }
        guard !scopes.isEmpty, scopes.allSatisfy(\.isValid) else { return }
        pollingTask?.cancel()
        nextRefreshAt = nil
        refreshTask?.cancel()
        let id = UUID()
        refreshID = id
        let requestedScopes = scopes
        isRefreshing = true
        refreshTask = Task { [weak self, service] in
            let outcome: Result<ReviewSnapshot, any Error>
            do { outcome = .success(try await service.fetch(scopes: requestedScopes)) }
            catch { outcome = .failure(error) }
            // While paused, the refresh button fetches once: stop any environment listing that
            // refresh started in the background.
            if self?.autoRefreshEnabled != true { await service.cancelBackgroundWork() }
            guard !Task.isCancelled, let self, self.refreshID == id else { return }
            switch outcome {
            case .success(let result):
                self.acceptSnapshot(result)
                self.failureCount = 0
                self.failure = nil
            case .failure(let error):
                let failure = (error as? ReviewError) ?? .api
                self.failureCount = self.failure == failure ? min(self.failureCount + 1, 4) : 1
                self.failure = failure
            }
            self.isRefreshing = false
            self.scheduleNextRefresh()
        }
    }

    func repositoryList(for organization: String) -> RepositoryListState {
        repositoryLists[organization.lowercased()] ?? RepositoryListState()
    }

    func loadRepositories(organization: String) {
        let key = organization.lowercased()
        repositoryTasks[key]?.cancel()
        let id = UUID()
        repositoryRequestIDs[key] = id
        guard RepositoryScope(organization: organization).isValid else { return }
        if isDemo {
            repositoryLists[key] = RepositoryListState(repositories: DemoData.repositories)
            return
        }
        repositoryLists[key] = RepositoryListState(isLoading: true)
        repositoryTasks[key] = Task { [weak self, service] in
            do {
                let result = try await service.repositories(organization: organization)
                guard !Task.isCancelled, let self, self.repositoryRequestIDs[key] == id else { return }
                self.repositoryLists[key] = RepositoryListState(repositories: result)
            } catch {
                guard !Task.isCancelled, let self, self.repositoryRequestIDs[key] == id else { return }
                self.repositoryLists[key] = RepositoryListState(error: (error as? ReviewError) ?? .api)
            }
        }
    }

    private func scheduleNextRefresh() {
        guard pollsAutomatically, autoRefreshEnabled, !isRefreshing, !scopes.isEmpty, scopes.allSatisfy(\.isValid) else { return }
        pollingTask?.cancel()
        let delay = RefreshTiming.delay(interval: refreshInterval, failure: failure, failureCount: failureCount)
        nextRefreshAt = refreshTiming.now().addingTimeInterval(delay)
        pollingTask = Task { [weak self, refreshTiming] in
            do { try await refreshTiming.sleep(delay) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.refresh()
        }
    }

    func open(_ url: URL) {
        guard url.scheme == "https", url.host == "github.com" else { return }
        NSWorkspace.shared.open(url)
    }

    nonisolated static let pullRequestInboxURL = URL(string: "https://github.com/pulls/inbox")!

    func openPullRequestInbox() { open(Self.pullRequestInboxURL) }

    func openOrganization() {
        guard !scopes.isEmpty, scopes.allSatisfy(\.isValid) else { return }
        var components = URLComponents(string: "https://github.com/pulls")!
        components.queryItems = [URLQueryItem(name: "q", value: "is:pr is:open " + scopes.map { "org:\($0.organization)" }.joined(separator: " "))]
        if let url = components.url { open(url) }
    }
}

private struct PullRequestLists {
    var incoming: [PullRequest] = []
    var outgoing: [PullRequest] = []
    var activeIncoming: [PullRequest] = []
    var pendingIncoming: [PullRequest] = []
    var activeOutgoing: [PullRequest] = []
    var pendingOutgoing: [PullRequest] = []
    var pendingIDs: Set<String> = []
    var starredIDs: Set<String> = []

    init(snapshot: ReviewSnapshot? = nil, pendingIDsByAccount: [String: [String]] = [:],
         starredIDsByAccount: [String: [String]] = [:]) {
        guard let snapshot else { return }
        pendingIDs = Set(pendingIDsByAccount[snapshot.login.lowercased()] ?? [])
        starredIDs = Set(starredIDsByAccount[snapshot.login.lowercased()] ?? [])
        for pr in snapshot.pullRequests {
            if pr.isAuthored {
                outgoing.append(pr)
                if pendingIDs.contains(pr.id) { pendingOutgoing.append(pr) }
                else { activeOutgoing.append(pr) }
            } else if pr.incomingStatus != nil {
                incoming.append(pr)
                if pendingIDs.contains(pr.id) { pendingIncoming.append(pr) }
                else { activeIncoming.append(pr) }
            }
        }
    }
}
