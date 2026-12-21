import Combine
import Foundation

nonisolated extension DynamicFollowingEntry {
    var owner: VideoOwner {
        VideoOwner(mid: mid, name: name, face: face)
    }
}

nonisolated extension DynamicPortalUpItem {
    var followingRawItem: DynamicFollowingRawItem {
        DynamicFollowingRawItem(mid: mid, name: uname, face: face)
    }

    var portalUnreadItem: DynamicFollowingPortalUnreadItem {
        DynamicFollowingPortalUnreadItem(mid: mid, hasUpdate: hasUpdate)
    }
}

nonisolated extension DynamicPortalData {
    var portalUnreadItems: [DynamicFollowingPortalUnreadItem] {
        (upList?.items ?? []).map(\.portalUnreadItem)
    }
}

@MainActor final class DynamicFollowingListStore: ObservableObject {
    @Published private(set) var entries: [DynamicFollowingEntry] = [] {
        didSet { listRevision &+= 1 }
    }
    @Published private(set) var isLoadingInitial = false
    @Published private(set) var isLoadingMore = false
    @Published private(set) var isRefreshing = false
    @Published private(set) var hasMore = false
    @Published private(set) var hasLoadedInitialPage = false
    @Published private(set) var isIncompleteTermination = false
    @Published private(set) var totalCount = 0
    @Published private(set) var initialErrorMessage: String?
    @Published private(set) var loadMoreErrorMessage: String?
    @Published private(set) var listRevision = 0

    private var api: BiliAPIClient
    private var libraryStore: LibraryStore
    private var sessionStore: SessionStore
    private var engine: DynamicFollowingPaginationEngine
    private var activePageTask: Task<Void, Never>?
    private var activePortalTask: Task<Void, Never>?
    private var activePullRefreshTokens = Set<UUID>()

    var isPullRefreshInFlight: Bool { !activePullRefreshTokens.isEmpty }

    var lastStopReason: DynamicFollowingPaginationStopReason? { engine.lastStopReason }
    var currentGeneration: UInt64 { engine.generation }
    var nextPageToLoad: Int { engine.nextPage }

    var isDynamicAccountLoggedIn: Bool {
        sessionStore.credentialSnapshot(
            for: .dynamicFeed, multiAccountEnabled: libraryStore.multiAccountEnabled
        ).isLoggedIn
    }

    var currentAccountIdentityKey: String {
        sessionStore.accountCacheIdentityKey(
            for: .dynamicFeed, multiAccountEnabled: libraryStore.multiAccountEnabled)
    }

    init(api: BiliAPIClient, libraryStore: LibraryStore, sessionStore: SessionStore) {
        self.api = api
        self.libraryStore = libraryStore
        self.sessionStore = sessionStore
        let identityKey = sessionStore.accountCacheIdentityKey(
            for: .dynamicFeed, multiAccountEnabled: libraryStore.multiAccountEnabled)
        let loggedIn = sessionStore.credentialSnapshot(
            for: .dynamicFeed, multiAccountEnabled: libraryStore.multiAccountEnabled
        ).isLoggedIn
        self.engine = DynamicFollowingPaginationEngine(
            accountIdentityKey: identityKey, isLoggedIn: loggedIn)
        self.hasMore = false
        self.hasLoadedInitialPage = false
        self.isIncompleteTermination = false
    }

    deinit {
        activePageTask?.cancel()
        activePortalTask?.cancel()
    }

    func reconfigure(api: BiliAPIClient, libraryStore: LibraryStore, sessionStore: SessionStore) {
        activePageTask?.cancel()
        activePageTask = nil
        activePortalTask?.cancel()
        activePortalTask = nil
        self.api = api
        self.libraryStore = libraryStore
        self.sessionStore = sessionStore
        engine.resetForAccount(
            accountIdentityKey: currentAccountIdentityKey,
            isLoggedIn: isDynamicAccountLoggedIn)
        syncPublishedStateFromEngine()
        isLoadingInitial = false
        isLoadingMore = false
        isRefreshing = false
        initialErrorMessage = nil
        loadMoreErrorMessage = nil
    }

    func invalidateAccount() {
        activePageTask?.cancel()
        activePageTask = nil
        activePortalTask?.cancel()
        activePortalTask = nil
        engine.resetForAccount(accountIdentityKey: "", isLoggedIn: false)
        syncPublishedStateFromEngine()
        isLoadingInitial = false
        isLoadingMore = false
        isRefreshing = false
        initialErrorMessage = nil
        loadMoreErrorMessage = nil
    }

    func markUploaderReadOnTap(mid: Int) {
        syncAccountDriftIfNeeded()
        guard isDynamicAccountLoggedIn else {
            clearForLoggedOut()
            return
        }
        guard engine.acknowledgeUnreadOnTap(mid: mid) else { return }
        syncPublishedStateFromEngine()
    }

    func observeDynamicItems(
        _ items: [DynamicFeedItem],
        forHostMID hostMID: Int? = nil,
        reordersIfUnreadChanged: Bool = false,
        isExplicitRefresh: Bool = false
    ) {
        if !isExplicitRefresh, isPullRefreshInFlight {
            return
        }
        syncAccountDriftIfNeeded()
        guard isDynamicAccountLoggedIn else {
            clearForLoggedOut()
            return
        }
        let rawMarkers: [(authorMID: Int, dynamicID: String, pubTS: Int?)] = items.compactMap { item in
            let authorMID = item.author?.mid ?? hostMID ?? 0
            guard authorMID > 0 else { return nil }
            return (authorMID: authorMID, dynamicID: item.idStr, pubTS: item.author?.pubTS)
        }
        let latestByAuthor = DynamicFollowingUnreadEventMarker.latestByAuthor(from: rawMarkers)
        guard engine.observeEventMarkers(
            latestByAuthor,
            currentlyViewingMID: hostMID,
            reordersIfUnreadChanged: reordersIfUnreadChanged,
            isExplicitRefresh: isExplicitRefresh)
        else {
            return
        }
        syncPublishedStateFromEngine()
    }

    func performCoordinatedPullRefresh(
        feedRefresh: () async -> Void,
        readItems: () -> [DynamicFeedItem],
        hostMID: Int?
    ) async {
        let token = UUID()
        activePullRefreshTokens.insert(token)
        defer { activePullRefreshTokens.remove(token) }
        async let feedTask: Void = feedRefresh()
        async let followingTask: Void = refresh()
        _ = await (feedTask, followingTask)
        observeDynamicItems(
            readItems(),
            forHostMID: hostMID,
            reordersIfUnreadChanged: true,
            isExplicitRefresh: true)
    }

    func triggerLoadInitialIfNeeded() {
        Task { await loadInitialIfNeeded() }
    }

    func triggerRefresh() {
        Task { await refresh() }
    }

    func triggerLoadMore() {
        Task { await loadMore() }
    }

    func triggerRetryInitial() {
        Task { await loadInitialOrRefresh(isRefresh: false, bypassCache: true) }
    }

    func triggerRetryLoadMore() {
        loadMoreErrorMessage = nil
        Task { await loadMore(bypassCache: true) }
    }

    func loadMoreIfNeeded(currentMID: Int) {
        guard isDynamicAccountLoggedIn,
            engine.hasLoadedInitialPage,
            hasMore,
            !isLoadingInitial,
            !isLoadingMore,
            !isRefreshing,
            loadMoreErrorMessage == nil,
            activePageTask == nil
        else { return }
        guard let index = entries.lastIndex(where: { $0.mid == currentMID }) else { return }
        let threshold = DynamicFollowingRailLayoutPolicy.paginationPrefetchThreshold
        guard index >= max(0, entries.count - threshold) else { return }
        triggerLoadMore()
    }

    func loadInitialIfNeeded() async {
        syncAccountDriftIfNeeded()
        guard isDynamicAccountLoggedIn else {
            clearForLoggedOut()
            return
        }
        guard !engine.hasLoadedInitialPage, !isLoadingInitial, !isRefreshing, activePageTask == nil else {
            return
        }
        await loadInitialOrRefresh(isRefresh: false, bypassCache: false)
    }

    func refresh() async {
        syncAccountDriftIfNeeded()
        guard isDynamicAccountLoggedIn else {
            clearForLoggedOut()
            return
        }
        await loadInitialOrRefresh(isRefresh: true, bypassCache: true)
    }

    func loadMore(bypassCache: Bool = false) async {
        syncAccountDriftIfNeeded()
        guard isDynamicAccountLoggedIn else {
            clearForLoggedOut()
            return
        }
        guard engine.hasLoadedInitialPage, !isLoadingInitial, !isLoadingMore, !isRefreshing, activePageTask == nil,
            hasMore
        else {
            return
        }
        guard let token = engine.makeNextPageToken() else {
            hasMore = engine.hasMore
            return
        }

        isLoadingMore = true
        loadMoreErrorMessage = nil
        let apiClient = api
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let page = try await apiClient.fetchDynamicFollowings(page: token.page, bypassCache: bypassCache)
                try Task.checkCancellation()
                self.finishPageFetch(token: token, page: page)
            } catch is CancellationError {
                if self.engine.generation == token.generation {
                    self.isLoadingMore = false
                    self.activePageTask = nil
                }
            } catch {
                if self.engine.generation == token.generation,
                    self.currentAccountIdentityKey == token.accountIdentityKey
                {
                    self.loadMoreErrorMessage = error.localizedDescription
                    self.isLoadingMore = false
                    self.activePageTask = nil
                }
            }
        }
        activePageTask = task
        await task.value
    }

    func waitForPendingTasks() async {
        let pageTask = activePageTask
        let portalTask = activePortalTask
        await pageTask?.value
        await portalTask?.value
    }

    private func loadInitialOrRefresh(isRefresh: Bool, bypassCache: Bool) async {
        activePageTask?.cancel()
        activePageTask = nil
        activePortalTask?.cancel()
        activePortalTask = nil

        guard let tokens = engine.beginRefresh() else {
            clearForLoggedOut()
            return
        }

        if isRefresh && !entries.isEmpty {
            isRefreshing = true
            isLoadingInitial = false
        } else {
            isLoadingInitial = true
            isRefreshing = false
        }
        isLoadingMore = false
        initialErrorMessage = nil
        loadMoreErrorMessage = nil

        let apiClient = api
        let portalToken = tokens.portalToken
        let portalTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let portal = try await apiClient.fetchDynamicPortal(bypassCache: bypassCache)
                try Task.checkCancellation()
                self.finishPortalFetch(token: portalToken, portal: portal)
            } catch {
                if self.engine.generation == portalToken.generation {
                    self.activePortalTask = nil
                }
            }
        }
        activePortalTask = portalTask

        let pageToken = tokens.pageToken
        let pageTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let page = try await apiClient.fetchDynamicFollowings(page: pageToken.page, bypassCache: bypassCache)
                try Task.checkCancellation()
                self.finishPageFetch(token: pageToken, page: page)
            } catch is CancellationError {
                if self.engine.generation == pageToken.generation {
                    self.isLoadingInitial = false
                    self.isRefreshing = false
                    self.activePageTask = nil
                }
            } catch {
                if self.engine.generation == pageToken.generation,
                    self.currentAccountIdentityKey == pageToken.accountIdentityKey
                {
                    if self.entries.isEmpty {
                        self.initialErrorMessage = error.localizedDescription
                    }
                    self.isLoadingInitial = false
                    self.isRefreshing = false
                    self.activePageTask = nil
                }
            }
        }
        activePageTask = pageTask
        await pageTask.value
        if isRefresh {
            await portalTask.value
        }
    }

    private func finishPageFetch(token: DynamicFollowingRequestToken, page: DynamicFollowingPage) {
        guard isDynamicAccountLoggedIn else {
            clearForLoggedOut()
            return
        }
        let liveKey = currentAccountIdentityKey
        let outcome = engine.applyPage(
            token: token,
            rawItems: page.list.map(\.followingRawItem),
            total: page.total,
            currentAccountIdentityKey: liveKey)
        guard case .applied = outcome else {
            if token.generation == engine.generation {
                isLoadingInitial = false
                isLoadingMore = false
                isRefreshing = false
                activePageTask = nil
            }
            return
        }
        syncPublishedStateFromEngine()
        isLoadingInitial = false
        isLoadingMore = false
        isRefreshing = false
        initialErrorMessage = nil
        loadMoreErrorMessage = nil
        activePageTask = nil
    }

    private func finishPortalFetch(token: DynamicFollowingPortalToken, portal: DynamicPortalData?) {
        defer {
            if engine.generation == token.generation {
                activePortalTask = nil
            }
        }
        guard isDynamicAccountLoggedIn else {
            clearForLoggedOut()
            return
        }
        guard let portal else { return }
        let liveKey = currentAccountIdentityKey
        guard engine.applyPortal(
            token: token,
            portalItems: portal.portalUnreadItems,
            currentAccountIdentityKey: liveKey)
        else { return }
        syncPublishedStateFromEngine()
    }

    private func syncAccountDriftIfNeeded() {
        let liveKey = currentAccountIdentityKey
        let liveLoggedIn = isDynamicAccountLoggedIn
        guard liveKey != engine.accountIdentityKey || liveLoggedIn != engine.isLoggedIn else { return }
        activePageTask?.cancel()
        activePageTask = nil
        activePortalTask?.cancel()
        activePortalTask = nil
        engine.resetForAccount(accountIdentityKey: liveKey, isLoggedIn: liveLoggedIn)
        syncPublishedStateFromEngine()
        isLoadingInitial = false
        isLoadingMore = false
        isRefreshing = false
        initialErrorMessage = nil
        loadMoreErrorMessage = nil
    }

    private func clearForLoggedOut() {
        activePageTask?.cancel()
        activePageTask = nil
        activePortalTask?.cancel()
        activePortalTask = nil
        engine.resetForAccount(accountIdentityKey: currentAccountIdentityKey, isLoggedIn: false)
        syncPublishedStateFromEngine()
        isLoadingInitial = false
        isLoadingMore = false
        isRefreshing = false
        initialErrorMessage = nil
        loadMoreErrorMessage = nil
    }

    private func syncPublishedStateFromEngine() {
        if entries != engine.entries {
            entries = engine.entries
        }
        if hasMore != engine.hasMore {
            hasMore = engine.hasMore
        }
        if hasLoadedInitialPage != engine.hasLoadedInitialPage {
            hasLoadedInitialPage = engine.hasLoadedInitialPage
        }
        if isIncompleteTermination != engine.isIncompleteTermination {
            isIncompleteTermination = engine.isIncompleteTermination
        }
        if totalCount != engine.totalReported {
            totalCount = engine.totalReported
        }
    }
}
