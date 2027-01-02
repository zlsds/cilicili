import Combine
import Foundation
import SwiftUI
import UIKit

private enum RecommendationUndoRecord {
    case feedback(
        video: VideoItem, metadata: HomeRecommendationFeedbackMetadata, kind: RecommendationFeedbackKind,
        reason: RecommendationFeedbackReason, feedIndex: Int?, retainedIndex: Int?, markerBeforeFeedRemoval: Int?,
        markerBeforeRetainedRemoval: Int?, accountIdentity: String)
    case blockUP(
        owner: VideoOwner, synchronizedRemoteBlock: Bool, expectedAccountMID: Int?,
        removedFeedEntries: [(index: Int, video: VideoItem)], removedRetainedEntries: [(index: Int, video: VideoItem)],
        markerBeforeFeedRemoval: Int?, markerBeforeRetainedRemoval: Int?)
}

@MainActor final class HomeViewModel: ObservableObject {
    @Published private(set) var videos: [VideoItem] = []
    private(set) var videoCells: [HomeVideoCellModel] = []
    @Published private(set) var lastSeenMarkerIndex: Int?
    @Published var state: LoadingState = .loading
    @Published var mode: HomeFeedMode = .recommend
    @Published var isRefreshing = false
    @Published var isUserRefreshing = false
    @Published private(set) var isBackgroundColdStartRefreshing = false
    @Published private(set) var pendingColdStartFreshVideos: [VideoItem] = []
    @Published var recommendationFeedbackNotice: HomeRecommendationFeedbackNotice?
    @Published private(set) var loadMoreErrorMessage: String?
    @Published private(set) var canUndoRecommendationFeedback = false
    @Published private(set) var isSubmittingRecommendationFeedback = false
    static let userRefreshRecommendationCount = 20
    static let userRefreshMinimumFreshCount = 8
    private static let paginationPrefetchWindow = 6
    private static let metadataHydrationLookaheadBehind = 2
    private static let metadataHydrationLookaheadAhead = 12
    private static let maxMetadataHydrationAttemptsPerVideo = 2
    var isDisplayingColdStartSnapshot = false
    var hasUserScrolledDuringColdStartRefresh = false
    var hiddenRecommendationIDs = Set<String>()
    let libraryStore: LibraryStore
    let sessionStore: SessionStore
    var requestRevision = 0 {
        didSet {
            if requestRevision != oldValue { cancelPagination() }
        }
    }
    private var paginationTask: Task<Void, Never>?
    private var paginationAdmission = HomeFeedTailAdmission()
    private var userRefreshRevision = 0
    var lastUserRefreshDate: Date?
    var modeSwitchRefreshPending = false
    var retainedRecommendVideos = [VideoItem]()
    var retainedRecommendLastSeenMarkerIndex: Int?
    let pageCoordinator: HomeFeedPageCoordinator
    let snapshotCoordinator: HomeFeedSnapshotCoordinator
    let mediaPreloadCoordinator: HomeFeedMediaPreloadCoordinator
    var cellStore = HomeFeedCellStore()
    var recommendMetadataHydrationTasks: [String: Task<Void, Never>] = [:]
    private(set) var recommendMetadataLookaheadTask: Task<Void, Never>?
    private var pendingMetadataCandidates = [VideoItem]()
    private var recommendMetadataHydrationAttemptCounts: [String: Int] = [:]
    private var recommendContextCancellable: AnyCancellable?
    private var recommendationFilterCancellable: AnyCancellable?
    private var activeRecommendationUndo: RecommendationUndoRecord?
    init(
        api: BiliAPIClient, libraryStore: LibraryStore, sessionStore: SessionStore,
        initialMode: HomeFeedMode = .recommend,
        snapshotStorage: any HomeFeedSnapshotStoring = HomeFeedSnapshotStorage.shared
    ) {
        self.libraryStore = libraryStore
        self.sessionStore = sessionStore
        pageCoordinator = HomeFeedPageCoordinator(api: api, libraryStore: libraryStore)
        snapshotCoordinator = HomeFeedSnapshotCoordinator(
            libraryStore: libraryStore, sessionStore: sessionStore, storage: snapshotStorage)
        mediaPreloadCoordinator = HomeFeedMediaPreloadCoordinator(api: api, libraryStore: libraryStore)
        mode = initialMode
        var previousContext = (
            libraryStore.guestModeEnabled, libraryStore.homeRecommendFeedSourcePreference, sessionStore.sessdata,
            sessionStore.accessKey
        )
        recommendContextCancellable = Publishers.CombineLatest4(
            libraryStore.$guestModeEnabled, libraryStore.$homeRecommendFeedSourcePreference, sessionStore.$sessdata,
            sessionStore.$accessKey
        ).removeDuplicates { $0.0 == $1.0 && $0.1 == $1.1 && $0.2 == $1.2 && $0.3 == $1.3 }.dropFirst().sink {
            [weak self] next in
            let accountOrGuestChanged = previousContext.0 != next.0 || previousContext.2 != next.2 || previousContext.3 != next.3
            previousContext = next
            guard let self else { return }
            guard self.mode == .recommend || accountOrGuestChanged else {
                self.retainedRecommendVideos.removeAll()
                self.retainedRecommendLastSeenMarkerIndex = nil
                return
            }
            Task { await self.reloadForRecommendContextChange() }
        }
        recommendationFilterCancellable = libraryStore.$blockedHomeRecommendationUPMIDs.dropFirst().sink {
            [weak self] blocked in
            guard let self else { return }
            self.retainedRecommendLastSeenMarkerIndex = self.retainedRecommendLastSeenMarkerIndex.map { index in
                HomeRecommendationFeedbackPolicy.filtered(
                    Array(self.retainedRecommendVideos.prefix(index)), blockedMIDs: blocked
                ).count
            }
            self.retainedRecommendVideos = HomeRecommendationFeedbackPolicy.filtered(
                self.retainedRecommendVideos, blockedMIDs: blocked)
            if !self.pendingColdStartFreshVideos.isEmpty {
                self.pendingColdStartFreshVideos = HomeRecommendationFeedbackPolicy.filtered(
                    self.pendingColdStartFreshVideos, blockedMIDs: blocked)
                if self.mode == .recommend {
                    if self.pendingColdStartFreshVideos.isEmpty {
                        self.snapshotCoordinator.clearNextLaunchStandby(mode: .recommend)
                    } else {
                        self.snapshotCoordinator.saveNextLaunchStandby(
                            videos: self.pendingColdStartFreshVideos, mode: .recommend)
                    }
                }
            }
            if self.mode == .recommend {
                self.pruneRecommendationFeed {
                    HomeRecommendationFeedbackPolicy.filtered([$0], blockedMIDs: blocked).isEmpty
                }
            }
        }
    }
    deinit {
        paginationTask?.cancel()
        recommendMetadataLookaheadTask?.cancel()
        recommendMetadataHydrationTasks.values.forEach { $0.cancel() }
    }
    var canSubmitRecommendationFeedback: Bool {
        !libraryStore.guestModeEnabled && sessionStore.accessKey?.isEmpty == false
    }
    var canSynchronizeRecommendationBlock: Bool {
        let account = sessionStore.credentialSnapshot(for: .main, multiAccountEnabled: libraryStore.multiAccountEnabled)
        return (account.isLoggedIn && account.csrfToken?.isEmpty == false) || account.accessKey?.isEmpty == false
    }
    var pendingColdStartFreshCount: Int { pendingColdStartFreshVideos.count }
    func updateFeed(_ incomingVideos: [VideoItem]) {
        let newVideos = filteredIncomingVideos(incomingVideos, for: mode)
        videoCells = cellStore.update(with: newVideos)
        videos = newVideos
        if !newVideos.isEmpty { StageOneBaselineMetricsStore.shared.markHomeFirstData() }
    }
    func filteredIncomingVideos(_ incomingVideos: [VideoItem], for targetMode: HomeFeedMode) -> [VideoItem] {
        guard targetMode == .recommend else { return incomingVideos }
        return pageCoordinator.filterFeedRecommendations(incomingVideos)
            .filter { !hiddenRecommendationIDs.contains($0.id) }
    }
    private func filteredSnapshot(_ snapshot:HomeFeedSnapshotRestore,for mode:HomeFeedMode)->HomeFeedSnapshotRestore{
        let videos=filteredIncomingVideos(snapshot.videos,for:mode)
        let marker=snapshot.lastSeenMarkerIndex.map{
            filteredIncomingVideos(Array(snapshot.videos.prefix(max(0,$0))),for:mode).count
        }
        return .init(videos:videos,lastSeenMarkerIndex:marker)
    }
    func updateLastSeenMarkerIndex(_ index: Int?) {
        let resolved = (index != nil && index! > 0 && index! < videos.count) ? index : nil
        if lastSeenMarkerIndex != resolved { lastSeenMarkerIndex = resolved }
    }
    private func recordGuestExposureIfNeeded(_ items: [VideoItem]) {
        if pageCoordinator.usesGuestRecommendDiversity(for: mode) {
            HomeGuestRecommendState.recordExposure(Array(items.prefix(80)))
        }
    }
    private func requestOwnership(mode requestedMode: HomeFeedMode, revision: Int,
        scope: HomeFeedSnapshotContext, credential: Int) -> @MainActor @Sendable () -> Bool {
        { [weak self] in
            guard let self else { return false }
            return !Task.isCancelled && revision == self.requestRevision && self.mode == requestedMode
                && credential == self.sessionStore.playbackCredentialVersion
                && scope == self.snapshotCoordinator.context(mode: requestedMode)
        }
    }
    func loadInitial() async {
        guard videos.isEmpty else { return }
        let requestedMode = mode
        let scope = self.snapshotCoordinator.context(mode: requestedMode)
        let credential = sessionStore.playbackCredentialVersion
        requestRevision += 1
        let revision = requestRevision
        let current = requestOwnership(mode: requestedMode, revision: revision, scope: scope, credential: credential)
        cancelRecommendMetadataHydrationTasks()
        clearColdStartPendingState()
        loadMoreErrorMessage = nil
        updateLastSeenMarkerIndex(nil)
        updateFeed([])
        pageCoordinator.resetCursor(for: requestedMode)
        setBackgroundColdStartRefreshing(true)
        isRefreshing = true
        state = .loading
        defer {
            if revision == requestRevision {
                setBackgroundColdStartRefreshing(false)
                isRefreshing = false
            }
        }
        Task { await ResourceLoadingForegroundPriorityGate.shared.beginFirstScreenPriorityWindow(for: .home) }
        guard !Task.isCancelled else { return }
        let snapshotCoordinator = self.snapshotCoordinator
        let snapshotTask = Task(priority: .userInitiated) { @MainActor [weak self] () -> Bool in
            guard let self else { return false }
            let coldStart = await snapshotCoordinator.loadForColdStart(mode: requestedMode)
            guard current(), self.videos.isEmpty
            else { return false }
            var resolvedRestore: HomeFeedSnapshotRestore?
            var consumedStandby = false
            if let coldStart {
                let filtered = self.filteredSnapshot(coldStart.restore,for:requestedMode)
                if !filtered.videos.isEmpty {
                    resolvedRestore = filtered
                    consumedStandby = coldStart.isFromNextLaunchStandby
                } else if coldStart.isFromNextLaunchStandby {
                    snapshotCoordinator.clearNextLaunchStandby(mode: requestedMode)
                    if let fallback = await snapshotCoordinator.load(mode: requestedMode),
                        current(), self.videos.isEmpty
                    {
                        let filteredFallback=self.filteredSnapshot(fallback,for:requestedMode)
                        if !filteredFallback.videos.isEmpty {
                            resolvedRestore=filteredFallback
                        }
                    }
                }
            }
            guard let resolvedRestore, !resolvedRestore.videos.isEmpty else { return false }
            self.updateFeed(resolvedRestore.videos)
            self.updateLastSeenMarkerIndex(resolvedRestore.lastSeenMarkerIndex)
            self.isDisplayingColdStartSnapshot = true
            self.state = .loaded
            if consumedStandby {
                snapshotCoordinator.clearNextLaunchStandby(mode: requestedMode)
                snapshotCoordinator.save(
                    videos: self.videos, mode: requestedMode, lastSeenMarkerIndex: self.lastSeenMarkerIndex)
            }
            self.scheduleRecommendMetadataHydration(for: self.videos, revision: revision, reason: "coldStart")
            self.mediaPreloadCoordinator.scheduleImagePrefetch(for: self.videos)
            return true
        }
        do {
            let refreshed = try await pageCoordinator.fetchFreshPage(
                for: requestedMode, replacing: [], minimumFreshCount: nil, maximumFreshCount: nil, isCurrent: current)
            snapshotTask.cancel()
            guard current() else { return }
            let filteredFresh = HomeFeedMergePolicy.enriched(filteredIncomingVideos(refreshed, for: requestedMode), with: videos)
            guard !filteredFresh.isEmpty else {
                isDisplayingColdStartSnapshot = false
                state = videos.isEmpty ? .failed("暂无内容") : .loaded
                return
            }
            if isDisplayingColdStartSnapshot, !videos.isEmpty {
                let richer = HomeFeedMergePolicy.enriched(videos, with: filteredFresh)
                if richer != videos {
                    updateFeed(richer)
                    snapshotCoordinator.save(videos: videos, mode: requestedMode, lastSeenMarkerIndex: lastSeenMarkerIndex)
                }
                let currentIDs = Set(videos.map(\.id))
                let hasNovelFreshContent = filteredFresh.contains { !currentIDs.contains($0.id) }
                if hasNovelFreshContent {
                    stagePendingColdStartFreshVideos(filteredFresh)
                    snapshotCoordinator.saveNextLaunchStandby(videos: filteredFresh, mode: requestedMode)
                    mediaPreloadCoordinator.scheduleImagePrefetch(for: Array(filteredFresh.prefix(8)))
                } else {
                    isDisplayingColdStartSnapshot = false
                    snapshotCoordinator.clearNextLaunchStandby(mode: requestedMode)
                }
                state = .loaded
                return
            }
            clearColdStartPendingState()
            snapshotCoordinator.clearNextLaunchStandby(mode: requestedMode)
            replaceVideos(filteredFresh, previousVideos: [], preservingExistingRecommendations: false)
            snapshotCoordinator.save(videos: videos, mode: requestedMode, lastSeenMarkerIndex: lastSeenMarkerIndex)
            state = .loaded
        } catch {
            _ = await snapshotTask.value
            guard current() else { return }
            isDisplayingColdStartSnapshot = false
            state = videos.isEmpty ? .failed(error.localizedDescription) : .loaded
        }
    }
    func refresh(
        resetCursor shouldResetCursor: Bool = false,
        preservingExistingRecommendations shouldPreserveExistingRecommendations: Bool = false
    ) async {
        let requestedMode = mode
        let scope = self.snapshotCoordinator.context(mode: requestedMode)
        let credential = sessionStore.playbackCredentialVersion
        let preservesExisting = shouldPreserveExistingRecommendations && requestedMode == .recommend
        let previousVideos = videos
        let previousMarker = lastSeenMarkerIndex
        let previousIDs = previousVideos.map(\.id)
        requestRevision += 1
        cancelRecommendMetadataHydrationTasks()
        clearColdStartPendingState()
        if loadMoreErrorMessage != nil { loadMoreErrorMessage = nil }
        let revision = requestRevision
        let current = requestOwnership(mode: requestedMode, revision: revision, scope: scope, credential: credential)
        isRefreshing = true
        if videos.isEmpty { state = .loading }
        defer { if revision == requestRevision { isRefreshing = false } }
        if shouldResetCursor {
            pageCoordinator.resetCursor(for: requestedMode)
        } else {
            pageCoordinator.advanceRefreshCursor(for: requestedMode)
        }
        do {
            let minimumFreshCount = preservesExisting ? Self.userRefreshMinimumFreshCount : nil
            let maximumFreshCount = preservesExisting ? Self.userRefreshRecommendationCount : nil
            let refreshed = try await pageCoordinator.fetchFreshPage(
                for: requestedMode, replacing: previousIDs, minimumFreshCount: minimumFreshCount,
                maximumFreshCount: maximumFreshCount, isCurrent: current)
            guard current() else { return }
            guard !refreshed.isEmpty else {
                if previousVideos.isEmpty { await restoreCachedVideosIfAvailable() }
                guard current() else { return }
                let nextState: LoadingState = videos.isEmpty ? .failed("暂无内容") : .loaded
                if state != nextState { state = nextState }
                return
            }
            replaceVideos(
                refreshed, previousVideos: videos, preservingExistingRecommendations: preservesExisting)
            snapshotCoordinator.clearNextLaunchStandby(mode: requestedMode)
            snapshotCoordinator.save(videos: videos, mode: requestedMode, lastSeenMarkerIndex: lastSeenMarkerIndex)
            if state != .loaded { state = .loaded }
        } catch {
            guard current() else { return }
            if preservesExisting, !previousVideos.isEmpty {
                updateFeed(previousVideos)
                updateLastSeenMarkerIndex(previousMarker)
                if state != .loaded { state = .loaded }
                return
            }
            if videos.isEmpty { await restoreCachedVideosIfAvailable() }
            guard current() else { return }
            let nextState: LoadingState = videos.isEmpty ? .failed(error.localizedDescription) : .loaded
            if state != nextState { state = nextState }
        }
    }
    func refreshFromUserPull() async {
        let isModeSwitch = modeSwitchRefreshPending
        modeSwitchRefreshPending = false
        guard isModeSwitch || !isRefreshing else { return }
        if !isModeSwitch {
            let now = Date()
            if let lastUserRefreshDate, now.timeIntervalSince(lastUserRefreshDate) < 0.35 { return }
            lastUserRefreshDate = now
        }
        userRefreshRevision &+= 1
        let pullRevision = userRefreshRevision
        isUserRefreshing = true
        defer { if pullRevision == userRefreshRevision { isUserRefreshing = false } }
        if isModeSwitch {
            await refresh(resetCursor: true)
        } else {
            await refresh(preservingExistingRecommendations: true)
        }
    }
    func switchMode(_ newMode: HomeFeedMode, using nativeRefreshAction: RefreshAction? = nil) async {
        guard mode != newMode else { return }
        requestRevision += 1
        let revision = requestRevision
        cancelRecommendMetadataHydrationTasks()
        clearColdStartPendingState()
        loadMoreErrorMessage = nil
        let previousMode = mode
        if previousMode == .recommend, !videos.isEmpty {
            retainedRecommendVideos = videos
            retainedRecommendLastSeenMarkerIndex = lastSeenMarkerIndex
        }
        mode = newMode
        updateLastSeenMarkerIndex(nil)
        updateFeed([])
        if newMode == .recommend, !retainedRecommendVideos.isEmpty {
            updateFeed(retainedRecommendVideos)
            updateLastSeenMarkerIndex(retainedRecommendLastSeenMarkerIndex)
            state = .loaded
        } else {
            state = .loading
            await restoreCachedVideosIfAvailable()
        }
        guard revision == requestRevision, mode == newMode, !Task.isCancelled else { return }
        guard newMode.requiresRefreshAfterSwitch(from: previousMode, restoredContent: !videos.isEmpty) else {
            modeSwitchRefreshPending = false
            isRefreshing = false
            isUserRefreshing = false
            return
        }
        guard !Task.isCancelled else { return }
        if let nativeRefreshAction {
            modeSwitchRefreshPending = true
            defer { modeSwitchRefreshPending = false }
            await nativeRefreshAction()
            return
        }
        await refresh(resetCursor: true)
    }
    func reloadForRecommendContextChange() async {
        hiddenRecommendationIDs.removeAll()
        retainedRecommendVideos.removeAll()
        retainedRecommendLastSeenMarkerIndex = nil
        let hadContentOrRefresh = !videos.isEmpty || isRefreshing
        updateLastSeenMarkerIndex(nil)
        updateFeed([])
        requestRevision += 1
        let revision = requestRevision
        cancelRecommendMetadataHydrationTasks()
        clearColdStartPendingState()
        loadMoreErrorMessage = nil
        guard mode == .recommend || hadContentOrRefresh else { return }
        state = .loading
        guard revision == requestRevision, !Task.isCancelled else { return }
        await refresh(resetCursor: true)
    }
    func loadMoreIfNeeded(current video: VideoItem?, prefetchWindow _: Int = HomeViewModel.paginationPrefetchWindow) async {
        await triggerLoadMore(current: video)?.value
    }
    @discardableResult func triggerLoadMore(current video: VideoItem?) -> Task<Void, Never>? {
        guard let video, video.id == videos.last?.id, loadMoreErrorMessage == nil else { return nil }
        return startPagination(explicitRetry: false)
    }
    func retryLoadMore() async {
        await startPagination(explicitRetry: true)?.value
    }
    func cancelPagination() {
        let hadPagination = paginationTask != nil
        paginationTask?.cancel()
        paginationTask = nil
        paginationAdmission.reset()
        if hadPagination, state.isLoading, !videos.isEmpty { state = .loaded }
    }
    private func startPagination(explicitRetry: Bool) -> Task<Void, Never>? {
        guard !state.isLoading, !isRefreshing, !isUserRefreshing, let tail = videos.last?.id,
            let id = paginationAdmission.begin(tail: tail, explicitRetry: explicitRetry)
        else { return nil }
        let revision = requestRevision
        let requestedMode = mode
        let scope = snapshotCoordinator.context(mode: requestedMode)
        let credentialVersion = sessionStore.playbackCredentialVersion
        loadMoreErrorMessage = nil
        state = .loading
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let current = {
                !Task.isCancelled && self.paginationAdmission.isCurrent(id)
                    && revision == self.requestRevision && self.mode == requestedMode
                    && self.sessionStore.playbackCredentialVersion == credentialVersion
                    && self.snapshotCoordinator.context(mode: requestedMode) == scope
            }
            defer {
                if self.paginationAdmission.isCurrent(id) {
                    self.paginationAdmission.finish(id, consumeTail: current())
                    self.paginationTask = nil
                    if self.state.isLoading { self.state = .loaded }
                }
            }
            guard current() else { return }
            do {
                let page = try await self.pageCoordinator.fetchNextHomePage(for: requestedMode,
                    existingIDs: Set(self.videos.map(\.id)), isCurrent: current)
                guard current() else { return }
                self.pageCoordinator.commitNextHomePage(page)
                let added = self.appendUnique(page.videos)
                if added == 0 {
                    self.loadMoreErrorMessage = "暂无更多新内容，点击重试"
                }
                self.state = .loaded
            } catch {
                guard current() else { return }
                self.loadMoreErrorMessage = error.localizedDescription
                self.state = .loaded
            }
        }
        paginationTask = task
        return task
    }
    func replaceVideos(
        _ newVideos: [VideoItem], previousVideos: [VideoItem],
        preservingExistingRecommendations shouldPreserveExistingRecommendations: Bool = false
    ) {
        let mergedFeed = HomeFeedMergePolicy.refreshedFeed(
            fresh: newVideos, previousVideos: previousVideos, mode: mode,
            preservesExistingRecommendations: shouldPreserveExistingRecommendations,
            usesNativeReplacement: pageCoordinator.usesNativeAppRecommendSource(for: mode))
        updateFeed(mergedFeed.videos)
        updateLastSeenMarkerIndex(mergedFeed.lastSeenMarkerIndex)
        recordGuestExposureIfNeeded(mergedFeed.videos)
        Task { await ResourceLoadingForegroundPriorityGate.shared.beginFirstScreenPriorityWindow(for: .home) }
        mediaPreloadCoordinator.scheduleImagePrefetch(for: mergedFeed.videos)
        mediaPreloadCoordinator.schedulePlaybackPreload(for: newVideos, initialDelay: 0.75)
        scheduleRecommendMetadataHydration(for: mergedFeed.videos, revision: requestRevision, reason: "refresh")
    }
    @discardableResult func appendUnique(_ more: [VideoItem]) -> Int {
        let incoming = filteredIncomingVideos(more, for: mode)
        let unique = HomeFeedMergePolicy.uniqueAppendVideos(incoming, to: videos)
        let enriched = HomeFeedMergePolicy.enriched(videos, with: incoming)
        guard !unique.isEmpty || enriched != videos else { return 0 }
        updateFeed(enriched + unique)
        recordGuestExposureIfNeeded(unique)
        updateLastSeenMarkerIndex(lastSeenMarkerIndex)
        snapshotCoordinator.save(videos: videos, mode: mode, lastSeenMarkerIndex: lastSeenMarkerIndex)
        mediaPreloadCoordinator.scheduleImagePrefetch(for: Array(unique.prefix(8)))
        mediaPreloadCoordinator.schedulePlaybackPreload(for: unique, initialDelay: 1.2)
        scheduleRecommendMetadataHydration(for: unique, revision: requestRevision, reason: "append")
        return unique.count
    }
    func restoreCachedVideosIfAvailable() async {
        guard videos.isEmpty else { return }
        let requestedMode = mode
        let revision = requestRevision
        guard let snapshot = await snapshotCoordinator.load(mode: requestedMode), !Task.isCancelled,
            revision == requestRevision, mode == requestedMode, videos.isEmpty, !snapshot.videos.isEmpty
        else { return }
        let filtered=filteredSnapshot(snapshot,for:requestedMode)
        guard !filtered.videos.isEmpty else{return}
        updateFeed(filtered.videos)
        updateLastSeenMarkerIndex(filtered.lastSeenMarkerIndex)
        state = .loaded
        Task { await ResourceLoadingForegroundPriorityGate.shared.beginFirstScreenPriorityWindow(for: .home) }
        mediaPreloadCoordinator.scheduleImagePrefetch(for: filtered.videos)
        scheduleRecommendMetadataHydration(for: filtered.videos, revision: revision, reason: "restore")
    }
    func performRecommendationFeedback(
        video: VideoItem, kind: RecommendationFeedbackKind, reason: RecommendationFeedbackReason
    ) async {
        guard mode == .recommend, !isSubmittingRecommendationFeedback, let metadata = video.recommendationFeedback
        else { return }
        clearRecommendationUndo()
        isSubmittingRecommendationFeedback = true
        defer { isSubmittingRecommendationFeedback = false }
        let accountIdentity = sessionStore.recommendCacheIdentityKey(guestModeEnabled: libraryStore.guestModeEnabled)
        let feedIndex = videos.firstIndex { $0.id == video.id }
        let retainedIndex = retainedRecommendVideos.firstIndex { $0.id == video.id }
        let markerBeforeFeed = lastSeenMarkerIndex
        let markerBeforeRetained = retainedRecommendLastSeenMarkerIndex
        do {
            try await pageCoordinator.api.submitRecommendationFeedback(metadata: metadata, kind: kind, reason: reason)
            guard
                accountIdentity
                    == sessionStore.recommendCacheIdentityKey(guestModeEnabled: libraryStore.guestModeEnabled)
            else { return }
            hiddenRecommendationIDs.insert(video.id)
            if !pendingColdStartFreshVideos.isEmpty {
                pendingColdStartFreshVideos.removeAll { $0.id == video.id }
                if mode == .recommend {
                    if pendingColdStartFreshVideos.isEmpty {
                        snapshotCoordinator.clearNextLaunchStandby(mode: .recommend)
                    } else {
                        snapshotCoordinator.saveNextLaunchStandby(
                            videos: pendingColdStartFreshVideos, mode: .recommend)
                    }
                }
            }
            retainedRecommendLastSeenMarkerIndex = retainedRecommendLastSeenMarkerIndex.map { index in
                retainedRecommendVideos.prefix(index).filter { $0.id != video.id }.count
            }
            retainedRecommendVideos.removeAll { $0.id == video.id }
            if mode == .recommend { pruneRecommendationFeed { $0.id == video.id } }
            activeRecommendationUndo = .feedback(
                video: video, metadata: metadata, kind: kind, reason: reason, feedIndex: feedIndex,
                retainedIndex: retainedIndex, markerBeforeFeedRemoval: markerBeforeFeed,
                markerBeforeRetainedRemoval: markerBeforeRetained, accountIdentity: accountIdentity)
            canUndoRecommendationFeedback = true
            recommendationFeedbackNotice = .success(reason.toast?.isEmpty == false ? reason.toast! : "已提交推荐反馈")
        } catch {
            clearRecommendationUndo()
            recommendationFeedbackNotice = .failure("推荐反馈失败：\(error.localizedDescription)")
        }
    }
    func blockRecommendationUP(_ owner: VideoOwner, synchronize: Bool) async {
        guard mode == .recommend, owner.mid > 0, !isSubmittingRecommendationFeedback else { return }
        clearRecommendationUndo()
        isSubmittingRecommendationFeedback = true
        defer { isSubmittingRecommendationFeedback = false }
        let removedFeed = videos.enumerated().compactMap {
            $0.element.owner?.mid == owner.mid ? ($0.offset, $0.element) : nil
        }
        let removedRetained = retainedRecommendVideos.enumerated().compactMap {
            $0.element.owner?.mid == owner.mid ? ($0.offset, $0.element) : nil
        }
        let markerBeforeFeed = lastSeenMarkerIndex
        let markerBeforeRetained = retainedRecommendLastSeenMarkerIndex
        let expectedMID =
            synchronize
            ? sessionStore.credentialSnapshot(for: .main, multiAccountEnabled: libraryStore.multiAccountEnabled)
                .accountMID : nil
        do {
            if synchronize { try await pageCoordinator.api.blockUploader(mid: owner.mid) }
            libraryStore.blockHomeRecommendationUP(mid: Int64(owner.mid), name: owner.name)
            if !synchronize || expectedMID != nil {
                activeRecommendationUndo = .blockUP(
                    owner: owner, synchronizedRemoteBlock: synchronize, expectedAccountMID: expectedMID,
                    removedFeedEntries: removedFeed, removedRetainedEntries: removedRetained,
                    markerBeforeFeedRemoval: markerBeforeFeed, markerBeforeRetainedRemoval: markerBeforeRetained)
                canUndoRecommendationFeedback = true
            }
            recommendationFeedbackNotice = .success(synchronize ? "已拉黑并屏蔽该 UP 的推荐" : "已在本机屏蔽该 UP 的推荐")
        } catch {
            clearRecommendationUndo()
            recommendationFeedbackNotice = .failure("拉黑失败：\(error.localizedDescription)")
        }
    }
    func undoLastRecommendationFeedback() async {
        guard !isSubmittingRecommendationFeedback, let undo = activeRecommendationUndo else { return }
        isSubmittingRecommendationFeedback = true
        defer { isSubmittingRecommendationFeedback = false }
        switch undo {
        case .feedback(
            let video, let metadata, let kind, let reason, let feedIndex, let retainedIndex, let markerBeforeFeed,
            let markerBeforeRetained, let accountIdentity):
            do {
                try await pageCoordinator.api.submitRecommendationFeedback(
                    metadata: metadata, kind: kind, reason: reason, cancel: true)
                guard
                    accountIdentity
                        == sessionStore.recommendCacheIdentityKey(guestModeEnabled: libraryStore.guestModeEnabled)
                else {
                    clearRecommendationFeedbackNotice()
                    return
                }
                hiddenRecommendationIDs.remove(video.id)
                restoreVideo(
                    video, at: retainedIndex,
                    shiftsMarker: retainedIndex.map { idx in markerBeforeRetained.map { idx < $0 } ?? false } ?? false,
                    in: &retainedRecommendVideos, markerIndex: &retainedRecommendLastSeenMarkerIndex)
                if mode == .recommend {
                    var restored = videos
                    var marker = lastSeenMarkerIndex
                    restoreVideo(
                        video, at: feedIndex,
                        shiftsMarker: feedIndex.map { idx in markerBeforeFeed.map { idx < $0 } ?? false } ?? false,
                        in: &restored, markerIndex: &marker)
                    updateFeed(restored)
                    updateLastSeenMarkerIndex(marker)
                }
                clearRecommendationFeedbackNotice()
            } catch {
                clearRecommendationUndo()
                recommendationFeedbackNotice = .failure("撤销失败：\(error.localizedDescription)")
            }
        case .blockUP(
            let owner, let synchronizedRemote, let expectedMID, let removedFeed, let removedRetained,
            let markerBeforeFeed, let markerBeforeRetained):
            do {
                if synchronizedRemote {
                    guard let expectedMID else { return }
                    try await pageCoordinator.api.unblockUploader(mid: owner.mid, expectedAccountMID: expectedMID)
                }
                libraryStore.unblockHomeRecommendationUP(mid: Int64(owner.mid))
                for entry in removedRetained.sorted(by: { $0.index < $1.index }) {
                    restoreVideo(
                        entry.video, at: entry.index,
                        shiftsMarker: markerBeforeRetained.map { entry.index < $0 } ?? false,
                        in: &retainedRecommendVideos, markerIndex: &retainedRecommendLastSeenMarkerIndex)
                }
                if mode == .recommend {
                    var restored = videos
                    var marker = lastSeenMarkerIndex
                    for entry in removedFeed.sorted(by: { $0.index < $1.index }) {
                        restoreVideo(
                            entry.video, at: entry.index,
                            shiftsMarker: markerBeforeFeed.map { entry.index < $0 } ?? false, in: &restored,
                            markerIndex: &marker)
                    }
                    updateFeed(restored)
                    updateLastSeenMarkerIndex(marker)
                }
                clearRecommendationFeedbackNotice()
            } catch {
                clearRecommendationUndo()
                recommendationFeedbackNotice = .failure("撤销失败：\(error.localizedDescription)")
            }
        }
    }
    func clearRecommendationFeedbackNotice() {
        recommendationFeedbackNotice = nil
        clearRecommendationUndo()
    }
    func presentTransientSuccessNotice(_ message: String) {
        clearRecommendationUndo()
        recommendationFeedbackNotice = .success(message)
    }
    func addVideoToWatchLater(_ video: VideoItem) async {
        guard let aid = video.aid, aid > 0 else {
            clearRecommendationUndo()
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            recommendationFeedbackNotice = .failure("当前视频暂不支持稍后再看")
            return
        }
        do {
            let context = try await pageCoordinator.api.libraryManagementContext(purpose: .historyRead)
            try await pageCoordinator.api.setWatchLater(aid: aid, added: true, context: context)
            clearRecommendationUndo()
            Haptics.success()
            recommendationFeedbackNotice = .success("已添加到稍后再看")
        } catch {
            clearRecommendationUndo()
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            recommendationFeedbackNotice = .failure("添加到稍后再看失败：\(error.localizedDescription)")
        }
    }
    private func clearRecommendationUndo() {
        activeRecommendationUndo = nil
        canUndoRecommendationFeedback = false
    }
    private func restoreVideo(
        _ video: VideoItem, at preferredIndex: Int?, shiftsMarker: Bool, in list: inout [VideoItem],
        markerIndex: inout Int?
    ) {
        guard !list.contains(where: { $0.id == video.id }) else { return }
        list.insert(video, at: min(max(preferredIndex ?? list.count, 0), list.count))
        if shiftsMarker, let marker = markerIndex { markerIndex = marker + 1 }
    }
    func pruneRecommendationFeed(where shouldRemove: (VideoItem) -> Bool) {
        guard mode == .recommend else { return }
        let marker = lastSeenMarkerIndex.map { index in videos.prefix(index).filter { !shouldRemove($0) }.count }
        updateFeed(videos.filter { !shouldRemove($0) })
        updateLastSeenMarkerIndex(marker)
    }
    func markColdStartScrollInteractionIfNeeded() {
        if isBackgroundColdStartRefreshing, isDisplayingColdStartSnapshot, !hasUserScrolledDuringColdStartRefresh {
            hasUserScrolledDuringColdStartRefresh = true
        }
    }
    func setBackgroundColdStartRefreshing(_ isRefreshing: Bool) { isBackgroundColdStartRefreshing = isRefreshing }
    func stagePendingColdStartFreshVideos(_ videos: [VideoItem]) { pendingColdStartFreshVideos = videos }
    func clearColdStartPendingState() {
        if !pendingColdStartFreshVideos.isEmpty { pendingColdStartFreshVideos = [] }
        isDisplayingColdStartSnapshot = false
        hasUserScrolledDuringColdStartRefresh = false
    }
    func applyPendingColdStartFreshVideos() {
        let fresh = filteredIncomingVideos(pendingColdStartFreshVideos, for: mode)
        clearColdStartPendingState()
        snapshotCoordinator.clearNextLaunchStandby(mode: mode)
        guard !fresh.isEmpty else { return }
        requestRevision += 1
        cancelRecommendMetadataHydrationTasks()
        let previousVideos = videos
        replaceVideos(fresh, previousVideos: previousVideos, preservingExistingRecommendations: mode == .recommend)
        snapshotCoordinator.save(videos: videos, mode: mode, lastSeenMarkerIndex: lastSeenMarkerIndex)
        state = .loaded
    }
    func recordRecommendExposure(_ video: VideoItem, index: Int) {
        if mode == .recommend {
            HomeRecommendFeedbackCenter.shared.recordExposure(
                video: video, index: index, source: libraryStore.homeRecommendFeedSourcePreference)
        }
    }
    func updateImagePrefetchProfile(_ profile: HomeFeedCoverPrefetchProfile) {
        mediaPreloadCoordinator.updateImagePrefetchProfile(profile)
        mediaPreloadCoordinator.scheduleImagePrefetch(for: videos)
    }
    func scheduleImageLookahead(visibleIndex: Int) {
        mediaPreloadCoordinator.scheduleImageLookahead(for: videos, visibleIndex: visibleIndex)
        scheduleRecommendMetadataLookahead(visibleIndex: visibleIndex)
    }
    func scheduleRecommendMetadataLookahead(visibleIndex: Int) {
        guard mode == .recommend, pageCoordinator.usesNativeAppRecommendSource(for: mode), !videos.isEmpty else {
            return
        }
        let revision = requestRevision
        recommendMetadataLookaheadTask?.cancel()
        recommendMetadataLookaheadTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self, self.requestRevision == revision, self.mode == .recommend,
                self.pageCoordinator.usesNativeAppRecommendSource(for: self.mode), !self.videos.isEmpty
            else { return }
            let start = max(0, visibleIndex - Self.metadataHydrationLookaheadBehind)
            let end = min(self.videos.count, visibleIndex + Self.metadataHydrationLookaheadAhead)
            self.recommendMetadataLookaheadTask = nil
            guard start < end else { return }
            self.scheduleRecommendMetadataHydration(
                for: Array(self.videos[start..<end]), revision: revision, reason: "lookahead")
        }
    }
    func recordRecommendClick(_ video: VideoItem) {
        if mode == .recommend {
            HomeRecommendFeedbackCenter.shared.recordClick(
                video: video, source: libraryStore.homeRecommendFeedSourcePreference)
        }
    }
    func cancelRecommendMetadataHydrationTasks() {
        recommendMetadataLookaheadTask?.cancel()
        recommendMetadataLookaheadTask = nil
        recommendMetadataHydrationTasks.values.forEach { $0.cancel() }
        recommendMetadataHydrationTasks.removeAll()
        pendingMetadataCandidates.removeAll()
        recommendMetadataHydrationAttemptCounts.removeAll()
    }
    func scheduleRecommendMetadataHydration(for candidates: [VideoItem], revision: Int, reason: String) {
        guard revision == requestRevision, mode == .recommend, pageCoordinator.usesNativeAppRecommendSource(for: mode) else { return }
        let policy = AppRecommendHydrationPolicy.resolve(
            isConservativeNetwork: PlaybackEnvironment.current.shouldPreferConservativePlayback)
        guard policy.candidateLimit > 0 else { return }
        if !recommendMetadataHydrationTasks.isEmpty {
            // Keep only the latest demand window, not one task group per scroll or append.
            pendingMetadataCandidates = Array(candidates.lazy.filter(\.needsRecommendMetadata).prefix(policy.candidateLimit))
            return
        }
        var seenIDs = Set<String>()
        var batchCandidates = [VideoItem]()
        batchCandidates.reserveCapacity(min(candidates.count, policy.candidateLimit))
        for video in candidates {
            guard video.needsRecommendMetadata else { continue }
            guard seenIDs.insert(video.id).inserted else { continue }
            guard (recommendMetadataHydrationAttemptCounts[video.id] ?? 0) < Self.maxMetadataHydrationAttemptsPerVideo
            else { continue }
            batchCandidates.append(video)
            if batchCandidates.count >= policy.candidateLimit { break }
        }
        guard !batchCandidates.isEmpty else { return }
        let batchIDs = batchCandidates.map(\.id)
        let taskKey = UUID().uuidString
        let scope = snapshotCoordinator.context(mode: mode)
        let credential = sessionStore.playbackCredentialVersion
        let api = pageCoordinator.api
        recommendMetadataHydrationTasks[taskKey] = Task(priority: .utility) { @MainActor [weak self, batchCandidates] in
            let delay = await ResourceLoadingForegroundPriorityGate.shared.backgroundDelayNanoseconds(for: .home)
            if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
            guard let self else { return }
            let current: @MainActor @Sendable () -> Bool = {
                !Task.isCancelled && self.recommendMetadataHydrationTasks[taskKey] != nil
                    && self.requestRevision == revision && self.mode == .recommend
                    && self.snapshotCoordinator.context(mode: self.mode) == scope
                    && self.sessionStore.playbackCredentialVersion == credential
            }
            defer {
                if self.recommendMetadataHydrationTasks.removeValue(forKey: taskKey) != nil {
                    let pending = self.pendingMetadataCandidates
                    self.pendingMetadataCandidates.removeAll()
                    if !Task.isCancelled, self.requestRevision == revision,
                        self.snapshotCoordinator.context(mode: self.mode) == scope,
                        self.sessionStore.playbackCredentialVersion == credential, !pending.isEmpty {
                        let ids = Set(pending.map(\.id))
                        self.scheduleRecommendMetadataHydration(for: self.videos.filter { ids.contains($0.id) },
                            revision: revision, reason: "pending")
                    }
                }
            }
            guard current() else { return }
            // Save every changed streamed batch via the existing debounced writer.
            // The final return contains the same rows, so it cannot be used as a dirty flag.
            _ = await api.hydrateRecommendMetadataIfNeeded(batchCandidates, policy: policy) { @MainActor [weak self] batch in
                guard current() else { return }
                await RemoteImageLoadSuppressionGate.shared.waitUntilAllowed(priority: .prefetch)
                guard let self, current() else { return }
                if !self.mergeHydratedVideosIfNeeded(batch, revision: revision).isEmpty {
                    self.snapshotCoordinator.save(videos: self.videos, mode: self.mode, lastSeenMarkerIndex: self.lastSeenMarkerIndex)
                }
            }
            guard current() else { return }
            for id in batchIDs { self.recommendMetadataHydrationAttemptCounts[id, default: 0] += 1 }
        }
    }
    @discardableResult private func mergeHydratedVideosIfNeeded(_ hydratedVideos: [VideoItem], revision: Int)
        -> [VideoItem]
    {
        guard revision == requestRevision, mode == .recommend, pageCoordinator.usesNativeAppRecommendSource(for: mode),
            !hydratedVideos.isEmpty
        else { return [] }
        let hydratedByID = Dictionary(hydratedVideos.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let hydratedByAID = Dictionary(
            hydratedVideos.compactMap { v in v.aid.map { ($0, v) } }, uniquingKeysWith: { first, _ in first })
        var didChange = false
        var changed = [VideoItem]()
        let mergedVideos = videos.map { video -> VideoItem in
            guard let hydrated = hydratedByID[video.id] ?? video.aid.flatMap({ hydratedByAID[$0] }) else {
                return video
            }
            guard video.matchesCatalogIdentity(hydrated) else { return video }
            let merged = video.fillingMissingCatalogMetadata(from: hydrated)
            if merged != video {
                didChange = true
                changed.append(merged)
            }
            return merged
        }
        guard didChange else { return [] }
        updateFeed(mergedVideos)
        return changed
    }
}
