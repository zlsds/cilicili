import Combine
import CoreGraphics
import Foundation

enum UploaderVideoOrder: String, CaseIterable, Identifiable, Sendable {
    case pubdate, click
    var id: String { rawValue }
    var title: String { self == .pubdate ? "最新发布" : "最多播放" }
}

enum UploaderSpaceLibraryKind: String, Hashable {
    case favorites, bangumi
    var title: String { self == .favorites ? "收藏" : "追番" }
}

nonisolated enum UploaderSpacePagerPolicy {
    static let otherSpaceSections: [UploaderSpaceSection] = [.home, .dynamics, .videos]
    static let ownSpaceSections: [UploaderSpaceSection] = UploaderSpaceSection.allCases

    static func sections(isOwnSpace: Bool) -> [UploaderSpaceSection] {
        isOwnSpace ? ownSpaceSections : otherSpaceSections
    }

    static func resolvedSelection(
        current: UploaderSpaceSection,
        available: [UploaderSpaceSection]
    ) -> UploaderSpaceSection {
        if available.contains(current) { return current }
        return available.first ?? .home
    }

    static func index(of section: UploaderSpaceSection, in available: [UploaderSpaceSection]) -> Int {
        available.firstIndex(of: section) ?? 0
    }

    static func clampedProgress(_ progress: CGFloat, pageCount: Int) -> CGFloat {
        guard progress.isFinite, pageCount > 1 else { return 0 }
        return min(max(progress, 0), CGFloat(pageCount - 1))
    }

    static func clampedIndex(for progress: CGFloat, pageCount: Int) -> Int {
        guard pageCount > 1 else { return 0 }
        return Int(clampedProgress(progress, pageCount: pageCount).rounded())
    }
}

struct UploaderVideoCategoryBucket: Equatable {
    var videos: [VideoItem] = []
    var state: LoadingState = .idle
    var page: Int = 1
    var totalCount: Int?
    var hasMore = true
    var videoOrder: UploaderVideoOrder = .pubdate
    var collectionSort: UploaderCollectionSortOrder = .newestFirst
}

struct UploaderOpusCategoryBucket: Equatable {
    var items: [UploaderSpaceOpusItem] = []
    var state: LoadingState = .idle
    var offset: String?
    var hasMore = true
}

nonisolated struct UploaderVideoCardCell: Identifiable, Equatable {
    let id: String
    let video: VideoItem
    let display: VideoCardDisplayModel
    let timeBucket: Int64
}

nonisolated struct UploaderVideoCardCellStore {
    static let defaultMaxCachedCells = 240
    static let timeBucketSeconds: TimeInterval = 60

    static func timeBucket(for date: Date) -> Int64 {
        Int64(floor(date.timeIntervalSince1970 / timeBucketSeconds))
    }

    let maxCachedCells: Int
    private var entries: [String: UploaderVideoCardCell] = [:]
    private var lastAccessSequence: [String: UInt64] = [:]
    private var sequence: UInt64 = 0
    private(set) var buildCount = 0
    private(set) var cacheHitCount = 0

    var cachedEntryCount: Int { entries.count }

    init(maxCachedCells: Int = defaultMaxCachedCells) {
        self.maxCachedCells = max(1, maxCachedCells)
    }

    mutating func cells(
        for videos: [VideoItem],
        now: Date = Date(),
        keyPrefix: String = ""
    ) -> [UploaderVideoCardCell] {
        guard !videos.isEmpty else { return [] }
        let bucket = Self.timeBucket(for: now)
        var result: [UploaderVideoCardCell] = []
        result.reserveCapacity(videos.count)
        var activeKeys = Set<String>()
        activeKeys.reserveCapacity(videos.count)

        for video in videos {
            let key = keyPrefix.isEmpty ? video.id : "\(keyPrefix):\(video.id)"
            activeKeys.insert(key)
            sequence &+= 1
            lastAccessSequence[key] = sequence
            if let existing = entries[key], existing.video == video, existing.timeBucket == bucket {
                cacheHitCount += 1
                result.append(existing)
            } else {
                buildCount += 1
                let cell = UploaderVideoCardCell(
                    id: video.id,
                    video: video,
                    display: VideoCardDisplayModel(video: video),
                    timeBucket: bucket)
                entries[key] = cell
                result.append(cell)
            }
        }

        evictIfNeeded(protecting: activeKeys)
        return result
    }

    mutating func removeAll() {
        entries.removeAll()
        lastAccessSequence.removeAll()
        sequence = 0
    }

    private mutating func evictIfNeeded(protecting activeKeys: Set<String>) {
        guard entries.count > maxCachedCells else { return }
        var overflow = entries.count - maxCachedCells
        let evictableInactive = entries.keys
            .filter { !activeKeys.contains($0) }
            .sorted { (lastAccessSequence[$0] ?? 0) < (lastAccessSequence[$1] ?? 0) }
        for key in evictableInactive where overflow > 0 {
            entries.removeValue(forKey: key)
            lastAccessSequence.removeValue(forKey: key)
            overflow -= 1
        }
        if overflow > 0 {
            let evictableAny = entries.keys
                .sorted { (lastAccessSequence[$0] ?? 0) < (lastAccessSequence[$1] ?? 0) }
            for key in evictableAny where overflow > 0 {
                entries.removeValue(forKey: key)
                lastAccessSequence.removeValue(forKey: key)
                overflow -= 1
            }
        }
    }
}

nonisolated struct UploaderCoverPrefetchPolicy: Equatable, Sendable {
    let maxCount: Int
    let maxConcurrentLoads: Int
    let shouldPrefetch: Bool

    static func resolve(
        isPageActive: Bool,
        isVideosSectionActive: Bool,
        isConservative: Bool
    ) -> UploaderCoverPrefetchPolicy {
        guard isPageActive && isVideosSectionActive else {
            return UploaderCoverPrefetchPolicy(maxCount: 0, maxConcurrentLoads: 0, shouldPrefetch: false)
        }
        return UploaderCoverPrefetchPolicy(
            maxCount: isConservative ? 4 : 14,
            maxConcurrentLoads: isConservative ? 2 : 5,
            shouldPrefetch: true)
    }
}

@MainActor final class UploaderViewModel: ObservableObject {
    typealias CoverPrefetchExecutor = @Sendable ([RemoteImageSource], Int, Int) async -> Void

    @Published var profile: UploaderProfile?
    @Published var videos: [VideoItem] = [] {
        didSet { syncAllVideoCells() }
    }
    @Published var state: LoadingState = .idle
    @Published private(set) var profileState: LoadingState = .idle
    @Published private(set) var isFollowing = false
    @Published private(set) var followerCount: Int?
    @Published private(set) var followingCount: Int?
    @Published private(set) var likeCount: Int?
    @Published private(set) var archiveCount: Int?
    @Published private(set) var isMutatingFollow = false
    @Published var followMessage: String?
    @Published private(set) var videoOrder: UploaderVideoOrder = .pubdate
    @Published private(set) var hasMoreVideos = true
    @Published var dynamicItems: [DynamicFeedItem] = []
    @Published var dynamicState: LoadingState = .idle
    let seedOwner: VideoOwner
    let viewerIdentity: UploaderSpaceRequestIdentity
    @Published private(set) var spaceOverview: UploaderSpaceOverview? {
        didSet { syncOverviewVideoCells() }
    }
    @Published private(set) var spaceOverviewState: LoadingState = .idle
    @Published private(set) var ownSpaceFavorites: UploaderSpaceFavoriteGroup?
    @Published private(set) var ownSpaceFavoritesState: LoadingState = .idle
    @Published private(set) var ownSpaceBangumi: UploaderSpaceVideoGroup?
    @Published private(set) var ownSpaceBangumiState: LoadingState = .idle
    @Published private(set) var viewerRelationState: LoadingState = .idle
    @Published private(set) var ownBangumiItems: [UploaderSpaceVideoPreview] = []
    @Published private(set) var ownBangumiListState: LoadingState = .idle
    @Published private(set) var ownBangumiLoadMoreState: LoadingState = .idle
    @Published private(set) var ownBangumiHasMore = false
    @Published private(set) var favoriteFolderPreviews: [Int: [AccountVideoEntry]] = [:]
    @Published private(set) var favoriteFolderPreviewStates: [Int: LoadingState] = [:]
    @Published private(set) var selectedSubmissionCategory: UploaderSubmissionCategory = .allVideos
    @Published private(set) var submissionCategories: [UploaderSubmissionCategory] = [.allVideos]
    @Published private(set) var isLoadingSubmissionCategories = false
    @Published private(set) var categoryVideoBuckets: [UploaderSubmissionCategory: UploaderVideoCategoryBucket] = [:] {
        didSet { syncCategoryVideoCells(previous: oldValue) }
    }
    @Published private(set) var opusBucket = UploaderOpusCategoryBucket()
    private static let paginationPrefetchWindow = 6
    static let defaultCoverPrefetchDebounceNanoseconds: UInt64 = 60_000_000
    private let api: BiliAPIClient
    private let viewerSnapshot: BiliAPIClient.RequestSnapshot
    private let nowProvider: @Sendable () -> Date
    private let coverPrefetchDebounceNanoseconds: UInt64
    private let coverPrefetchExecutor: CoverPrefetchExecutor
    private let uploaderVideosTimeoutNanoseconds: UInt64 = 8_000_000_000
    private var ownBangumiPage = 0
    private var isLoadingSpaceOverview = false
    private var videoCoverPrefetchTask: Task<Void, Never>?
    private var videoCoverPrefetchProfile: HomeFeedCoverPrefetchProfile?
    private var isPageActive = true
    private var isVideosSectionActive = true
    private var prefetchGeneration: UInt64 = 0
    private var videoCellStore = UploaderVideoCardCellStore()
    private var cachedAllVideoCells: [UploaderVideoCardCell] = []
    private var cachedCategoryVideoCells: [UploaderSubmissionCategory: [UploaderVideoCardCell]] = [:]
    private(set) var overviewArchiveCells: [UploaderVideoCardCell] = []
    private(set) var overviewLikesCells: [UploaderVideoCardCell] = []
    private(set) var overviewCoinsCells: [UploaderVideoCardCell] = []
    private var lastVideoCellTimeBucket: Int64?
    private var page = 1
    private var videoCursor: UploaderVideoPageCursor?
    private var dynamicOffset: String?
    private var dynamicHasMore = true
    private var seenDynamicOffsets = Set<String>()
    private var videoRequestRevision = 0
    private var activeVideoTask: Task<Void, Never>?
    private var opusRequestToken: UUID?
    private var hasLoadedSubmissionCategories = false
    private var discoveredCollections: [UploaderSpaceCollection] = []
    private var discoveredChargingAvailable = false
    private var discoveredOpusAvailable = false
    private var activeCategoryRequestTokens: [UploaderSubmissionCategory: UUID] = [:]
    var videoCellBuildCountForTesting: Int { videoCellStore.buildCount }
    var videoCellCacheHitCountForTesting: Int { videoCellStore.cacheHitCount }
    var cachedVideoCellCountForTesting: Int { videoCellStore.cachedEntryCount }
    var hasPendingVideoCoverPrefetchForTesting: Bool { videoCoverPrefetchTask != nil }
    var isCoverPrefetchActiveForTesting: Bool { isPageActive && isVideosSectionActive }
    init(
        seedOwner: VideoOwner,
        api: BiliAPIClient,
        nowProvider: @escaping @Sendable () -> Date = Date.init,
        coverPrefetchDebounceNanoseconds: UInt64 = UploaderViewModel.defaultCoverPrefetchDebounceNanoseconds,
        coverPrefetchExecutor: @escaping CoverPrefetchExecutor = { sources, targetPixelSize, maxConcurrent in
            await RemoteImageCache.shared.prefetch(
                sources, targetPixelSize: targetPixelSize, maximumConcurrentLoads: maxConcurrent)
        }
    ) {
        self.seedOwner = seedOwner
        self.api = api
        self.nowProvider = nowProvider
        self.coverPrefetchDebounceNanoseconds = coverPrefetchDebounceNanoseconds
        self.coverPrefetchExecutor = coverPrefetchExecutor
        viewerSnapshot = api.requestSnapshot()
        viewerIdentity = UploaderSpaceRequestIdentity(viewerSnapshot)
    }
    var spaceSections: [UploaderSpaceSection] {
        UploaderSpacePagerPolicy.sections(isOwnSpace: isOwnSpace)
    }
    var favoritePreview: UploaderSpaceFavoriteGroup? {
        if let group = spaceOverview?.favorites, group.items.contains(where: { $0.folder.id > 0 }) { return group }
        return ownSpaceFavorites ?? spaceOverview?.favorites
    }
    var bangumiPreview: UploaderSpaceVideoGroup? {
        if let group = spaceOverview?.bangumi, group.items.contains(where: { $0.seasonID != nil }) { return group }
        return ownSpaceBangumi ?? spaceOverview?.bangumi
    }
    var isCurrentViewerContext: Bool { viewerIdentity == UploaderSpaceRequestIdentity(api.requestSnapshot()) }
    private var canApplyResponse: Bool { isCurrentViewerContext && !Task.isCancelled }
    var canChangeRelation: Bool {
        isCurrentViewerContext && viewerIdentity.isLoggedIn && viewerIdentity.isPurposeEnabled
            && !viewerIdentity.guestModeEnabled && !isOwnSpace
    }
    var isOwnSpace: Bool { viewerIdentity.ownsSpace(mid: seedOwner.mid) }
    var hasMoreDynamicItems: Bool { dynamicHasMore }
    func loadInitial() async { await loadSpaceOverview() }
    func loadSpaceOverview(force: Bool = false) async {
        guard isCurrentViewerContext, !isLoadingSpaceOverview, force || spaceOverviewState == .idle else { return }
        isLoadingSpaceOverview = true
        spaceOverviewState = .loading
        profileState = .loading
        defer {
            isLoadingSpaceOverview = false
            if Task.isCancelled && isCurrentViewerContext {
                spaceOverviewState = .idle
                profileState = profile == nil ? .idle : .loaded
            }
        }
        do {
            let overview = try await api.fetchUploaderSpaceOverview(mid: seedOwner.mid, snapshot: viewerSnapshot)
            guard canApplyResponse else { return }
            spaceOverview = overview
            applyProfile(overview.profile, preservesUnknownFollowing: false)
            spaceOverviewState = .loaded
            profileState = .loaded
        } catch {
            guard canApplyResponse else { return }
            let overviewError = error.localizedDescription
            do {
                let fallback = try await api.fetchUploaderSpaceProfileFallback(
                    mid: seedOwner.mid, snapshot: viewerSnapshot)
                guard canApplyResponse else { return }
                applyProfile(fallback)
                profileState = .loaded
            } catch {
                guard canApplyResponse else { return }
                profileState = .failed(error.localizedDescription)
            }
            if canApplyResponse { spaceOverviewState = .failed(overviewError) }
        }
        guard canApplyResponse else { return }
        let shouldLoadRelation = spaceOverviewState == .loaded && spaceOverview?.profile.following == nil
        async let relationLoad: Void = loadViewerRelationIfNeeded(shouldLoad: shouldLoadRelation, force: force)
        async let favoritesLoad: Void = loadOwnSpaceFavorites(force: force)
        async let bangumiLoad: Void = loadOwnSpaceBangumi(force: force)
        _ = await (relationLoad, favoritesLoad, bangumiLoad)
    }
    private func loadViewerRelationIfNeeded(shouldLoad: Bool, force: Bool) async {
        guard shouldLoad else { return }
        await loadViewerRelation(force: force)
    }
    func loadOwnSpaceFavorites(force: Bool = false, requiresCompleteList: Bool = false) async {
        guard isOwnSpace, canApplyResponse, !ownSpaceFavoritesState.isLoading,
            requiresCompleteList || spaceOverview?.favorites?.items.contains(where: { $0.folder.id > 0 }) != true,
            force || ownSpaceFavoritesState == .idle
        else { return }
        ownSpaceFavoritesState = .loading
        defer { if Task.isCancelled, isCurrentViewerContext { ownSpaceFavoritesState = .idle } }
        do {
            let group = try await api.fetchOwnSpaceFavoritePreview(mid: seedOwner.mid, snapshot: viewerSnapshot)
            guard canApplyResponse else { return }
            ownSpaceFavorites = group
            ownSpaceFavoritesState = .loaded
        } catch { if canApplyResponse { ownSpaceFavoritesState = .failed(error.localizedDescription) } }
    }
    func loadViewerRelation(force: Bool = false) async {
        guard canChangeRelation, !Task.isCancelled, !viewerRelationState.isLoading,
            force || viewerRelationState == .idle
        else { return }
        viewerRelationState = .loading
        defer { if Task.isCancelled { viewerRelationState = .idle } }
        do {
            let relation = try await api.fetchSpaceViewerRelation(mid: seedOwner.mid, snapshot: viewerSnapshot)
            guard canApplyResponse else { return }
            applyProfile(relation.profilePatch)
            viewerRelationState = .loaded
        } catch { if canApplyResponse { viewerRelationState = .failed(error.localizedDescription) } }
    }
    func loadFavoriteFolderPreviews(folderIDs: [Int], force: Bool = false) async {
        guard canApplyResponse else { return }
        var seen = Set<Int>()
        var targetFolderIDs: [Int] = []
        targetFolderIDs.reserveCapacity(folderIDs.count)
        for folderID in folderIDs where folderID > 0 && seen.insert(folderID).inserted {
            let current = favoriteFolderPreviewStates[folderID] ?? .idle
            guard !current.isLoading, force || current == .idle else { continue }
            favoriteFolderPreviewStates[folderID] = .loading
            targetFolderIDs.append(folderID)
        }
        guard !targetFolderIDs.isEmpty else { return }
        let maxConcurrency = 3
        let api = api
        let viewerSnapshot = viewerSnapshot
        enum PreviewOutcome: Sendable {
            case loaded(folderID: Int, entries: [AccountVideoEntry])
            case failed(folderID: Int, message: String)
        }
        let outcomes = await withTaskGroup(of: PreviewOutcome.self, returning: [PreviewOutcome].self) { group in
            var iterator = targetFolderIDs.makeIterator()
            var inFlight = 0
            while inFlight < maxConcurrency, let folderID = iterator.next() {
                inFlight += 1
                group.addTask {
                    do {
                        let result = try await api.fetchFavoriteFolderVideoPage(
                            folderID: folderID, pageSize: 3, viewerSnapshot: viewerSnapshot)
                        var entryIDs = Set<String>()
                        let preview = Array(result.entries.filter { entryIDs.insert($0.id).inserted }.prefix(3))
                        return .loaded(folderID: folderID, entries: preview)
                    } catch {
                        return .failed(folderID: folderID, message: error.localizedDescription)
                    }
                }
            }
            var collected: [PreviewOutcome] = []
            collected.reserveCapacity(targetFolderIDs.count)
            while let outcome = await group.next() {
                collected.append(outcome)
                if !Task.isCancelled, isCurrentViewerContext, let nextFolderID = iterator.next() {
                    group.addTask {
                        do {
                            let result = try await api.fetchFavoriteFolderVideoPage(
                                folderID: nextFolderID, pageSize: 3, viewerSnapshot: viewerSnapshot)
                            var entryIDs = Set<String>()
                            let preview = Array(result.entries.filter { entryIDs.insert($0.id).inserted }.prefix(3))
                            return .loaded(folderID: nextFolderID, entries: preview)
                        } catch {
                            return .failed(folderID: nextFolderID, message: error.localizedDescription)
                        }
                    }
                }
            }
            return collected
        }
        guard canApplyResponse else {
            if Task.isCancelled {
                for folderID in targetFolderIDs { favoriteFolderPreviewStates[folderID] = .idle }
            }
            return
        }
        var handledIDs = Set<Int>()
        for outcome in outcomes {
            switch outcome {
            case .loaded(let folderID, let entries):
                handledIDs.insert(folderID)
                favoriteFolderPreviews[folderID] = entries
                favoriteFolderPreviewStates[folderID] = .loaded
            case .failed(let folderID, let message):
                handledIDs.insert(folderID)
                favoriteFolderPreviewStates[folderID] = .failed(message)
            }
        }
        for folderID in targetFolderIDs where !handledIDs.contains(folderID) {
            favoriteFolderPreviewStates[folderID] = .idle
        }
    }
    func loadOwnSpaceBangumi(force: Bool = false) async {
        guard isOwnSpace, canApplyResponse, !ownSpaceBangumiState.isLoading,
            spaceOverview?.bangumi?.items.contains(where: { $0.seasonID != nil }) != true,
            force || ownSpaceBangumiState == .idle
        else { return }
        ownSpaceBangumiState = .loading
        defer { if Task.isCancelled, isCurrentViewerContext { ownSpaceBangumiState = .idle } }
        do {
            let group = try await api.fetchOwnSpaceBangumiPreview(mid: seedOwner.mid, snapshot: viewerSnapshot)
            guard canApplyResponse else { return }
            ownSpaceBangumi = group
            ownSpaceBangumiState = .loaded
        } catch { if canApplyResponse { ownSpaceBangumiState = .failed(error.localizedDescription) } }
    }
    func loadOwnBangumiList(force: Bool = false) async {
        guard isOwnSpace, canApplyResponse, !ownBangumiListState.isLoading, !ownBangumiLoadMoreState.isLoading,
            force || ownBangumiListState == .idle
        else { return }
        ownBangumiListState = .loading
        defer { if Task.isCancelled { ownBangumiListState = .idle } }
        do {
            let result = try await api.fetchOwnSpaceBangumiPage(mid: seedOwner.mid, snapshot: viewerSnapshot, page: 1)
            guard canApplyResponse else { return }
            var seen = Set<Int>()
            ownBangumiItems = result.list.filter { $0.seasonID.map { seen.insert($0).inserted } == true }
            ownBangumiPage = 1
            ownBangumiHasMore =
                !ownBangumiItems.isEmpty
                && (result.total.map { ownBangumiItems.count < $0 } ?? (result.list.count == 20))
            ownBangumiLoadMoreState = .idle
            ownBangumiListState = .loaded
        } catch { if canApplyResponse { ownBangumiListState = .failed(error.localizedDescription) } }
    }
    func loadMoreOwnBangumiIfNeeded(seasonID: Int?, prefetchWindow: Int = 6) async {
        let effectiveWindow = max(6, prefetchWindow)
        guard let seasonID, ownBangumiLoadMoreState == .idle,
            let index = ownBangumiItems.lastIndex(where: { $0.seasonID == seasonID }),
            index >= max(0, ownBangumiItems.count - effectiveWindow)
        else { return }
        await loadMoreOwnBangumi()
    }
    func loadMoreOwnBangumi() async {
        guard isOwnSpace, canApplyResponse, ownBangumiHasMore, !ownBangumiListState.isLoading,
            !ownBangumiLoadMoreState.isLoading
        else { return }
        ownBangumiLoadMoreState = .loading
        defer { if Task.isCancelled { ownBangumiLoadMoreState = .idle } }
        do {
            let result = try await api.fetchOwnSpaceBangumiPage(
                mid: seedOwner.mid, snapshot: viewerSnapshot, page: ownBangumiPage + 1)
            guard canApplyResponse else { return }
            var seen = Set(ownBangumiItems.compactMap(\.seasonID))
            let incoming = result.list.filter { $0.seasonID.map { seen.insert($0).inserted } == true }
            ownBangumiItems.append(contentsOf: incoming)
            ownBangumiPage += 1
            ownBangumiHasMore =
                !incoming.isEmpty && (result.total.map { ownBangumiItems.count < $0 } ?? (result.list.count == 20))
            ownBangumiLoadMoreState = .idle
        } catch { if canApplyResponse { ownBangumiLoadMoreState = .failed(error.localizedDescription) } }
    }
    func setPageActive(_ isActive: Bool) {
        guard isPageActive != isActive else {
            if !isActive { cancelPendingVideoCoverPrefetch() }
            return
        }
        isPageActive = isActive
        if !isActive {
            cancelPendingVideoCoverPrefetch()
        }
    }
    func setVideosSectionActive(_ isActive: Bool) {
        guard isVideosSectionActive != isActive else {
            if !isActive { cancelPendingVideoCoverPrefetch() }
            return
        }
        isVideosSectionActive = isActive
        if !isActive {
            cancelPendingVideoCoverPrefetch()
        }
    }
    func cancelPendingVideoCoverPrefetch() {
        prefetchGeneration &+= 1
        videoCoverPrefetchTask?.cancel()
        videoCoverPrefetchTask = nil
    }
    func updateVideoCoverPrefetchProfile(_ profile: HomeFeedCoverPrefetchProfile) {
        guard videoCoverPrefetchProfile != profile else { return }
        videoCoverPrefetchProfile = profile
        guard isPageActive && isVideosSectionActive else { return }
        let currentVideos = activeSubmissionVideos
        if !currentVideos.isEmpty {
            scheduleVideoCoverPrefetch(for: currentVideos)
        }
    }
    func refreshVideoCellsIfTimeBucketChanged(now: Date? = nil) {
        let currentDate = now ?? nowProvider()
        let bucket = UploaderVideoCardCellStore.timeBucket(for: currentDate)
        guard lastVideoCellTimeBucket != bucket else { return }
        lastVideoCellTimeBucket = bucket
        syncAllVideoCells(now: currentDate)
        syncCategoryVideoCells(now: currentDate)
        syncOverviewVideoCells(now: currentDate)
    }
    private func syncAllVideoCells(now: Date? = nil) {
        let currentDate = now ?? nowProvider()
        lastVideoCellTimeBucket = UploaderVideoCardCellStore.timeBucket(for: currentDate)
        cachedAllVideoCells = videoCellStore.cells(for: videos, now: currentDate)
    }
    private func syncCategoryVideoCells(
        previous: [UploaderSubmissionCategory: UploaderVideoCategoryBucket]? = nil,
        now: Date? = nil
    ) {
        let currentDate = now ?? nowProvider()
        let currentBucket = UploaderVideoCardCellStore.timeBucket(for: currentDate)
        let forceAll = previous == nil || lastVideoCellTimeBucket != currentBucket
        lastVideoCellTimeBucket = currentBucket
        var next = forceAll ? [:] : cachedCategoryVideoCells
        if !forceAll {
            for existingKey in next.keys where categoryVideoBuckets[existingKey] == nil {
                next.removeValue(forKey: existingKey)
            }
        } else {
            next.reserveCapacity(categoryVideoBuckets.count)
        }
        for (category, bucket) in categoryVideoBuckets {
            if !forceAll, let prevVideos = previous?[category]?.videos, prevVideos == bucket.videos,
               next[category] != nil
            {
                continue
            }
            next[category] = videoCellStore.cells(for: bucket.videos, now: currentDate, keyPrefix: category.id)
        }
        cachedCategoryVideoCells = next
    }
    private func syncOverviewVideoCells(now: Date? = nil) {
        let currentDate = now ?? nowProvider()
        lastVideoCellTimeBucket = UploaderVideoCardCellStore.timeBucket(for: currentDate)
        let archiveVideos = Array(
            (spaceOverview?.archive?.items.compactMap { $0.video(defaultMID: seedOwner.mid) } ?? []).prefix(4))
        let likesVideos = Array(
            (spaceOverview?.likes?.items.compactMap { $0.video(defaultMID: 0) } ?? []).prefix(2))
        let coinsVideos = Array(
            (spaceOverview?.coins?.items.compactMap { $0.video(defaultMID: 0) } ?? []).prefix(2))
        overviewArchiveCells = videoCellStore.cells(
            for: archiveVideos, now: currentDate, keyPrefix: "overview:archive")
        overviewLikesCells = videoCellStore.cells(
            for: likesVideos, now: currentDate, keyPrefix: "overview:likes")
        overviewCoinsCells = videoCellStore.cells(
            for: coinsVideos, now: currentDate, keyPrefix: "overview:coins")
    }
    func loadVideosIfNeeded() async {
        guard isCurrentViewerContext else { return }
        refreshVideoCellsIfTimeBucketChanged()
        if isVideosSectionActive {
            async let categoriesTask: Void = loadSubmissionCategoriesIfNeeded()
            if state != .loaded && !state.isLoading {
                await refresh(bypassCache: false)
            }
            _ = await categoriesTask
        } else if state != .loaded && !state.isLoading {
            await refresh(bypassCache: false)
        }
    }

    var currentOwnerSnapshot: VideoOwner {
        VideoOwner(
            mid: seedOwner.mid,
            name: profile?.card?.name ?? seedOwner.name,
            face: profile?.card?.face ?? seedOwner.face)
    }

    var activeSubmissionVideos: [VideoItem] {
        switch selectedSubmissionCategory {
        case .allVideos:
            videos
        case .opus:
            []
        case .charging, .season, .series:
            categoryVideoBuckets[selectedSubmissionCategory]?.videos ?? []
        }
    }

    var activeSubmissionVideoCells: [UploaderVideoCardCell] {
        switch selectedSubmissionCategory {
        case .allVideos:
            cachedAllVideoCells
        case .opus:
            []
        case .charging, .season, .series:
            cachedCategoryVideoCells[selectedSubmissionCategory] ?? []
        }
    }

    var activeSubmissionLoadingState: LoadingState {
        switch selectedSubmissionCategory {
        case .allVideos:
            state
        case .opus:
            opusBucket.state
        case .charging, .season, .series:
            categoryVideoBuckets[selectedSubmissionCategory]?.state ?? .idle
        }
    }

    var activeSubmissionHasMore: Bool {
        switch selectedSubmissionCategory {
        case .allVideos:
            hasMoreVideos
        case .opus:
            opusBucket.hasMore
        case .charging, .season, .series:
            categoryVideoBuckets[selectedSubmissionCategory]?.hasMore ?? true
        }
    }

    var activeSubmissionTotalCount: Int? {
        switch selectedSubmissionCategory {
        case .allVideos:
            archiveCount
        case .opus:
            opusBucket.items.isEmpty ? nil : (opusBucket.hasMore ? nil : opusBucket.items.count)
        case .charging:
            categoryVideoBuckets[.charging]?.totalCount ?? (activeSubmissionVideos.isEmpty ? nil : activeSubmissionVideos.count)
        case .season(let collection), .series(let collection):
            categoryVideoBuckets[selectedSubmissionCategory]?.totalCount
                ?? (collection.totalCount > 0 ? collection.totalCount : nil)
        }
    }

    var activeVideoOrder: UploaderVideoOrder {
        switch selectedSubmissionCategory {
        case .allVideos:
            videoOrder
        case .charging:
            categoryVideoBuckets[.charging]?.videoOrder ?? .pubdate
        case .opus, .season, .series:
            .pubdate
        }
    }

    var activeCollectionSortOrder: UploaderCollectionSortOrder {
        categoryVideoBuckets[selectedSubmissionCategory]?.collectionSort ?? .newestFirst
    }

    func badgeCount(for category: UploaderSubmissionCategory) -> Int? {
        switch category {
        case .allVideos:
            archiveCount
        case .charging:
            categoryVideoBuckets[.charging]?.totalCount
        case .opus:
            opusBucket.items.isEmpty ? nil : (opusBucket.hasMore ? nil : opusBucket.items.count)
        case .season(let collection), .series(let collection):
            collection.totalCount > 0 ? collection.totalCount : nil
        }
    }

    func loadSubmissionCategoriesIfNeeded(force: Bool = false) async {
        guard isCurrentViewerContext, !isLoadingSubmissionCategories, force || !hasLoadedSubmissionCategories else {
            return
        }
        isLoadingSubmissionCategories = true
        defer { isLoadingSubmissionCategories = false }

        let mid = seedOwner.mid
        async let collectionsResult = try? api.fetchUploaderSeasonsSeriesList(mid: mid)
        async let chargingResult = try? api.fetchUploaderChargingVideoPage(mid: mid, page: 1, order: .pubdate)
        async let opusResult = try? api.fetchUploaderOpusPage(mid: mid, offset: nil)

        let collections = await collectionsResult
        let chargingPage = await chargingResult
        let opusPage = await opusResult
        guard canApplyResponse else { return }

        if let collections {
            discoveredCollections = collections
        }
        if let chargingPage, !chargingPage.videos.isEmpty || (chargingPage.totalCount ?? 0) > 0 {
            discoveredChargingAvailable = true
            let existing = categoryVideoBuckets[.charging] ?? UploaderVideoCategoryBucket()
            if force || existing.state == .idle {
                var next = existing
                next.videos = chargingPage.videos
                next.page = 1
                next.totalCount = chargingPage.totalCount ?? chargingPage.videos.count
                next.hasMore = chargingPage.hasMore && !chargingPage.videos.isEmpty
                next.state = .loaded
                categoryVideoBuckets[.charging] = next
            }
        }
        if let opusPage, !opusPage.items.isEmpty {
            discoveredOpusAvailable = true
            if force || opusBucket.state == .idle {
                opusBucket = UploaderOpusCategoryBucket(
                    items: opusPage.items,
                    state: .loaded,
                    offset: opusPage.nextOffset,
                    hasMore: opusPage.hasMore)
            }
        }
        hasLoadedSubmissionCategories = true
        rebuildSubmissionCategories()
    }

    func selectSubmissionCategory(_ category: UploaderSubmissionCategory) async {
        guard isCurrentViewerContext else { return }
        refreshVideoCellsIfTimeBucketChanged()
        selectedSubmissionCategory = category
        switch category {
        case .allVideos:
            await loadVideosIfNeeded()
        case .opus:
            await loadOpusIfNeeded()
        case .charging, .season, .series:
            await loadCategoryVideosIfNeeded(category)
        }
    }

    func refreshActiveSubmissionCategory() async {
        guard isCurrentViewerContext else { return }
        switch selectedSubmissionCategory {
        case .allVideos:
            async let categoriesTask: Void = loadSubmissionCategoriesIfNeeded(force: true)
            await refresh()
            _ = await categoriesTask
        case .opus:
            await refreshOpus()
        case .charging, .season, .series:
            await refreshCategoryVideos(selectedSubmissionCategory)
        }
    }

    func loadMoreActiveSubmissionIfNeeded(
        currentVideo: VideoItem?, prefetchWindow: Int = UploaderViewModel.paginationPrefetchWindow
    ) async {
        switch selectedSubmissionCategory {
        case .allVideos:
            await loadMoreIfNeeded(current: currentVideo, prefetchWindow: prefetchWindow)
        case .charging, .season, .series:
            await loadMoreCategoryVideosIfNeeded(
                selectedSubmissionCategory, current: currentVideo, prefetchWindow: prefetchWindow)
        case .opus:
            break
        }
    }

    func loadMoreOpusIfNeeded(currentOpus: UploaderSpaceOpusItem?, prefetchWindow: Int = 6) async {
        let effectiveWindow = max(6, prefetchWindow)
        guard isCurrentViewerContext,
            let currentOpus,
            opusBucket.hasMore,
            !opusBucket.state.isLoading,
            let index = opusBucket.items.lastIndex(where: { $0.id == currentOpus.id }),
            index >= max(0, opusBucket.items.count - effectiveWindow)
        else { return }
        await loadMoreOpus()
    }

    func changeActiveVideoOrder(_ order: UploaderVideoOrder) async {
        switch selectedSubmissionCategory {
        case .allVideos:
            await changeVideoOrder(order)
        case .charging:
            var bucket = categoryVideoBuckets[.charging] ?? UploaderVideoCategoryBucket()
            guard order != bucket.videoOrder else { return }
            bucket.videoOrder = order
            bucket.videos = []
            bucket.page = 1
            bucket.state = .idle
            categoryVideoBuckets[.charging] = bucket
            await refreshCategoryVideos(.charging)
        case .opus, .season, .series:
            break
        }
    }

    func changeActiveCollectionSortOrder(_ sortOrder: UploaderCollectionSortOrder) async {
        let category = selectedSubmissionCategory
        guard category.supportsCollectionSort else { return }
        var bucket = categoryVideoBuckets[category] ?? UploaderVideoCategoryBucket()
        guard sortOrder != bucket.collectionSort else { return }
        bucket.collectionSort = sortOrder
        bucket.videos = []
        bucket.page = 1
        bucket.state = .idle
        categoryVideoBuckets[category] = bucket
        await refreshCategoryVideos(category)
    }

    private func rebuildSubmissionCategories() {
        var next: [UploaderSubmissionCategory] = [.allVideos]
        let hasChargingSignal =
            discoveredChargingAvailable
            || videos.contains(where: \.isChargingExclusive)
            || discoveredCollections.contains(where: { $0.name.contains("充电") })
        if hasChargingSignal {
            next.append(.charging)
        }
        if discoveredOpusAvailable || !opusBucket.items.isEmpty {
            next.append(.opus)
        }
        for collection in discoveredCollections {
            switch collection.kind {
            case .season: next.append(.season(collection))
            case .series: next.append(.series(collection))
            }
        }
        submissionCategories = next
        if !next.contains(selectedSubmissionCategory) {
            selectedSubmissionCategory = .allVideos
        }
    }

    private func loadCategoryVideosIfNeeded(_ category: UploaderSubmissionCategory) async {
        let currentState = categoryVideoBuckets[category]?.state ?? .idle
        guard currentState != .loaded, !currentState.isLoading else { return }
        await refreshCategoryVideos(category)
    }

    private func refreshCategoryVideos(_ category: UploaderSubmissionCategory) async {
        guard isCurrentViewerContext else { return }
        let token = UUID()
        activeCategoryRequestTokens[category] = token
        var bucket = categoryVideoBuckets[category] ?? UploaderVideoCategoryBucket()
        bucket.state = .loading
        bucket.page = 1
        bucket.hasMore = true
        categoryVideoBuckets[category] = bucket
        defer {
            if activeCategoryRequestTokens[category] == token,
               var latest = categoryVideoBuckets[category],
               latest.state.isLoading
            {
                latest.state = latest.videos.isEmpty ? .idle : .loaded
                categoryVideoBuckets[category] = latest
            }
        }

        do {
            let result = try await fetchCategoryVideoPage(category: category, page: 1, bucket: bucket)
            guard canApplyResponse, activeCategoryRequestTokens[category] == token else { return }
            if category == .charging, result.videos.isEmpty, videos.contains(where: \.isChargingExclusive) {
                let fallback = videos.filter(\.isChargingExclusive)
                bucket.videos = fallback
                bucket.totalCount = fallback.count
                bucket.hasMore = false
                bucket.state = .loaded
            } else {
                bucket.videos = result.videos
                bucket.totalCount = result.totalCount ?? bucket.totalCount ?? (result.hasMore ? nil : result.videos.count)
                bucket.hasMore = result.hasMore && !result.videos.isEmpty
                bucket.state = .loaded
                scheduleVideoCoverPrefetch(for: result.videos)
            }
            categoryVideoBuckets[category] = bucket
        } catch {
            guard canApplyResponse, activeCategoryRequestTokens[category] == token else { return }
            if category == .charging, videos.contains(where: \.isChargingExclusive) {
                let fallback = videos.filter(\.isChargingExclusive)
                bucket.videos = fallback
                bucket.totalCount = fallback.count
                bucket.hasMore = false
                bucket.state = .loaded
            } else {
                bucket.state = .failed(error.localizedDescription)
            }
            categoryVideoBuckets[category] = bucket
        }
    }

    private func loadMoreCategoryVideosIfNeeded(
        _ category: UploaderSubmissionCategory, current: VideoItem?,
        prefetchWindow: Int = UploaderViewModel.paginationPrefetchWindow
    ) async {
        let effectiveWindow = max(Self.paginationPrefetchWindow, prefetchWindow)
        guard isCurrentViewerContext,
            let current,
            var bucket = categoryVideoBuckets[category],
            bucket.hasMore,
            !bucket.state.isLoading,
            let index = bucket.videos.lastIndex(where: { $0.id == current.id }),
            index >= max(0, bucket.videos.count - effectiveWindow)
        else { return }

        let token = UUID()
        activeCategoryRequestTokens[category] = token
        let nextPage = bucket.page + 1
        bucket.state = .loading
        categoryVideoBuckets[category] = bucket
        defer {
            if activeCategoryRequestTokens[category] == token,
               var latest = categoryVideoBuckets[category],
               latest.state.isLoading
            {
                latest.state = latest.videos.isEmpty ? .idle : .loaded
                categoryVideoBuckets[category] = latest
            }
        }

        do {
            let result = try await fetchCategoryVideoPage(category: category, page: nextPage, bucket: bucket)
            guard canApplyResponse, activeCategoryRequestTokens[category] == token else { return }
            var latest = categoryVideoBuckets[category] ?? bucket
            let existing = Set(latest.videos.map(\.id))
            let incoming = result.videos.filter { !existing.contains($0.id) }
            latest.videos.append(contentsOf: incoming)
            latest.page = nextPage
            if let total = result.totalCount { latest.totalCount = total }
            latest.hasMore = result.hasMore && !incoming.isEmpty
            latest.state = .loaded
            categoryVideoBuckets[category] = latest
            scheduleVideoCoverPrefetch(for: incoming)
        } catch {
            guard canApplyResponse, activeCategoryRequestTokens[category] == token else { return }
            var latest = categoryVideoBuckets[category] ?? bucket
            latest.state = .failed(error.localizedDescription)
            categoryVideoBuckets[category] = latest
        }
    }

    private func fetchCategoryVideoPage(
        category: UploaderSubmissionCategory,
        page: Int,
        bucket: UploaderVideoCategoryBucket
    ) async throws -> UploaderVideoPageResult {
        switch category {
        case .charging:
            return try await api.fetchUploaderChargingVideoPage(
                mid: seedOwner.mid, page: page, order: bucket.videoOrder)
        case .season(let collection), .series(let collection):
            return try await api.fetchUploaderCollectionArchivePage(
                mid: seedOwner.mid,
                collection: collection,
                authorName: currentOwnerSnapshot.name,
                page: page,
                sortOrder: bucket.collectionSort)
        case .allVideos, .opus:
            return UploaderVideoPageResult(videos: [], totalCount: nil, hasMore: false, nextCursor: nil)
        }
    }

    private func loadOpusIfNeeded() async {
        guard opusBucket.state != .loaded, !opusBucket.state.isLoading else { return }
        await refreshOpus()
    }

    private func refreshOpus() async {
        guard isCurrentViewerContext, !opusBucket.state.isLoading else { return }
        let token = UUID()
        opusRequestToken = token
        opusBucket.state = .loading
        defer {
            if opusRequestToken == token, opusBucket.state.isLoading {
                opusBucket.state = opusBucket.items.isEmpty ? .idle : .loaded
            }
        }
        do {
            let result = try await api.fetchUploaderOpusPage(mid: seedOwner.mid, offset: nil)
            guard canApplyResponse, opusRequestToken == token else { return }
            opusBucket = UploaderOpusCategoryBucket(
                items: result.items,
                state: .loaded,
                offset: result.nextOffset,
                hasMore: result.hasMore)
        } catch {
            guard canApplyResponse, opusRequestToken == token else { return }
            opusBucket.state = .failed(error.localizedDescription)
        }
    }

    private func loadMoreOpus() async {
        guard isCurrentViewerContext, opusBucket.hasMore, !opusBucket.state.isLoading else { return }
        let token = UUID()
        opusRequestToken = token
        opusBucket.state = .loading
        defer {
            if opusRequestToken == token, opusBucket.state.isLoading {
                opusBucket.state = opusBucket.items.isEmpty ? .idle : .loaded
            }
        }
        do {
            let result = try await api.fetchUploaderOpusPage(mid: seedOwner.mid, offset: opusBucket.offset)
            guard canApplyResponse, opusRequestToken == token else { return }
            let existing = Set(opusBucket.items.map(\.id))
            let incoming = result.items.filter { !existing.contains($0.id) }
            opusBucket.items.append(contentsOf: incoming)
            opusBucket.offset = result.nextOffset
            opusBucket.hasMore = result.hasMore && !incoming.isEmpty
            opusBucket.state = .loaded
        } catch {
            guard canApplyResponse, opusRequestToken == token else { return }
            opusBucket.state = .failed(error.localizedDescription)
        }
    }
    func refresh(bypassCache: Bool = true) async {
        guard isCurrentViewerContext else { return }
        activeVideoTask?.cancel()
        videoRequestRevision &+= 1
        let revision = videoRequestRevision
        state = .loading
        page = 1
        videoCursor = nil
        hasMoreVideos = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.videoRequestRevision == revision {
                    self.activeVideoTask = nil
                    if self.state.isLoading {
                        self.state = self.videos.isEmpty ? .idle : .loaded
                    }
                }
            }
            do {
                let result = try await self.fetchUploaderVideosWithTimeout(page: 1, bypassCache: bypassCache)
                guard self.canApplyResponse, self.videoRequestRevision == revision else { return }
                self.applyVideoPage(result, appending: false)
                self.scheduleVideoCoverPrefetch(for: result.videos)
                self.state = .loaded
            } catch {
                if self.canApplyResponse, self.videoRequestRevision == revision {
                    self.state = .failed(error.localizedDescription)
                }
            }
        }
        activeVideoTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }
    func loadMoreIfNeeded(
        current video: VideoItem?, prefetchWindow: Int = UploaderViewModel.paginationPrefetchWindow
    ) async {
        let effectiveWindow = max(Self.paginationPrefetchWindow, prefetchWindow)
        guard isCurrentViewerContext, let video, hasMoreVideos, !state.isLoading,
            let index = videos.lastIndex(where: { $0.id == video.id }),
            index >= max(0, videos.count - effectiveWindow)
        else { return }
        videoRequestRevision &+= 1
        let revision = videoRequestRevision
        let nextPage = page + 1
        page = nextPage
        state = .loading
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            var didApplyResponse = false
            defer {
                if self.videoRequestRevision == revision {
                    self.activeVideoTask = nil
                    if !didApplyResponse, self.state.isLoading {
                        self.page = max(1, self.page - 1)
                        self.state = self.videos.isEmpty ? .idle : .loaded
                    }
                }
            }
            do {
                let result = try await self.fetchUploaderVideosWithTimeout(page: nextPage)
                guard self.canApplyResponse, self.videoRequestRevision == revision else { return }
                self.applyVideoPage(result, appending: true)
                self.scheduleVideoCoverPrefetch(for: result.videos)
                didApplyResponse = true
                self.state = .loaded
            } catch {
                guard self.canApplyResponse, self.videoRequestRevision == revision else { return }
                self.page = max(1, self.page - 1)
                self.state = .failed(error.localizedDescription)
            }
        }
        activeVideoTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }
    func changeVideoOrder(_ order: UploaderVideoOrder) async {
        guard isCurrentViewerContext, order != videoOrder else { return }
        cancelPendingVideoCoverPrefetch()
        activeVideoTask?.cancel()
        videoOrder = order
        videos = []
        await refresh()
    }
    func loadDynamicsIfNeeded() async {
        guard dynamicState != .loaded, dynamicItems.isEmpty, !dynamicState.isLoading else { return }
        await refreshDynamics()
    }
    func refreshDynamics() async {
        guard isCurrentViewerContext, !dynamicState.isLoading else { return }
        dynamicState = .loading
        defer {
            if dynamicState.isLoading, isCurrentViewerContext {
                dynamicState = dynamicItems.isEmpty ? .idle : .loaded
            }
        }
        dynamicOffset = nil
        seenDynamicOffsets.removeAll()
        dynamicHasMore = true
        do {
            let page = try await api.fetchUploaderDynamicFeed(mid: seedOwner.mid)
            guard canApplyResponse else { return }
            applyDynamicPage(page, appending: false)
            dynamicState = .loaded
        } catch { if canApplyResponse { dynamicState = .failed(error.localizedDescription) } }
    }
    func loadMoreDynamicsIfNeeded(current item: DynamicFeedItem?, prefetchWindow: Int = 6) async {
        let effectiveWindow = max(6, prefetchWindow)
        guard let item, dynamicHasMore, !dynamicState.isLoading,
            let index = dynamicItems.lastIndex(where: { $0.id == item.id }),
            index >= max(0, dynamicItems.count - effectiveWindow)
        else { return }
        await loadMoreDynamics()
    }
    func loadMoreDynamics() async {
        guard isCurrentViewerContext, dynamicHasMore, !dynamicState.isLoading else { return }
        dynamicState = .loading
        defer {
            if dynamicState.isLoading, isCurrentViewerContext {
                dynamicState = dynamicItems.isEmpty ? .idle : .loaded
            }
        }
        do {
            let page = try await api.fetchUploaderDynamicFeed(mid: seedOwner.mid, offset: dynamicOffset)
            guard canApplyResponse else { return }
            applyDynamicPage(page, appending: true)
            dynamicState = .loaded
        } catch { if canApplyResponse { dynamicState = .failed(error.localizedDescription) } }
    }
    @discardableResult func toggleFollow() async -> Bool {
        guard isCurrentViewerContext, canChangeRelation, !isMutatingFollow else { return false }
        guard seedOwner.mid > 0 else {
            followMessage = "没有找到 UP 主 UID，无法关注"
            return false
        }
        let targetState = !isFollowing
        let previousState = isFollowing
        let previousFollowerCount = followerCount
        isMutatingFollow = true
        isFollowing = targetState
        if let followerCount { self.followerCount = max(0, followerCount + (targetState ? 1 : -1)) }
        followMessage = targetState ? "正在关注" : "正在取消关注"
        do {
            try await api.setUploaderFollowing(
                mid: seedOwner.mid, following: targetState, expectedAccountMID: viewerIdentity.accountMID)
            guard isCurrentViewerContext else { return false }
            followMessage = targetState ? "已关注" : "已取消关注"
            isMutatingFollow = false
            Task { await loadSpaceOverview(force: true) }
            return true
        } catch {
            guard isCurrentViewerContext else { return false }
            isFollowing = previousState
            followerCount = previousFollowerCount
            if case BiliAPIError.missingSESSDATA = error {
                followMessage = "登录后才能关注 UP 主"
            } else {
                followMessage = "关注状态更新失败：\(error.localizedDescription)"
            }
            isMutatingFollow = false
            return false
        }
    }
    private func fetchUploaderVideosWithTimeout(page: Int, bypassCache: Bool = false) async throws
        -> UploaderVideoPageResult
    {
        try await withThrowingTaskGroup(of: UploaderVideoPageResult.self) { group in
            let mid = seedOwner.mid
            let timeout = uploaderVideosTimeoutNanoseconds
            let cursor = videoCursor
            let order = videoOrder
            group.addTask(priority: .userInitiated) {
                try await self.api.fetchUploaderVideoPage(
                    mid: mid, page: page, cursor: cursor, order: order, bypassCache: bypassCache)
            }
            group.addTask(priority: .utility) {
                try await Task.sleep(nanoseconds: timeout)
                throw BiliAPIError.api(code: -1, message: "投稿加载超时，请稍后重试")
            }
            guard let pageResult = try await group.next() else {
                group.cancelAll()
                throw BiliAPIError.emptyData
            }
            group.cancelAll()
            return pageResult
        }
    }
    private func canDispatchCoverPrefetch(generation: UInt64) -> Bool {
        isPageActive && isVideosSectionActive && prefetchGeneration == generation
    }
    func scheduleVideoCoverPrefetch(for incomingVideos: [VideoItem], isConservative: Bool? = nil) {
        let effectiveConservative = isConservative ?? PlaybackEnvironment.current.shouldPreferConservativePlayback
        let policy = UploaderCoverPrefetchPolicy.resolve(
            isPageActive: isPageActive,
            isVideosSectionActive: isVideosSectionActive,
            isConservative: effectiveConservative)
        guard policy.shouldPrefetch else {
            cancelPendingVideoCoverPrefetch()
            return
        }
        let profile = videoCoverPrefetchProfile ?? .fallback(for: .doubleColumn)
        var seenURLs = Set<URL>()
        let sources = incomingVideos.prefix(policy.maxCount).compactMap { video -> RemoteImageSource? in
            guard let pic = video.pic?.normalizedBiliURL(),
                let source = profile.source(for: pic),
                seenURLs.insert(source.url).inserted
            else { return nil }
            return source
        }
        guard !sources.isEmpty else { return }
        let targetPixelSize = profile.targetPixelSize
        let debounceNanoseconds = coverPrefetchDebounceNanoseconds
        let executor = coverPrefetchExecutor
        let maxConcurrentLoads = policy.maxConcurrentLoads
        cancelPendingVideoCoverPrefetch()
        let generation = prefetchGeneration
        videoCoverPrefetchTask = Task(priority: .utility) { [weak self] in
            if debounceNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: debounceNanoseconds)
            }
            guard !Task.isCancelled else { return }
            guard let self else { return }
            let isAllowed = await self.canDispatchCoverPrefetch(generation: generation)
            guard isAllowed, !Task.isCancelled else { return }
            await executor(sources, targetPixelSize, maxConcurrentLoads)
            await self.clearCoverPrefetchTaskIfCurrent(generation: generation)
        }
    }
    private func clearCoverPrefetchTaskIfCurrent(generation: UInt64) {
        guard prefetchGeneration == generation else { return }
        videoCoverPrefetchTask = nil
    }
    private func applyVideoPage(_ page: UploaderVideoPageResult, appending: Bool) {
        videoCursor = page.nextCursor
        if let totalCount = page.totalCount { archiveCount = totalCount }
        if appending {
            let existing = Set(videos.map(\.id))
            let unique = page.videos.filter { !existing.contains($0.id) }
            videos.append(contentsOf: unique)
            hasMoreVideos = page.hasMore && !unique.isEmpty
        } else {
            videos = page.videos
            hasMoreVideos = page.hasMore && !page.videos.isEmpty
        }
        rebuildSubmissionCategories()
    }
    private func applyDynamicPage(_ page: DynamicFeedData, appending: Bool) {
        let normalizedOffset = page.offset?.trimmingCharacters(in: .whitespacesAndNewlines)
        let incoming = page.items ?? []
        if appending {
            let existing = Set(dynamicItems.map(\.id))
            let uniqueIncoming = incoming.filter { !existing.contains($0.id) }
            dynamicItems.append(contentsOf: uniqueIncoming)
            let hasNovelOffset: Bool = {
                guard let normalizedOffset, !normalizedOffset.isEmpty else { return false }
                return seenDynamicOffsets.insert(normalizedOffset).inserted
            }()
            dynamicOffset = normalizedOffset
            dynamicHasMore = (page.hasMore ?? false) && !uniqueIncoming.isEmpty && hasNovelOffset
        } else {
            seenDynamicOffsets.removeAll()
            if let normalizedOffset, !normalizedOffset.isEmpty {
                seenDynamicOffsets.insert(normalizedOffset)
            }
            dynamicOffset = normalizedOffset
            dynamicItems = incoming
            dynamicHasMore = (page.hasMore ?? false) && !incoming.isEmpty && (normalizedOffset?.isEmpty == false)
        }
    }
    private func applyProfile(_ profile: UploaderProfile, preservesUnknownFollowing: Bool = true) {
        var merged = self.profile?.merged(with: profile) ?? profile
        if !preservesUnknownFollowing, profile.following == nil {
            merged = UploaderProfile(
                card: merged.card, follower: merged.follower, following: nil, likeNum: merged.likeNum,
                archiveCount: merged.archiveCount)
            isFollowing = false
        }
        self.profile = merged
        if let isFollowing = profile.following { self.isFollowing = isFollowing }
        followerCount = merged.visibleFollowerCount ?? followerCount
        followingCount = merged.visibleFollowingCount ?? followingCount
        likeCount = merged.visibleLikeCount ?? likeCount
        archiveCount = merged.visibleArchiveCount ?? archiveCount
        followMessage = nil
    }
}

@MainActor final class UploaderViewModelHolder: ObservableObject {
    @Published private(set) var viewModel: UploaderViewModel?
    private var spaceIdentity: UploaderSpaceRequestIdentity?
    func configure(owner: VideoOwner, api: BiliAPIClient) {
        let identity = UploaderSpaceRequestIdentity(api.requestSnapshot())
        guard viewModel?.seedOwner.mid != owner.mid || spaceIdentity != identity else { return }
        spaceIdentity = identity
        viewModel = UploaderViewModel(seedOwner: owner, api: api)
    }
}

@MainActor final class UploaderFavoriteFolderViewModel: ObservableObject {
    @Published private(set) var entries: [AccountVideoEntry] = []
    @Published private(set) var state: LoadingState = .idle
    @Published private(set) var loadMoreState: LoadingState = .idle
    @Published private(set) var hasMore = false
    private static let paginationPrefetchWindow = 4
    private let api: BiliAPIClient
    private let folderID: Int
    private let snapshot: BiliAPIClient.RequestSnapshot
    private var page = 1
    init(folderID: Int, api: BiliAPIClient) {
        self.folderID = folderID
        self.api = api
        snapshot = api.requestSnapshot()
    }
    private var mayApply: Bool {
        !Task.isCancelled
            && UploaderSpaceRequestIdentity(snapshot) == UploaderSpaceRequestIdentity(api.requestSnapshot())
    }
    func refresh() async {
        guard mayApply, !state.isLoading, !loadMoreState.isLoading else { return }
        state = .loading
        defer { if Task.isCancelled { state = .idle } }
        do {
            let result = try await api.fetchFavoriteFolderVideoPage(folderID: folderID, viewerSnapshot: snapshot)
            guard mayApply else { return }
            var seen = Set<String>()
            entries = result.entries.filter { seen.insert($0.id).inserted }
            page = 1
            hasMore = result.hasMore && !entries.isEmpty
            loadMoreState = .idle
            state = .loaded
        } catch { if mayApply { state = .failed(error.localizedDescription) } }
    }
    func loadMoreIfNeeded(current: AccountVideoEntry) async {
        guard loadMoreState == .idle, let index = entries.lastIndex(where: { $0.id == current.id }),
            index >= max(0, entries.count - Self.paginationPrefetchWindow)
        else { return }
        await loadMore()
    }
    func loadMore() async {
        guard mayApply, hasMore, !state.isLoading, !loadMoreState.isLoading else { return }
        loadMoreState = .loading
        defer { if Task.isCancelled { loadMoreState = .idle } }
        do {
            let result = try await api.fetchFavoriteFolderVideoPage(
                folderID: folderID, page: page + 1, viewerSnapshot: snapshot)
            guard mayApply else { return }
            var seen = Set(entries.map(\.id))
            let incoming = result.entries.filter { seen.insert($0.id).inserted }
            entries.append(contentsOf: incoming)
            page += 1
            hasMore = result.hasMore && !incoming.isEmpty
            loadMoreState = .idle
        } catch { if mayApply { loadMoreState = .failed(error.localizedDescription) } }
    }
}

@MainActor final class UploaderSpaceLibraryViewModel: ObservableObject {
    @Published private(set) var folders: [UploaderSpaceFavoritePreview] = []
    @Published private(set) var bangumi: [UploaderSpaceVideoPreview] = []
    @Published private(set) var state: LoadingState = .idle
    @Published private(set) var loadMoreState: LoadingState = .idle
    @Published private(set) var hasMore = false
    let previewModel: UploaderViewModel
    private let api: BiliAPIClient
    private let mid: Int
    private let kind: UploaderSpaceLibraryKind
    private let snapshot: BiliAPIClient.RequestSnapshot
    private var page = 1
    init(owner: VideoOwner, kind: UploaderSpaceLibraryKind, api: BiliAPIClient) {
        mid = owner.mid
        self.kind = kind
        self.api = api
        snapshot = api.requestSnapshot()
        previewModel = UploaderViewModel(seedOwner: owner, api: api)
    }
    private var mayApply: Bool {
        !Task.isCancelled
            && UploaderSpaceRequestIdentity(snapshot) == UploaderSpaceRequestIdentity(api.requestSnapshot())
    }
    func refresh() async {
        guard mayApply, !state.isLoading, !loadMoreState.isLoading else { return }
        state = .loading
        defer { if Task.isCancelled { state = .idle } }
        do {
            if kind == .favorites {
                let result = try await api.fetchSpaceFavoriteFolders(mid: mid, snapshot: snapshot)
                guard mayApply else { return }
                var seen = Set<Int>()
                folders = result.items.filter { seen.insert($0.folder.id).inserted }
            } else {
                let result = try await api.fetchSpaceBangumiPage(mid: mid, snapshot: snapshot, page: 1)
                guard mayApply else { return }
                var seen = Set<Int>()
                bangumi = result.list.filter { $0.seasonID.map { seen.insert($0).inserted } == true }
                hasMore = !bangumi.isEmpty && (result.total.map { bangumi.count < $0 } ?? (result.list.count == 20))
            }
            page = 1
            loadMoreState = .idle
            state = .loaded
        } catch { if mayApply { state = .failed(error.localizedDescription) } }
    }
    func loadMore() async {
        guard mayApply, kind == .bangumi, hasMore, !state.isLoading, !loadMoreState.isLoading else { return }
        loadMoreState = .loading
        defer { if Task.isCancelled { loadMoreState = .idle } }
        do {
            let result = try await api.fetchSpaceBangumiPage(mid: mid, snapshot: snapshot, page: page + 1)
            guard mayApply else { return }
            var seen = Set(bangumi.compactMap(\.seasonID))
            let incoming = result.list.filter { $0.seasonID.map { seen.insert($0).inserted } == true }
            bangumi.append(contentsOf: incoming)
            page += 1
            hasMore = !incoming.isEmpty && (result.total.map { bangumi.count < $0 } ?? (result.list.count == 20))
            loadMoreState = .idle
        } catch { if mayApply { loadMoreState = .failed(error.localizedDescription) } }
    }
}
