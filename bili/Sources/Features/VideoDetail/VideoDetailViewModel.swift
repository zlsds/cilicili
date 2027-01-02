import Combine
import Foundation
import OSLog
import QuartzCore
import UIKit

struct VideoDetailTransientToast: Equatable {
    let id = UUID()
    let message: String
}

nonisolated struct VideoDetailPlaybackOptions: Equatable, Sendable {
    var recordsPlaybackHistory = true
    var resumesPlaybackHistory = true
    var usesStartupCaches = true
    /// Only supplied by a typed playback-link route after authoritative part validation.
    var initialSelectedPageCID:Int?=nil
    var foregroundLinkReceipt: SharedForegroundLinkReceipt? = nil
    var macReferenceReceipt:MobileMacReferencePlaybackReceipt?=nil
    var macReferencePending:MobileMacReferencePending?=nil
    /// Only supplied by the verified completed-download route. Never grants
    /// a network fallback when the exact local media disappears.
    var explicitOfflineCID:Int?=nil
    var explicitOfflineRetainedRoute:ExplicitOfflineRetainedRoute?=nil
    static let performanceTest = VideoDetailPlaybackOptions(
        recordsPlaybackHistory: false, resumesPlaybackHistory: false, usesStartupCaches: false)
}

enum VideoDetailLoadIdentity: Equatable {
    case bvid(String)
    case aid(Int)
    case pgcEpisode(episodeID: Int, seasonID: Int?)
    var metricsMessage: String {
        switch self {
        case .bvid(let bvid): "bvid=\(bvid)"
        case .aid(let aid): "aid=\(aid)"
        case .pgcEpisode(let episodeID, let seasonID): "ep_id=\(episodeID),season_id=\(seasonID ?? 0)"
        }
    }
}

enum VideoDetailLoadTimeoutError: Error { case playURL, related }

nonisolated enum VideoDetailInteractionMutationKind: Equatable, Sendable { case like, coin, favorite, follow, triple }

nonisolated enum VideoDetailPlaybackHistorySelectionPolicy {
    static func preservesManualPage(manuallySelectedCID: Int?, currentCID: Int) -> Bool {
        manuallySelectedCID == currentCID
    }
}

nonisolated struct VideoDetailInteractionMutationConfirmation: Equatable, Sendable {
    let kind: VideoDetailInteractionMutationKind
    let state: VideoInteractionState
    var previousStat: VideoStat? = nil
    var optimisticStat: VideoStat? = nil
    func reconciling(_ refreshedState: VideoInteractionState) -> VideoInteractionState {
        var reconciled = refreshedState
        switch kind {
        case .like: reconciled.isLiked = state.isLiked
        case .coin:
            reconciled.coinCount = max(refreshedState.coinCount, state.coinCount)
            if state.isLiked { reconciled.isLiked = true }
        case .favorite: reconciled.isFavorited = state.isFavorited
        case .follow: reconciled.isFollowing = state.isFollowing
        case .triple:
            if state.isLiked { reconciled.isLiked = true }
            reconciled.coinCount = max(refreshedState.coinCount, state.coinCount)
            if state.isFavorited { reconciled.isFavorited = true }
        }
        return reconciled
    }
    func reconcilingStat(_ refreshedStat: VideoStat?) -> VideoStat? {
        guard let refreshedStat, let previousStat, let optimisticStat else { return refreshedStat }
        let resolvedLike: Int? = {
            guard let refreshed = refreshedStat.like, let prev = previousStat.like, let opt = optimisticStat.like,
                opt != prev, refreshed == prev
            else { return refreshedStat.like }
            return opt
        }()
        let resolvedCoin: Int? = {
            guard let refreshed = refreshedStat.coin, let prev = previousStat.coin, let opt = optimisticStat.coin,
                opt != prev, refreshed == prev
            else { return refreshedStat.coin }
            return opt
        }()
        let resolvedFavorite: Int? = {
            guard let refreshed = refreshedStat.favorite, let prev = previousStat.favorite,
                let opt = optimisticStat.favorite, opt != prev, refreshed == prev
            else { return refreshedStat.favorite }
            return opt
        }()
        return VideoStat(
            view: refreshedStat.view, danmaku: refreshedStat.danmaku, reply: refreshedStat.reply,
            like: resolvedLike, coin: resolvedCoin, favorite: resolvedFavorite)
    }
}

nonisolated struct VideoDetailFavoriteFolderMutationConfirmation: Equatable, Sendable {
    static let defaultTTL: TimeInterval = 8.0
    let aid: Int
    let addedFolderIDs: Set<Int>
    let removedFolderIDs: Set<Int>
    let recordedAt: Date
    var ttl: TimeInterval = defaultTTL

    func isExpired(at now: Date = Date()) -> Bool {
        now.timeIntervalSince(recordedAt) > ttl
    }

    func isSatisfied(by folders: [FavoriteFolder]) -> Bool {
        let byID = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0) })
        let allAddedMatch = addedFolderIDs.allSatisfy { id in
            guard let folder = byID[id] else { return true }
            return folder.isFavorited
        }
        let allRemovedMatch = removedFolderIDs.allSatisfy { id in
            guard let folder = byID[id] else { return true }
            return !folder.isFavorited
        }
        return allAddedMatch && allRemovedMatch
    }

    func applying(to folders: [FavoriteFolder]) -> [FavoriteFolder] {
        folders.map { folder in
            if addedFolderIDs.contains(folder.id) {
                return folder.updatingFavorited(true)
            }
            if removedFolderIDs.contains(folder.id) {
                return folder.updatingFavorited(false)
            }
            return folder
        }
    }
}

nonisolated enum VideoDetailInteractionReliabilityPolicy {
    static func shouldVerifyAmbiguousMutationResult(after error: Error) -> Bool {
        if error is DecodingError { return true }
        if let apiError = error as? BiliAPIError {
            switch apiError {
            case .emptyData, .missingPayload: return true
            case .api(let code, _): return code == -500 || (500...599).contains(code)
            default: return false
            }
        }
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .networkConnectionLost,
            .notConnectedToInternet, .cannotLoadFromNetwork, .badServerResponse, .resourceUnavailable:
            return true
        default: return false
        }
    }
}

nonisolated enum VideoDetailPlaybackStartupRelease: Sendable { case firstFrame, failed }

nonisolated struct VideoDetailPlaybackStartupWaiter: Sendable {
    let acceptsFailure: Bool
    let continuation: CheckedContinuation<VideoDetailPlaybackStartupRelease?, Never>
}

extension UIApplication {
    var videoDetailKeyWindow: UIWindow? {
        playbackDetailForegroundKeyWindow
            ?? connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).first(
                where: \.isPlaybackDetailPrimaryKeyWindow)
    }
}

@MainActor struct VideoDetailViewModelHolderCleanupActions {
    let viewModel: VideoDetailViewModel
    func makeCleanupPlayback() -> @Sendable () -> Void {
        { [viewModel] in Task { @MainActor [viewModel] in viewModel.stopPlaybackForDeallocation() } }
    }
}

@MainActor final class VideoDetailViewModelHolder: ObservableObject {
    @Published var viewModel: VideoDetailViewModel?
    let runtimeSettings = VideoDetailRuntimeSettingsStore()
    let startedWithPrecreatedViewModel: Bool
    private var cleanupPlayback: (@Sendable () -> Void)?
    init(
        claimingPrecreatedRouteID routeID: UUID? = nil,
        seedVideoCID: Int? = nil,
        returnsToPortraitSwipeFeedOnPop: Bool = false,
        initialPortraitDetailResumeTime: TimeInterval? = nil
    ) {
        if let routeID,
           let precreated = PrecreatedVideoDetailRouteStore.shared.claim(routeID: routeID),
           !precreated.isPlaybackInvalidatedForNavigation
        {
            precreated.returnsToPortraitSwipeFeedOnPop = returnsToPortraitSwipeFeedOnPop
            if let initialPortraitDetailResumeTime, initialPortraitDetailResumeTime > 0.25 {
                precreated.pendingPlaybackHistoryResumeTime = initialPortraitDetailResumeTime
                precreated.pendingPlaybackHistoryResumeCID = seedVideoCID
            }
            runtimeSettings.bind(precreated.libraryStore)
            viewModel = precreated
            startedWithPrecreatedViewModel = true
            VideoDetailPlaybackLocator.currentViewModel = precreated
            cleanupPlayback = VideoDetailViewModelHolderCleanupActions(viewModel: precreated).makeCleanupPlayback()
        } else {
            startedWithPrecreatedViewModel = false
        }
    }
    func configure(
        seedVideo: VideoItem, api: BiliAPIClient, libraryStore: LibraryStore, sessionStore: SessionStore,
        sponsorBlockService: SponsorBlockService,
        playbackOptions: VideoDetailPlaybackOptions = VideoDetailPlaybackOptions(),
        portraitFeed: PortraitFeedSession? = nil,
        returnsToPortraitSwipeFeedOnPop: Bool = false,
        initialPortraitDetailResumeTime: TimeInterval? = nil,
        startupRouteMeasurement:StartupRouteMeasurementReceipt?=nil
    ) {
        runtimeSettings.bind(libraryStore)
        guard viewModel == nil else { return }
        if let routeID = startupRouteMeasurement?.routeID,
           let precreated = PrecreatedVideoDetailRouteStore.shared.claim(routeID: routeID),
           !precreated.isPlaybackInvalidatedForNavigation
        {
            precreated.returnsToPortraitSwipeFeedOnPop = returnsToPortraitSwipeFeedOnPop
            if let initialPortraitDetailResumeTime, initialPortraitDetailResumeTime > 0.25 {
                precreated.pendingPlaybackHistoryResumeTime = initialPortraitDetailResumeTime
                precreated.pendingPlaybackHistoryResumeCID = seedVideo.cid
            }
            viewModel = precreated
            VideoDetailPlaybackLocator.currentViewModel = precreated
            cleanupPlayback = VideoDetailViewModelHolderCleanupActions(viewModel: precreated).makeCleanupPlayback()
            return
        }
        let vm = VideoDetailViewModel(
            seedVideo: seedVideo, api: api, libraryStore: libraryStore, sessionStore: sessionStore,
            sponsorBlockService: sponsorBlockService, playbackOptions: playbackOptions,startupRouteMeasurement:startupRouteMeasurement)
        vm.returnsToPortraitSwipeFeedOnPop = returnsToPortraitSwipeFeedOnPop
        if let initialPortraitDetailResumeTime, initialPortraitDetailResumeTime > 0.25 {
            vm.pendingPlaybackHistoryResumeTime = initialPortraitDetailResumeTime
            vm.pendingPlaybackHistoryResumeCID = seedVideo.cid
        }
        // Ordinary retained-player matching tolerates an unknown CID, but an
        // explicit deep link may only adopt a verified same-part session.
        if playbackOptions.explicitOfflineRetainedRoute==nil,let explicitCID=playbackOptions.initialSelectedPageCID {
            if let retained=InAppMiniPlayerCoordinator.shared.activeSession,retained.selectedCID != explicitCID {
                InAppMiniPlayerCoordinator.shared.close(flushHistory:true)
            }
            if let retained=SystemMiniPlayerCoordinator.shared.activeSession,retained.selectedCID != explicitCID {
                SystemMiniPlayerCoordinator.shared.stopActiveMiniPlayer()
            }
        }
        // A pending or newly resolved reference owner is a distinct user
        // action. It may not steal the retained session during VM construction.
        if let offline=playbackOptions.explicitOfflineRetainedRoute {
            if let retained=InAppMiniPlayerCoordinator.shared.claimExplicitOfflineSession(offline) {
                vm.adoptRetainedMiniPlayerSession(retained,fromInAppMiniPlayer:true)
            }else if let retained=SystemMiniPlayerCoordinator.shared.claimExplicitOfflineSession(offline) {
                vm.adoptRetainedMiniPlayerSession(retained)
            }else{
                vm.state = .failed("本地小窗会话已失效，请重新打开下载文件。")
                vm.playURLState = .failed("本地小窗会话已失效，请重新打开下载文件。")
            }
        }else if playbackOptions.macReferenceReceipt == nil,playbackOptions.macReferencePending == nil,
           playbackOptions.explicitOfflineCID == nil {
            if let inAppRetainedSession = InAppMiniPlayerCoordinator.shared.claimSessionIfMatching(for: seedVideo,
                explicitCID:playbackOptions.initialSelectedPageCID) {
                vm.adoptRetainedMiniPlayerSession(inAppRetainedSession, fromInAppMiniPlayer: true)
            } else if let retainedSession = SystemMiniPlayerCoordinator.shared.claimSessionIfMatching(for: seedVideo,
                explicitCID:playbackOptions.initialSelectedPageCID) {
                vm.adoptRetainedMiniPlayerSession(retainedSession)
            }
        }
        if let portraitFeed {
            vm.portraitFeed = portraitFeed
            portraitFeed.activate(owner: vm)
            let unifiedLayout = PortraitFeedChromePolicy.usesUnifiedPortraitToolbarLayout(
                isPortraitFeedActive: true, allowsVerticalPaging: portraitFeed.allowsVerticalPaging)
            vm.portraitFeedTopToolbarModel.update(
                isPortraitFeedActive: true,
                isSwipeFeedMode: unifiedLayout,
                showsHomePageSwitcher: PortraitFeedChromePolicy.showsHomePageSwitcher(
                    isPortraitFeedActive: true, allowsVerticalPaging: portraitFeed.allowsVerticalPaging),
                isVisible: true,
                interactionCounts: PortraitFeedInteractionCounts(
                    enabled: libraryStore.showsVideoDetailActionCounts, stat: seedVideo.stat))
        }
        viewModel = vm
        VideoDetailPlaybackLocator.currentViewModel = vm
        cleanupPlayback = VideoDetailViewModelHolderCleanupActions(viewModel: vm).makeCleanupPlayback()
    }
    deinit { cleanupPlayback?() }
}

/// The sheet and playback chrome observe the same selection without subscribing to every player update.
@MainActor final class PortraitCommentPresentation: ObservableObject {
    @Published var subject: CommentsSheetSubject?

    func matches(_ candidate: CommentsSheetSubject, target: VideoDetailCommentTarget?) -> Bool {
        guard let target, subject?.id == candidate.id else { return false }
        return candidate.commentOID == target.oid && candidate.commentType == target.type
    }
}

@MainActor final class VideoDetailViewModel: ObservableObject {
    static let danmakuSegmentDuration: TimeInterval = 6 * 60
    nonisolated static let relatedRecommendationsLimit = 6
    static let qualitySwitchWarmupTimeout: TimeInterval = 1.15
    static let hlsRenditionPrebuildDelayNanoseconds: UInt64 = 850_000_000
    static let hlsRenditionPrebuildStepNanoseconds: UInt64 = 360_000_000
    static let hlsRenditionPrebuildTimeout: TimeInterval = 0.78
    static let playbackTransitionReleaseDelayNanoseconds: UInt64 = 220_000_000
    static let playbackTransitionFadeDurationNanoseconds: UInt64 = 280_000_000
    static let playbackTransitionMaximumRetainNanoseconds: UInt64 = 6_000_000_000
    static let playbackRecoveryReloadAttemptLimit = SharedPlaybackRefreshPolicy.playURLAttemptLimit
    @Published var detail: VideoItem {
        didSet {
            if oldValue.bvid != detail.bvid {
                if let intent = startupTapIntent {
                    StartupTapMeasurementLedger.shared.invalidate(intent, reason: "bvidChanged")
                }
                clearStartupDiagnosticsLaunchBinding(clearLedgerSnapshot: true)
                detailStartupDemandFence.invalidate()
                subtitleRenderStore.invalidateTrackLoad()
                chapterStore.reset()
                endedOverlayController.reset()
                portraitFeed?.synchronizeCurrentVideo(detail)
            }
            handleCommentSubjectChangeIfNeeded(from: oldValue, to: detail)
            if let subject = portraitComments.subject,
                oldValue.bvid != detail.bvid || !portraitComments.matches(subject, target: commentTarget)
            {
                portraitComments.subject = nil
            }
            refreshDetailDisplayMetrics()
            if isPortraitFeedPresentationActive {
                scheduleRenderStoreSync([.description, .playback, .danmaku])
            } else {
                scheduleRenderStoreSync([.description, .playback, .networkDiagnostics, .danmaku])
            }
        }
    }
    @Published var playVariants: [PlayVariant] = [] { didSet { scheduleRenderStoreSync(.playback) } }
    @Published var selectedPlayVariant: PlayVariant? {
        didSet {
            scheduleRenderStoreSync([.playback, .networkDiagnostics])
        }
    }
    let commentsRenderStore = VideoDetailCommentsRenderStore()
    let relatedRenderStore = VideoDetailRelatedRenderStore()
    let interactionRenderStore = VideoDetailInteractionRenderStore()
    let playbackRenderStore = VideoDetailPlaybackRenderStore()
    let commentThreadRenderStore = VideoDetailCommentThreadRenderStore()
    let favoriteFolderRenderStore = VideoDetailFavoriteFolderRenderStore()
    let danmakuSettingsRenderStore = VideoDetailDanmakuSettingsRenderStore()
    let danmakuRenderStore = VideoDetailDanmakuRenderStore()
    let subtitleRenderStore = VideoDetailSubtitleStore()
    let chapterStore = VideoChapterStore()
    let networkDiagnosticsRenderStore = VideoDetailNetworkDiagnosticsRenderStore()
    let descriptionRenderStore = VideoDetailDescriptionRenderStore()
    let playerIdentityRenderStore = VideoDetailPlayerIdentityRenderStore()
    var detailDisplayMetrics = VideoDetailDisplayMetrics()
    var uploaderProfile: UploaderProfile? { didSet { refreshUploaderFanCountText() } }
    var uploaderFanCountText = "粉丝 -" { didSet { scheduleRenderStoreSync(.description) } }
    var didRecordDetailLoadedEvent = false
    var hasResolvedDetailMetadata = false { didSet { scheduleRenderStoreSync(.description) } }
    var related: [VideoItem] = [] {
        didSet {
            relatedRenderStore.updateRelated(related)
            portraitFeed?.appendRelatedVideosIfNeeded(playbackRelatedRecommendations, for: detail.bvid)
            if endedOverlayController.mode.isVisible {
                refreshEndedOverlayCandidatesIfVisible()
            }
        }
    }
    var playbackRelatedRecommendations: [VideoItem] { Self.playbackQueueRelated(from: related) }
    nonisolated static func playbackQueueRelated(from displayed: [VideoItem]) -> [VideoItem] {
        Array(displayed.prefix(relatedRecommendationsLimit))
    }
    var relatedState: LoadingState = .idle { didSet { relatedRenderStore.updateState(relatedState) } }
    var lastRelatedLoadTimedOut = false { didSet { relatedRenderStore.updateTimedOut(lastRelatedLoadTimedOut) } }
    var relatedPaginationEngine = VideoDetailRelatedPaginationEngine()
    var relatedLoadingTask, relatedRefreshTask, relatedPreloadTask, relatedArtworkPrefetchTask: Task<Void, Never>?
    var relatedLoadingGeneration = 0
    var relatedRefreshGeneration = 0
    var relatedPreloadGeneration = 0
    var relatedArtworkPrefetchGeneration = 0
    var relatedArtworkLayoutWidth: CGFloat?
    var relatedArtworkHorizontalInset: CGFloat?
    var playURLLoadGeneration = 0
    var initialLoadTask: Task<Void, Never>?
    var referenceLiveCDNProbeTask: Task<Void, Never>?
    var activeReferenceLiveCDNProbeSource: UUID?
    weak var activeReferenceLiveCDNProbeCatalog: DesktopCatalog?
    var commentListState = VideoDetailCommentListState()
    let replyPreviewHydrator = CommentReplyPreviewHydrator()
    var replyThreads: [Int: [Comment]] = [:] { didSet { syncCommentThreadRenderStore() } }
    var replyThreadStates: [Int: LoadingState] = [:] { didSet { syncCommentThreadRenderStore() } }
    var replyThreadPages: [Int: Int] = [:]
    var replyThreadOffsets: [Int: String] = [:]
    var replyThreadHasMore: [Int: Bool] = [:] { didSet { syncCommentThreadRenderStore() } }
    var replyThreadSorts: [Int: CommentSort] = [:] { didSet { syncCommentThreadRenderStore() } }
    var replyThreadFoldCards: [Int: CommentFoldCard] = [:] { didSet { syncCommentThreadRenderStore() } }
    var replyThreadLoadingFoldIDs: Set<Int> = [] { didSet { syncCommentThreadRenderStore() } }
    var replyThreadLoadTokens: [Int: UUID] = [:]
    var dialogThreads: [String: [Comment]] = [:] { didSet { syncCommentThreadRenderStore() } }
    var dialogThreadStates: [String: LoadingState] = [:] { didSet { syncCommentThreadRenderStore() } }
    var dialogThreadOffsets: [String: String] = [:]
    var dialogThreadHasMore: [String: Bool] = [:] { didSet { syncCommentThreadRenderStore() } }
    var dialogThreadLoadTokens: [String: UUID] = [:]
    var deepLinkCommentThreadAnchor: VideoDetailCommentThreadAnchor?
    let commentActionCoordinator = CommentActionCoordinator()
    @Published var selectedCID: Int? {
        didSet {
            if oldValue != selectedCID {
                let switchedAwayFromKnownCID: Bool = {
                    guard let oldCID = oldValue, oldCID > 0 else { return false }
                    return selectedCID != oldCID
                }()
                let mismatchesIntentCID: Bool = {
                    guard let newCID = selectedCID, newCID > 0,
                          let intentCID = startupTapIntent?.cid, intentCID > 0
                    else { return false }
                    return intentCID != newCID
                }()
                if switchedAwayFromKnownCID || mismatchesIntentCID {
                    hasSwitchedCIDFromInitialLaunch = true
                    legacySessionBoundCID = nil
                    if let intent = startupTapIntent {
                        StartupTapMeasurementLedger.shared.invalidate(intent, reason: "cidChanged")
                    }
                    clearStartupDiagnosticsLaunchBinding(clearLedgerSnapshot: true)
                } else if !hasSwitchedCIDFromInitialLaunch,
                          legacySessionBoundCID == nil,
                          let newCID = selectedCID, newCID > 0
                {
                    legacySessionBoundCID = newCID
                }
                detailStartupDemandFence.invalidate()
                subtitleRenderStore.invalidateTrackLoad()
                chapterStore.reset()
                endedOverlayController.reset()
            }
            scheduleRenderStoreSync([.playback, .networkDiagnostics])
        }
    }
    @Published var state: LoadingState = .idle { didSet { scheduleRenderStoreSync(.playback) } }
    @Published var playURLState: LoadingState = .idle {
        didSet {
            scheduleRenderStoreSync(.playback)
            if playURLState.isLoading {
                beginPlaybackStartupAttempt()
            } else if case .failed(let message) = playURLState {
                if let intent = startupTapIntent,
                   !isPlaybackInvalidatedForNavigation,
                   StartupTapMeasurementLedger.shared.matches(intent, bvid: detail.bvid, cid: selectedCID)
                {
                    StartupTapMeasurementLedger.shared.recordLaunchFailure(
                        intent,
                        bvid: detail.bvid,
                        cid: nil,
                        reason: message)
                }
                pendingStartupPlayURLTrace = nil
                finishPlaybackStartupWaiters(with: .failed)
            }
        }
    }
    @Published var isSwitchingPlayQuality = false { didSet { scheduleRenderStoreSync(.playback) } }
    @Published var pendingPlayVariantID: String? { didSet { scheduleRenderStoreSync(.playback) } }
    @Published var playbackContentMode: PlayerPlaybackContentMode = .video {
        didSet {
            if playbackContentMode == .audioOnly { endedOverlayController.reset() }
            scheduleRenderStoreSync([.playback, .networkDiagnostics, .danmaku])
        }
    }
    @Published var isSwitchingVideoListenMode = false { didSet { scheduleRenderStoreSync(.playback) } }
    @Published var isShowingSubtitleSelection = false
    @Published var isShowingQualitySelection = false
    @Published var isShowingCastSelection = false
    @Published var videoListenAudioVariants: [VideoListenAudioVariant] = []
    @Published var selectedVideoListenAudioPreferenceKey: String?
    var automaticVideoListenAudioVariantID: String?
    var failedVideoListenAudioVariantIDs = Set<String>()
    var pendingVideoListenPlaybackIntent, pendingAutomaticPlaybackIntent, pendingPageSwitchPlaybackIntent: Bool?
    var autoPlayRelatedVisitedKeys = Set<String>()
    var playbackCompletionTask: Task<Void, Never>?
    var playbackCompletionTaskToken: UUID?
    @Published var videoListenPgcSeasonInfo: PgcSeasonInfo?
    var videoListenPgcSeasonID: Int?
    @Published var videoListenQueueSession: VideoListenQueueSession
    var videoListenQueueTask, videoListenContentSwitchTask, videoListenSleepTimerTask: Task<Void, Never>?
    var videoListenQueueTaskGeneration = 0
    @Published var videoListenSleepTimerOption: VideoListenSleepTimerOption = .off
    @Published var videoListenSleepTimerDeadline: Date?
    let videoListenPlaybackSessionStore: VideoListenPlaybackSessionStore
    var pendingVideoListenPlaybackSessionState: VideoListenPlaybackSessionState?
    @Published var interactionState = VideoInteractionState() {
        didSet { scheduleRenderStoreSync([.interaction, .description]) }
    }
    @Published var interactionMessage: String? { didSet { scheduleRenderStoreSync(.interaction) } }
    @Published var isMutatingInteraction = false {
        didSet { scheduleRenderStoreSync([.interaction, .favoriteFolder, .description]) }
    }
    var isMutatingLike = false {
        didSet {
            refreshInteractionMutationAggregate()
            scheduleRenderStoreSync(.interaction)
        }
    }
    var isMutatingCoin = false {
        didSet {
            refreshInteractionMutationAggregate()
            scheduleRenderStoreSync(.interaction)
        }
    }
    var isMutatingFavorite = false {
        didSet {
            refreshInteractionMutationAggregate()
            scheduleRenderStoreSync([.interaction, .favoriteFolder])
        }
    }
    var isMutatingFollow = false {
        didSet {
            refreshInteractionMutationAggregate()
            scheduleRenderStoreSync([.interaction, .description])
        }
    }
    var interactionMutationRevision = 0
    @Published var favoriteFolders: [FavoriteFolder] = [] { didSet { scheduleRenderStoreSync(.favoriteFolder) } }
    @Published var favoriteFolderState: LoadingState = .idle { didSet { scheduleRenderStoreSync(.favoriteFolder) } }
    var pendingFavoriteFolderConfirmation: VideoDetailFavoriteFolderMutationConfirmation?
    let playbackSession = PlaybackSession()
    let endedOverlayController = PlayerEndedOverlayController()
    var stablePlayerIdentity: String?
    var stablePlayerErrorCancellable, stablePlayerFirstFrameCancellable: AnyCancellable?
    var stablePlayerEndedResetCancellables: Set<AnyCancellable> = []
    @Published var stablePlayerViewModel: PlayerStateViewModel? {
        didSet {
            if let oldValue, oldValue !== stablePlayerViewModel {
                ActivePlaybackCoordinator.shared.unregisterHistoryFlushHandler(for: oldValue)
            }
            playbackSession.replaceActivePlayer(with: stablePlayerViewModel)
            stablePlayerEndedResetCancellables.removeAll()
            if let player = stablePlayerViewModel {
                ActivePlaybackCoordinator.shared.registerHistoryFlushHandler(for: player) { [weak self, weak player] in
                    guard let self, let player, self.stablePlayerViewModel === player,
                        !self.isPlaybackInvalidatedForNavigation
                    else { return }
                    self.saveCurrentPlaybackProgressBeforeContentSwitch()
                }
                player.isPlayingPublisher
                    .removeDuplicates()
                    .filter { $0 }
                    .sink { [weak self] _ in
                        self?.endedOverlayController.reset()
                    }
                    .store(in: &stablePlayerEndedResetCancellables)
                player.isUserSeekingPublisher
                    .removeDuplicates()
                    .filter { $0 }
                    .sink { [weak self] _ in
                        self?.endedOverlayController.reset()
                    }
                    .store(in: &stablePlayerEndedResetCancellables)
                player.playbackClock.explicitSeekPublisher
                    .sink { [weak self] _ in
                        guard let self else { return }
                        self.endedOverlayController.reset()
                        if let intent = self.startupTapIntent {
                            StartupTapMeasurementLedger.shared.invalidate(intent, reason: "explicitSeek")
                            self.startupTapIntent = nil
                            self.activePlayURLLoadProvenance = nil
                            self.pendingStartupAPIReady = nil
                            self.pendingStartupPlayURLTrace = nil
                            self.committedStartupPlayURLTraceTapID = nil
                            if self.activeDiagnosticsTapID == intent.id,
                               StartupTapMeasurementLedger.shared.snapshot(
                                   ownerID: self.startupDiagnosticsOwnerID,
                                   tapID: intent.id,
                                   bvid: self.detail.bvid,
                                   cid: self.selectedCID) == nil
                            {
                                self.activeDiagnosticsTapID = nil
                            }
                        }
                    }
                    .store(in: &stablePlayerEndedResetCancellables)
                player.engineDiagnosticsPublisher
                    .map { PlayerFormatChipInfo.from(diagnostics: $0)?.compactInlineSummary }
                    .removeDuplicates()
                    .sink { [weak self] _ in
                        self?.scheduleRenderStoreSync(.description)
                    }
                    .store(in: &stablePlayerEndedResetCancellables)
            }
            cleanupStablePlaybackBeforeDeinit = stablePlayerViewModel.map { player in
                { Task { @MainActor [player] in player.stop(reason: .deallocated) } }
            }
            scheduleRenderStoreSync([.networkDiagnostics, .playerIdentity, .description])
        }
    }
    @Published var playbackFallbackMessage: String? {
        didSet { scheduleRenderStoreSync([.interaction, .networkDiagnostics]) }
    }
    @Published var transientFeedbackToast: VideoDetailTransientToast?
    /// Set by the portrait player's comment button; the detail page presents the comment sheet for it (Issue #78).
    let portraitComments = PortraitCommentPresentation()
    var danmakuItems: [DanmakuItem] = []
    var danmakuItemsRevision = 0
    var danmakuMaskInfo: VideoPlayerDanmakuMaskInfo?
    @Published var danmakuState: LoadingState = .idle
    @Published var isDanmakuEnabled = true {
        didSet { scheduleRenderStoreSync([.playback, .danmakuSettings, .danmaku]) }
    }
    @Published var danmakuSettings: DanmakuSettings = .default {
        didSet { scheduleRenderStoreSync([.danmakuSettings, .danmaku]) }
    }
    var danmakuTask, danmakuStartupLoadTask, danmakuPrefetchTask: Task<Void, Never>?
    var danmakuStartupLoadToken: UUID?
    var danmakuLoadGeneration = 0
    var danmakuSegmentTasks: [Int: Task<Void, Never>] = [:]
    var loadedDanmakuSegments = Set<Int>()
    var loadingDanmakuSegments = Set<Int>()
    var danmakuSegmentItems: [Int: [DanmakuItem]] = [:]
    var didFallbackToFullDanmakuLoad = false
    var lastDanmakuScheduleKey: DanmakuScheduleKey?
    var isDanmakuUnderPlaybackLoad = false
    var isDanmakuClosedByOwner = false
    var danmakuDraftsByCID: [Int: String] = [:]
    var lastDanmakuSentAt: Date?
    @Published var detailLoadElapsedMilliseconds: Int? { didSet { scheduleRenderStoreSync(.networkDiagnostics) } }
    @Published var playURLElapsedMilliseconds: Int? { didSet { scheduleRenderStoreSync(.networkDiagnostics) } }
    @Published var relatedElapsedMilliseconds: Int? { didSet { scheduleRenderStoreSync(.networkDiagnostics) } }
    struct StartupPlayURLLoadProvenance: Equatable {
        let tapID: UUID
        let bvid: String
        let cid: Int
        let loadStartedAt: CFTimeInterval
    }
    struct PendingStartupAPIReadyEvidence: Equatable {
        let tapID: UUID
        let bvid: String
        let cid: Int
        let loadStartedAt: CFTimeInterval
        let playURLGeneration: Int
        let resolvedAt: CFTimeInterval
        let playURLSource: String
        let cacheDisposition: String
    }
    struct PendingStartupPlayURLTraceEvidence: Equatable {
        let tapID: UUID
        let bvid: String
        let cid: Int
        let loadID: UInt64?
        let loadStartedAt: CFTimeInterval
        let playURLGeneration: Int
        let playbackScope: PlaybackSourceContextScope
        let attemptFields: [String: String]
        let candidateFields: [String: String]
        let candidateGeneration: Int?
    }
    struct RecordedStartupAPIReadyKey: Equatable {
        let tapID: UUID
        let loadStartedAt: CFTimeInterval
        let playURLGeneration: Int
    }
    let startupDiagnosticsOwnerID = UUID()
    let routeOpenedAt = Date()
    var legacySessionBoundCID: Int?
    var hasSwitchedCIDFromInitialLaunch = false
    var startupTapIntent: StartupTapIntent? { didSet { scheduleRenderStoreSync(.networkDiagnostics) } }
    var activeDiagnosticsTapID: UUID? { didSet { scheduleRenderStoreSync(.networkDiagnostics) } }
    var startupPlayerGeneration: UInt64 = 0
    var activePlayURLLoadProvenance: StartupPlayURLLoadProvenance?
    var pendingStartupAPIReady: PendingStartupAPIReadyEvidence?
    var pendingStartupPlayURLTrace: PendingStartupPlayURLTraceEvidence?
    var committedStartupPlayURLTraceTapID: UUID?
    var recordedStartupAPIReadyKey: RecordedStartupAPIReadyKey?
    var startupTapCacheDisposition = "unknown"
    @Published var lastPlayURLSource: String? {
        didSet {
            if lastPlayURLSource == "offline", let intent = startupTapIntent {
                StartupTapMeasurementLedger.shared.invalidate(intent, reason: "offlinePlayback")
                clearStartupDiagnosticsLaunchBinding(clearLedgerSnapshot: true)
            }
            scheduleRenderStoreSync(.networkDiagnostics)
        }
    }
    func clearStartupDiagnosticsLaunchBinding(clearLedgerSnapshot: Bool = false) {
        startupTapIntent = nil
        activeDiagnosticsTapID = nil
        activePlayURLLoadProvenance = nil
        pendingStartupAPIReady = nil
        pendingStartupPlayURLTrace = nil
        committedStartupPlayURLTraceTapID = nil
        recordedStartupAPIReadyKey = nil
        if clearLedgerSnapshot {
            StartupTapMeasurementLedger.shared.clearSnapshot(ownerID: startupDiagnosticsOwnerID)
        }
    }
    /// Captures the exact pre-history monotonic PlayURL resolution timestamp locally
    /// WITHOUT prematurely binding a provisional CID in the ledger.
    func capturePendingStartupAPIReady(
        bvid: String,
        cid: Int,
        loadStartedAt: CFTimeInterval?,
        playURLGeneration: Int,
        source: String,
        cacheDisposition: String? = nil,
        at resolvedAt: CFTimeInterval = CACurrentMediaTime()
    ) {
        guard !isPlaybackInvalidatedForNavigation,
              let intent = startupTapIntent,
              let loadStartedAt,
              recordedStartupAPIReadyKey != RecordedStartupAPIReadyKey(
                  tapID: intent.id,
                  loadStartedAt: loadStartedAt,
                  playURLGeneration: playURLGeneration),
              playURLLoadStartTime == loadStartedAt,
              startupPlayURLGeneration == playURLGeneration,
              detail.bvid == bvid,
              selectedCID == cid,
              cid > 0,
              !source.isEmpty,
              source != "offline",
              source != "portraitStandby",
              resolvedAt.isFinite,
              resolvedAt >= intent.at,
              let provenance = activePlayURLLoadProvenance,
              provenance.tapID == intent.id,
              provenance.bvid == bvid,
              provenance.cid == cid,
              provenance.loadStartedAt == loadStartedAt
        else { return }
        let resolvedCache: String = {
            if let cacheDisposition, !cacheDisposition.isEmpty { return cacheDisposition }
            if source == "network" { return "miss" }
            if source == "pendingCache" || source == "playableCache" || source == "cache" {
                return startupTapCacheDisposition
            }
            return "unknown"
        }()
        pendingStartupAPIReady = PendingStartupAPIReadyEvidence(
            tapID: intent.id,
            bvid: bvid,
            cid: cid,
            loadStartedAt: loadStartedAt,
            playURLGeneration: playURLGeneration,
            resolvedAt: resolvedAt,
            playURLSource: source,
            cacheDisposition: resolvedCache)
    }
    func clearPendingStartupAPIReadyIfMatching(
        bvid: String,
        cid: Int?,
        loadStartedAt: CFTimeInterval?,
        playURLGeneration: Int
    ) {
        guard let pending = pendingStartupAPIReady else { return }
        if pending.bvid == bvid,
           (cid == nil || pending.cid == cid),
           pending.loadStartedAt == loadStartedAt,
           pending.playURLGeneration == playURLGeneration
        {
            pendingStartupAPIReady = nil
        }
    }
    /// Commits the captured pre-history API-ready timestamp ONLY along the final
    /// verified `(owner, CID, generation)` manifest path after authoritative `bind(...)` succeeds.
    func commitPendingStartupAPIReady(
        for intent: StartupTapIntent,
        bvid: String,
        cid: Int,
        variant: PlayVariant
    ) {
        guard !isPlaybackInvalidatedForNavigation,
              let pending = pendingStartupAPIReady,
              recordedStartupAPIReadyKey != RecordedStartupAPIReadyKey(
                  tapID: pending.tapID,
                  loadStartedAt: pending.loadStartedAt,
                  playURLGeneration: pending.playURLGeneration),
              pending.tapID == intent.id,
              pending.bvid == bvid,
              pending.cid == cid,
              pending.loadStartedAt == playURLLoadStartTime,
              pending.playURLGeneration == startupPlayURLGeneration,
              currentPlayURLData != nil,
              variant.isPlayable,
              variant.videoURL?.isFileURL != true,
              variant.audioURL?.isFileURL != true,
              !pending.playURLSource.isEmpty,
              pending.playURLSource != "offline",
              pending.playURLSource != "portraitStandby"
        else { return }
        StartupTapMeasurementLedger.shared.recordAPIReady(
            intent,
            bvid: bvid,
            cid: cid,
            cacheDisposition: pending.cacheDisposition,
            playURLSource: pending.playURLSource,
            at: pending.resolvedAt)
        recordedStartupAPIReadyKey = RecordedStartupAPIReadyKey(
            tapID: pending.tapID,
            loadStartedAt: pending.loadStartedAt,
            playURLGeneration: pending.playURLGeneration)
        pendingStartupAPIReady = nil
    }
    /// Stages bounded passive PlayURL trace fields locally by immutable exact
    /// `(tapID, bvid, cid, loadID, loadStartedAt, generation, playbackScope)`
    /// without prematurely binding a provisional CID in the ledger.
    func stagePendingStartupPlayURLTrace(
        bvid: String,
        cid: Int?,
        loadID: UInt64?,
        loadStartedAt: CFTimeInterval?,
        playURLGeneration: Int,
        playbackScope: PlaybackSourceContextScope,
        isCandidateCommit: Bool,
        build: (Double) -> [String: String]
    ) {
        guard !isPlaybackInvalidatedForNavigation,
              let cid, cid > 0,
              let loadStartedAt,
              let intent = startupTapIntent,
              committedStartupPlayURLTraceTapID != intent.id,
              detail.bvid == bvid,
              selectedCID == cid,
              playURLLoadStartTime == loadStartedAt,
              startupPlayURLGeneration == playURLGeneration,
              currentPlaybackSourceContextScope() == playbackScope,
              let provenance = activePlayURLLoadProvenance,
              provenance.tapID == intent.id,
              provenance.bvid == bvid,
              provenance.cid == cid,
              provenance.loadStartedAt == loadStartedAt,
              StartupTapMeasurementLedger.shared.matches(intent, bvid: bvid, cid: cid)
        else { return }
        if let loadID, !playURLLoadCoordinator.owns(loadID) { return }
        let fields = build(intent.at)
        guard !fields.isEmpty else { return }

        var attemptFields: [String: String] = [:]
        var candidateFields: [String: String] = [:]
        var candidateGeneration: Int? = nil
        if let existing = pendingStartupPlayURLTrace,
           existing.tapID == intent.id,
           existing.bvid == bvid,
           existing.cid == cid,
           existing.loadID == loadID,
           existing.loadStartedAt == loadStartedAt,
           existing.playbackScope == playbackScope,
           existing.playURLGeneration <= playURLGeneration
        {
            attemptFields = existing.attemptFields
            candidateFields = existing.candidateFields
            candidateGeneration = existing.candidateGeneration
        }

        if isCandidateCommit {
            candidateFields = fields
            candidateGeneration = playURLGeneration
        } else {
            for (key, value) in fields where !value.isEmpty {
                if attemptFields[key] == nil || attemptFields[key] == "unknown" {
                    attemptFields[key] = value
                }
            }
        }

        pendingStartupPlayURLTrace = PendingStartupPlayURLTraceEvidence(
            tapID: intent.id,
            bvid: bvid,
            cid: cid,
            loadID: loadID,
            loadStartedAt: loadStartedAt,
            playURLGeneration: playURLGeneration,
            playbackScope: playbackScope,
            attemptFields: attemptFields,
            candidateFields: candidateFields,
            candidateGeneration: candidateGeneration)
    }
    func clearPendingStartupPlayURLCandidateTraceIfMatching(
        bvid: String,
        cid: Int?,
        loadID: UInt64?,
        loadStartedAt: CFTimeInterval?,
        playURLGeneration: Int
    ) {
        guard let pending = pendingStartupPlayURLTrace,
              pending.bvid == bvid,
              (cid == nil || pending.cid == cid),
              pending.loadStartedAt == loadStartedAt,
              (loadID == nil || pending.loadID == loadID),
              pending.candidateGeneration == playURLGeneration
        else { return }
        if pending.attemptFields.isEmpty {
            pendingStartupPlayURLTrace = nil
        } else {
            pendingStartupPlayURLTrace = PendingStartupPlayURLTraceEvidence(
                tapID: pending.tapID,
                bvid: pending.bvid,
                cid: pending.cid,
                loadID: pending.loadID,
                loadStartedAt: pending.loadStartedAt,
                playURLGeneration: pending.playURLGeneration,
                playbackScope: pending.playbackScope,
                attemptFields: pending.attemptFields,
                candidateFields: [:],
                candidateGeneration: nil)
        }
    }
    /// Merges staged passive PlayURL trace fields into the ledger ONLY on the
    /// first authoritative player CID `bind(...)` after resume exclusion passes,
    /// freezing the first-load trace so subsequent same-tap recovery reloads
    /// cannot overwrite it into a hybrid with first-load `apiReadyMs`.
    func commitPendingStartupPlayURLTrace(
        for intent: StartupTapIntent,
        bvid: String,
        cid: Int,
        variant: PlayVariant
    ) {
        defer { pendingStartupPlayURLTrace = nil }
        guard !isPlaybackInvalidatedForNavigation,
              committedStartupPlayURLTraceTapID != intent.id,
              currentPlayURLData != nil,
              variant.isPlayable,
              variant.videoURL?.isFileURL != true,
              variant.audioURL?.isFileURL != true,
              lastPlayURLSource != "offline",
              lastPlayURLSource != "portraitStandby"
        else { return }
        committedStartupPlayURLTraceTapID = intent.id
        guard let pending = pendingStartupPlayURLTrace,
              pending.tapID == intent.id,
              pending.bvid == bvid,
              pending.cid == cid,
              pending.loadStartedAt == playURLLoadStartTime,
              pending.playbackScope == currentPlaybackSourceContextScope(),
              pending.playURLGeneration == startupPlayURLGeneration,
              (pending.candidateFields.isEmpty || pending.candidateGeneration == startupPlayURLGeneration),
              (pending.loadID.map { playURLLoadCoordinator.owns($0) } ?? true)
        else { return }
        if !pending.attemptFields.isEmpty {
            StartupTapMeasurementLedger.shared.recordPlayURLTrace(
                intent,
                bvid: bvid,
                cid: cid,
                values: pending.attemptFields,
                overwriteExisting: false)
        }
        if !pending.candidateFields.isEmpty {
            StartupTapMeasurementLedger.shared.recordPlayURLTrace(
                intent,
                bvid: bvid,
                cid: cid,
                values: pending.candidateFields,
                overwriteExisting: true)
        }
    }
    var currentPlayURLData: PlayURLData? {
        didSet {
            currentPlayURLContextScope = nil
            chainFailedVideoURLMemory.clear()
        }
    }
    @Published var resumeDiagnostics: PlaybackResumeDiagnostics = .none {
        didSet { scheduleRenderStoreSync(.networkDiagnostics) }
    }
    let api: BiliAPIClient
    let libraryStore: LibraryStore
    let sessionStore: SessionStore
    let sponsorBlockService: SponsorBlockService
    let playbackOptions: VideoDetailPlaybackOptions
    var backgroundTasks = [UUID: Task<Void, Never>]()
    var pageLoadingTask, detailLoadingTask, playVariantSwitchTask, commentsLoadingTask, commentMediaPrefetchTask: Task<Void, Never>?
    var pageLoadingToken, detailLoadingToken, commentsLoadingToken, playVariantSwitchToken: UUID?
    var playURLLoadCoordinator = PlayURLLoadCoordinator()
    var startupPlayURLRequest: StartupPlayURLRequest?
    var activeMacReferencePlan:MacDeclaredPlaybackPlan?
    var activeMacReferenceReceipt:MobileMacReferencePlaybackReceipt?
    var activeMacReferencePending:MobileMacReferencePending?
    private var failedMacReferencePending:MobileMacReferencePending?
    private var referenceFailureRequiresReopen=false
    private var referenceStartupSidecarGate=MacStartupSidecarGate()
    var referenceRetryAllowed:Bool {!isMacReferenceRoute || !referenceFailureRequiresReopen}
    var referenceContentSwitchTask:Task<Void,Never>?
    private var didEnterMacReferenceRoute=false
    private var supersededInitialReferenceReceipt=false
    private var didRelinquishReferenceToMini=false
    var macReferenceReceipt:MobileMacReferencePlaybackReceipt? {
        activeMacReferenceReceipt ?? (activeMacReferencePending == nil && !supersededInitialReferenceReceipt ? playbackOptions.macReferenceReceipt:nil)
    }
    var isMacReferenceRoute:Bool {
        didEnterMacReferenceRoute || activeMacReferenceReceipt != nil || activeMacReferencePending != nil ||
            playbackOptions.macReferenceReceipt != nil || playbackOptions.macReferencePending != nil
    }
    func relinquishReferenceToRetainedPlayer(_ player:PlayerStateViewModel) {
        guard let context=player.referencePlaybackContext,
              context.owns(ownerID:player.referencePlaybackOwnerID),
              [InAppMiniPlayerCoordinator.shared.activeSession,SystemMiniPlayerCoordinator.shared.activeSession]
                .compactMap({$0}).contains(where:{$0.playerViewModel===player && $0.currentReferenceContext===context}) else{return}
        // Old detail callbacks can arrive after the new view already claimed
        // this same player. The old detail has permanently relinquished it.
        didRelinquishReferenceToMini=true;supersededInitialReferenceReceipt=true
        activeMacReferenceReceipt=nil;activeMacReferencePending=nil
    }
    func adoptCurrentReferenceRetainedContext(_ context: ReferencePlaybackContext) {
        didRelinquishReferenceToMini=false
        didEnterMacReferenceRoute=true
        activeMacReferenceReceipt=context.receipt
        activeMacReferencePlan=context.currentPlan
        activeMacReferencePending=nil
    }
    var startupPlayURLGeneration = 0
    nonisolated struct CloudHistoryResumeFetch: Sendable {
        let id = UUID()
        let aid: Int
        let identity: CloudHistoryReadIdentity
        let task: Task<VideoHistoryProgress?, Never>
    }
    var cloudHistoryResumeFetch: CloudHistoryResumeFetch?
    var hlsRenditionPrebuildTask: Task<Void, Never>?
    var hlsRenditionPrebuildGeneration = 0
    var filterCancellable, sponsorBlockCancellable: AnyCancellable?
    var sponsorBlockTask, sponsorBlockSubtitleFetchTask: Task<Void, Never>?
    var sponsorBlockSegments: [SponsorBlockSegment] = []
    var sponsorBlockRemoteSegments: [SponsorBlockSegment] = []
    var sponsorBlockViewPoints: [VideoViewPoint] = []
    var sponsorBlockLocalSubtitleCues: [VideoSubtitleCue] = []
    var sponsorBlockSubtitleCueCID: Int?
    var sponsorBlockIdentity: String?
    var sponsorBlockGeneration = 0
    var playbackTransitionPlayerViewModel: PlayerStateViewModel? { didSet { scheduleRenderStoreSync(.playerIdentity) } }
    var playbackTransitionSnapshot: PlaybackTransitionSnapshot? { didSet { scheduleRenderStoreSync(.playerIdentity) } }
    var playbackTransitionFallbackCoverURL: URL? { didSet { scheduleRenderStoreSync(.playerIdentity) } }
    var playbackTransitionOpacity = 0.0 { didSet { scheduleRenderStoreSync(.playerIdentity) } }
    var playbackTransitionReleaseTask: Task<Void, Never>?
    var playbackTransitionReleaseGeneration = 0
    var playbackStartupRelease: VideoDetailPlaybackStartupRelease?
    var playbackStartupWaiters: [UUID: VideoDetailPlaybackStartupWaiter] = [:]
    var didSelectPlayVariantManually = false
    var manuallySelectedPlayVariantQuality: Int?
    var failedPlayVariantIDs = Set<String>()
    var currentPlayURLContextScope: PlaybackSourceContextScope?
    var sameRepresentationRouteRetryBudget = SameRepresentationRouteRetryBudget()
    var chainFailedVideoURLMemory = MPVChainFailedVideoURLMemory()
    var playbackRecoveryAttemptCount = 0
    var playbackRecoveryCoordinator = VideoDetailPlaybackRecoveryCoordinator()
    var lastBufferingCDNRefreshCount = 0
    var playbackRecoveryReloadTask, bufferingCDNRefreshTask: Task<Void, Never>?
    var playbackRecoveryReloadGeneration = 0
    var bufferingCDNRefreshGeneration = 0
    var renderStoreSyncTask: Task<Void, Never>?
    var pendingRenderStoreSyncs: VideoDetailRenderStoreSyncMask = []
    var renderStoreSyncGeneration = 0
    let detailStartupDemandFence = RootPlaybackDemandFence()
    var isPlaybackInvalidatedForNavigation = false {
        didSet { if isPlaybackInvalidatedForNavigation {
            detailStartupDemandFence.invalidate()
            // A covered player can retain its presentation owner until a new video takes over.
            let keepsSuspendedReference = isAwaitingRelatedVideoReturnPlayback && !isExitingVideoDetailRoute
                && stablePlayerViewModel.map { player in
                    guard let context = player.referencePlaybackContext, context.receipt === macReferenceReceipt else { return false }
                    return context.owns(ownerID: player.referencePlaybackOwnerID)
                } == true
            if !keepsSuspendedReference {
                retireReferenceOwnershipIfNotRelinquished()
            }
            referenceContentSwitchTask?.cancel()
            clearPendingReferencePortraitStandby()
        } }
    }
    func retireReferenceOwnershipIfNotRelinquished() {
        guard !didRelinquishReferenceToMini else { return }
        macReferenceReceipt?.retire()
        activeMacReferencePending?.retire()
        playbackOptions.macReferencePending?.retire()
    }
    var isPlaybackTerminatedForNavigation = false
    var isPlaybackStopPending = false
    var hasCompletedNavigationExitTransition = false
    var shouldResumePlaybackAfterCancelledNavigation = false
    var pendingNavigationResumeTime: TimeInterval?
    var evictedNavigationIntent: EvictedNavigationPlaybackIntent?
    var hasPendingNavigationInterruption = false
    var navigationLifecycleGeneration: UInt64 = 0
    var isExitingVideoDetailRoute = false
    var didTransferToSystemMiniPlayer = false
    var pendingPlaybackHistoryResumeTime: TimeInterval? {
        didSet { pendingCloudHistoryIdentity = nil }
    }
    var pendingCloudHistoryIdentity: CloudHistoryReadIdentity?
    var pendingPlaybackHistoryResumeCID: Int?
    var didResolveCloudHistoryResume = false
    var isAwaitingInitialManualPlayback = false
    var isAwaitingRelatedVideoReturnPlayback = false
    /// Set when the page was opened in the portrait player from the home feed, or entered it from its 竖屏
    /// button (Issue #78).
    var portraitFeed: PortraitFeedSession?
    /// True when this standard video detail page was pushed on top of 「刷视频」 (`PortraitFeedDetailRoute`), so
    /// popping via official swipe-back or bottom-left button returns directly to 「刷视频」.
    var returnsToPortraitSwipeFeedOnPop = false
    var portraitFeedDetailActions: PortraitFeedDetailActions?
    let portraitFeedTopToolbarModel = PortraitFeedTopToolbarModel()
    /// Comments and related videos are not reloaded while swiping; collapsing to the detail page loads them.
    var portraitFeedNeedsInlineContentReload = false
    var portraitFeedStandbyEntry: PortraitFeedStandbyEntry?
    // Visual-only witness for a fully prepared item reserved during actual
    // confirmed admission. The native range gate stays closed until exact bind.
    var pendingReferencePortraitStandby:PortraitFeedStandbyEntry?
    var pendingReferencePortraitStandbyOwnerID:UUID?
    var pendingReferenceStandbyCancellables=Set<AnyCancellable>()
    var portraitFeedStandbyTask: Task<Void, Never>?
    var referencePortraitStandbyCancellables=Set<AnyCancellable>()
    var manuallySelectedPageCID: Int?
    var hasStartedInitialLoad = false
    private var isInitialLoadInFlight = false
    private(set) var initialLoadExecutionCount = 0
    private var prefetchedSeedAvatarURLString: String?
    var uploaderInteractionTask: Task<Void, Never>?
    var uploaderInteractionLoadIdentity: String?
    var uploaderInteractionLoadGeneration = 0
    var lastUserSeekAt: Date?
    var detailLoadStartTime: CFTimeInterval?
    var playURLLoadStartTime: CFTimeInterval? {
        didSet {
            pendingStartupAPIReady = nil
            pendingStartupPlayURLTrace = nil
            guard let admittedAt = playURLLoadStartTime,
                  !isPlaybackInvalidatedForNavigation,
                  let intent = startupTapIntent,
                  let cid = selectedCID, cid > 0,
                  StartupTapMeasurementLedger.shared.matches(intent, bvid: detail.bvid, cid: cid)
            else {
                activePlayURLLoadProvenance = nil
                return
            }
            activePlayURLLoadProvenance = StartupPlayURLLoadProvenance(
                tapID: intent.id,
                bvid: detail.bvid,
                cid: cid,
                loadStartedAt: admittedAt)
            StartupTapMeasurementLedger.shared.recordAPIAdmitted(
                intent,
                bvid: detail.bvid,
                cid: nil,
                at: admittedAt)
        }
    }
    var relatedLoadStartTime: CFTimeInterval?
    var isRouteRemovedFromNavigationStack: (() -> Bool)?
    var isRouteVisibleForPlaybackReturn: (() -> Bool)?
    var playerWindowFrameProvider: (() -> (frame: CGRect?, window: UIWindow?))?
    private var cleanupStablePlaybackBeforeDeinit: (@Sendable () -> Void)?
    let relatedLoadTimeoutNanoseconds: UInt64 = 5_000_000_000
    init(
        seedVideo: VideoItem, api: BiliAPIClient, libraryStore: LibraryStore, sessionStore: SessionStore,
        sponsorBlockService: SponsorBlockService,
        playbackOptions: VideoDetailPlaybackOptions = VideoDetailPlaybackOptions(),
        videoListenPlaybackSessionStore: VideoListenPlaybackSessionStore? = nil,
        startupRouteMeasurement:StartupRouteMeasurementReceipt?=nil
    ) {
        self.detail = seedVideo
        let explicitCID=playbackOptions.initialSelectedPageCID
        let initialSelectedCID = explicitCID ?? seedVideo.historyCID ?? seedVideo.cid ?? seedVideo.pages?.first?.cid
        self.selectedCID = initialSelectedCID
        if let initialSelectedCID, initialSelectedCID > 0 {
            self.legacySessionBoundCID = initialSelectedCID
        }
        self.manuallySelectedPageCID=explicitCID
        if explicitCID != nil{self.didResolveCloudHistoryResume=true}
        self.videoListenQueueSession = VideoListenQueueSession(seedVideo: seedVideo)
        self.videoListenPlaybackSessionStore = videoListenPlaybackSessionStore ?? VideoListenPlaybackSessionStore()
        self.api = api
        self.libraryStore = libraryStore
        self.sessionStore = sessionStore
        self.sponsorBlockService = sponsorBlockService
        self.playbackOptions = playbackOptions
        if playbackOptions.resumesPlaybackHistory, let resumeTime = seedVideo.historyResumeTime, resumeTime > 0.25 {
            pendingPlaybackHistoryResumeTime = resumeTime
            pendingPlaybackHistoryResumeCID = explicitCID ?? seedVideo.historyCID ?? selectedCID
        }
        self.isDanmakuEnabled = libraryStore.danmakuEnabled
        self.danmakuSettings = libraryStore.danmakuSettings
        self.commentListState.selectedSort = libraryStore.defaultCommentSort
        let startupWantsPlayback=playbackOptions.macReferencePending?.initialWantsPlayback ??
            playbackOptions.macReferenceReceipt?.initialWantsPlayback ?? libraryStore.videoDetailAutoplayEnabled
        self.isAwaitingInitialManualPlayback = !startupWantsPlayback
        if startupWantsPlayback {
            let ledger=StartupTapMeasurementLedger.shared
            let claimed:StartupTapIntent?
            if let receipt=startupRouteMeasurement {
                claimed=ledger.claimRoute(receipt,bvid:seedVideo.bvid,
                    cid:playbackOptions.macReferencePending?.requestedCID ?? selectedCID,targetOwnerID:startupDiagnosticsOwnerID)
            } else {
                claimed=ledger.claim(bvid:seedVideo.bvid,cid:selectedCID,targetOwnerID:startupDiagnosticsOwnerID)
            }
            self.startupTapIntent = claimed
            self.activeDiagnosticsTapID = claimed?.id
        }
        refreshDetailDisplayMetrics()
        refreshUploaderFanCountText()
        configureLifecycleBindings()
        syncAllRenderStores()
    }
    deinit {
        videoListenQueueTask?.cancel()
        videoListenContentSwitchTask?.cancel()
        videoListenSleepTimerTask?.cancel()
        playbackCompletionTask?.cancel()
        cleanupStablePlaybackBeforeDeinit?()
        playbackTransitionReleaseTask?.cancel()
        portraitFeedStandbyTask?.cancel()
        referenceContentSwitchTask?.cancel()
        if let pendingEntry=pendingReferencePortraitStandby {
            pendingEntry.referencePreviewAuthority?.retire()
            Task { @MainActor [player=pendingEntry.playerViewModel] in player.stop(reason:.deallocated) }
        }
        if let standbyEntry = portraitFeedStandbyEntry {
            standbyEntry.referencePreviewAuthority?.retire()
            Task { @MainActor [player = standbyEntry.playerViewModel] in player.stop(reason: .deallocated) }
        }
        if let transitionPlayer = playbackTransitionPlayerViewModel {
            Task { @MainActor [transitionPlayer] in transitionPlayer.stop(reason: .deallocated) }
        }
        Task { @MainActor in VideoDetailRotationWindowMask.remove() }
        backgroundTasks.values.forEach { $0.cancel() }
        pageLoadingTask?.cancel()
        detailLoadingTask?.cancel()
        playVariantSwitchTask?.cancel()
        commentsLoadingTask?.cancel()
        startupPlayURLRequest?.cancel()
        cloudHistoryResumeFetch?.task.cancel()
        hlsRenditionPrebuildTask?.cancel()
        playbackRecoveryReloadTask?.cancel()
        bufferingCDNRefreshTask?.cancel()
        renderStoreSyncTask?.cancel()
        playbackStartupWaiters.values.forEach { $0.continuation.resume(returning: nil) }
        relatedLoadingTask?.cancel()
        relatedRefreshTask?.cancel()
        relatedPreloadTask?.cancel()
        relatedArtworkPrefetchTask?.cancel()
        uploaderInteractionTask?.cancel()
        sponsorBlockTask?.cancel()
        sponsorBlockSubtitleFetchTask?.cancel()
        danmakuTask?.cancel()
        danmakuStartupLoadTask?.cancel()
        danmakuPrefetchTask?.cancel()
        commentMediaPrefetchTask?.cancel()
        danmakuSegmentTasks.values.forEach { $0.cancel() }
        Self.cancelMediaWarmupsPreservingCache()
    }
    var hasMoreComments: Bool { !commentsEnd }
    var shouldShowEmptyCommentsState: Bool {
        guard didCompleteInitialCommentLoad, comments.isEmpty, commentState == .loaded else { return false }
        return detail.stat?.reply.map { $0 == 0 && commentsEnd } ?? commentsEnd
    }
    var shouldShowCommentReloadPrompt: Bool {
        didCompleteInitialCommentLoad && comments.isEmpty && commentState == .loaded && !shouldShowEmptyCommentsState
    }
    private func configureLifecycleBindings() {
        let goodsAndMentionFilter = Publishers.CombineLatest4(
            libraryStore.$blocksGoodsComments, libraryStore.$blocksPinnedLotteryComments,
            libraryStore.$blocksAtOnlyComments, libraryStore.$blockedCommentAtLimit)
        let keywordAndBlacklistFilter = Publishers.CombineLatest(
            libraryStore.$blockedCommentKeywords, libraryStore.$blockedCommentAuthorMIDs)
        filterCancellable = Publishers.CombineLatest(goodsAndMentionFilter, keywordAndBlacklistFilter).map {
            left, right in
            BiliCommentFilterPolicy(
                blocksGoodsComments: left.0, blocksPinnedLotteryComments: left.1, blocksAtOnlyComments: left.2,
                blockedAtMentionLimit: left.3, blockedKeywords: right.0, blockedAuthorMIDs: right.1)
        }.removeDuplicates().dropFirst().sink { [weak self] policy in
            guard self?.isPlaybackInvalidatedForNavigation != true else { return }
            self?.refilterLoadedComments(policy: policy)
        }
        let sbCore = Publishers.CombineLatest4(
            libraryStore.$sponsorBlockEnabled, libraryStore.$sponsorBlockDataSourceMode,
            libraryStore.$sponsorBlockServerURL, libraryStore.$sponsorBlockEnabledCategories)
        let sbLocal = Publishers.CombineLatest4(
            libraryStore.$sponsorBlockLocalChaptersEnabled, libraryStore.$sponsorBlockLocalCommentsEnabled,
            libraryStore.$sponsorBlockLocalDanmakuEnabled, libraryStore.$sponsorBlockLocalSubtitlesEnabled)
        sponsorBlockCancellable = Publishers.CombineLatest(sbCore, sbLocal).map { core, local in
            SponsorBlockConfig(
                isEnabled: core.0, dataSourceMode: core.1, customServerURL: core.2, enabledCategories: core.3,
                localChaptersEnabled: local.0, localCommentsEnabled: local.1,
                localDanmakuEnabled: local.2, localSubtitlesEnabled: local.3)
        }.removeDuplicates().dropFirst().sink { [weak self] config in
            guard let self, !self.isPlaybackInvalidatedForNavigation else { return }
            self.stablePlayerViewModel?.setSponsorBlockEnabled(config.isEnabled)
            if config.isEnabled {
                self.scheduleSponsorBlockSegmentsAfterFirstFrame()
            } else {
                self.resetSponsorBlockSegments()
            }
        }
    }
    nonisolated static func shouldWaitForFirstFrameForDetailMetadata(
        autoplayEnabled: Bool, shouldPreferConservativePlayback: Bool
    ) -> Bool {
        autoplayEnabled && shouldPreferConservativePlayback
    }
    func prefetchSeedUploaderAvatarIfNeeded() {
        guard !isPlaybackInvalidatedForNavigation,
            let rawFace = detail.owner?.face?.normalizedBiliURL(), !rawFace.isEmpty,
            prefetchedSeedAvatarURLString != rawFace
        else { return }
        prefetchedSeedAvatarURLString = rawFace
        let resolved = AvatarRemoteImageURLCache.resolve(
            urlString: rawFace, pixelSize: VideoDetailActionStrip.Metrics.avatarPixelSize)
        guard let url = resolved.thumbnailURL ?? resolved.sourceURL else { return }
        let source = RemoteImageSource(url: url, fallbackURL: resolved.sourceURL)
        Task(priority: .userInitiated) {
            await RemoteImageCache.shared.prefetch(
                [source],
                targetPixelSize: VideoDetailActionStrip.Metrics.avatarPixelSize,
                maximumConcurrentLoads: 1)
        }
    }
    func beginInitialLoadIfNeeded() {
        guard !isPlaybackInvalidatedForNavigation, !hasStartedInitialLoad else { return }
        hasStartedInitialLoad = true
        if playbackOptions.explicitOfflineRetainedRoute==nil {prefetchSeedUploaderAvatarIfNeeded()}
        initialLoadTask?.cancel()
        if #available(iOS 26.0, *) {
            initialLoadTask = Task.immediate(priority: .userInitiated) { @MainActor [weak self] in
                await self?.load()
            }
        } else {
            initialLoadTask = Task(priority: .userInitiated) { @MainActor [weak self] in
                await self?.load()
            }
        }
    }
    func load() async {
        guard !isPlaybackInvalidatedForNavigation else { return }
        if let offlineCID=playbackOptions.explicitOfflineCID {
            guard !isPlaybackTerminatedForNavigation else{return}
            if state == .loaded, stablePlayerViewModel != nil,selectedPlayVariant?.videoURL?.isFileURL==true {return}
            // A missing retained owner is not an instruction to create a new
            // player. The explicit Retry/Download action may reopen local files.
            if playbackOptions.explicitOfflineRetainedRoute != nil {
                state = .failed("本地小窗会话已失效，请重新打开下载文件。")
                playURLState = .failed("本地小窗会话已失效，请重新打开下载文件。")
                return
            }
            if !hasStartedInitialLoad {hasStartedInitialLoad=true;initialLoadExecutionCount += 1}
            loadExplicitOfflinePlayback(cid:selectedCID ?? offlineCID)
            return
        }
        if let reference=macReferenceReceipt {
            loadMacReferenceInitial(reference)
            return
        }
        if !isMacReferenceRoute,MacReferencePlaybackMode.isEnabled {
            didEnterMacReferenceRoute=true
            do{activeMacReferencePending=try api.macReferenceCoordinator.beginCard(video:detail)}
            catch{state = .failed("Mac 参考后端：\(error.localizedDescription)");return}
        }
        if let pending=activeMacReferencePending ?? (!supersededInitialReferenceReceipt ? playbackOptions.macReferencePending:nil) {
            guard !isInitialLoadInFlight,referenceContentSwitchTask==nil else{return}
            didEnterMacReferenceRoute=true;supersededInitialReferenceReceipt=true
            isInitialLoadInFlight=true;state = .loading
            defer{isInitialLoadInFlight=false}
            do{
                let reference=try await pending.resolve()
                let pendingResolvedAt=CACurrentMediaTime()
                try Task.checkCancellation()
                guard !isPlaybackInvalidatedForNavigation,pending.matches(reference),reference.isCurrent() else{
                    reference.retire();return
                }
                // Never let a seed CID become authority. The actual common
                // Catalog's /view-verified part is the only plan CID.
                detail=reference.video;selectedCID=reference.cid
                loadMacReferenceInitial(reference,pendingResolvedAt:pendingResolvedAt)
                activeMacReferencePending=nil
            }catch{
                if !isPlaybackInvalidatedForNavigation,!Task.isCancelled {
                    recordReferencePendingFailure(error,pending:pending)
                    if activeMacReferencePending===pending{activeMacReferencePending=nil}
                }
            }
            return
        }
        // A failed/consumed reference route cannot fall through to the old
        // separate mobile pipeline on a later SwiftUI mount.
        if isMacReferenceRoute{return}
        prefetchSeedUploaderAvatarIfNeeded()
        if isInitialLoadInFlight { return }
        if playbackOptions.recordsPlaybackHistory { libraryStore.recordSessionWatchedVideo(bvid: detail.bvid) }
        discardTerminatedStablePlayerIfNeeded()
        if state == .loading { return }
        if state == .loaded {
            await resumeLoadedDetailIfNeeded()
            return
        }
        hasStartedInitialLoad = true
        isInitialLoadInFlight = true
        initialLoadExecutionCount += 1
        defer { isInitialLoadInFlight = false }
        if detailLoadStartTime == nil {
            detailLoadStartTime = CACurrentMediaTime()
            detailLoadElapsedMilliseconds = nil
        }
        didRecordDetailLoadedEvent = false
        PlayerMetricsLog.record(.detailLoadStart, metricsID: detail.bvid, title: detail.title)
        schedulePgcPlaybackSigningKeyWarmup()
        if commentTarget != nil {
            beginInitialCommentsLoadIfNeeded(waitForPlaybackStart: true)
        }
        if activateCurrentDetailForFastStart(source: "seed") {
            await startPlaybackAfterFastStartActivation()
            return
        }
        if hydrateDetailFromOfflineManifestIfAvailable() {
            if activateCurrentDetailForFastStart(source: "offline") {
                await startPlaybackAfterFastStartActivation()
                return
            }
        }
        if playbackOptions.usesStartupCaches,
            SharedColdForegroundDemandAdmission.allows(bvid:detail.bvid,
                seedCID:detail.cid ?? detail.pages?.first?.cid,selectedCID:selectedCID,isPGC:detail.isPGCEpisode),
            currentMobileAuthoritativeDemandScope() != nil {
            // Root demand may have primed /view or a real pre-click prediction
            // may already exist. Keep those broker owners and cache lookups;
            // do not start a second detail-to-speculative-PlayURL chain here.
            trackBackgroundTask(Task(priority:.userInitiated){[weak self] in
                await self?.prioritizeCurrentPlaybackForStartup()
            })
        } else {
            scheduleDetailAndPlaybackPreloadIfMissingCID(priority: .userInitiated)
        }
        if playbackOptions.usesStartupCaches, !detail.isPGCEpisode,
            let cached = await VideoPreloadCenter.shared.cachedDetail(for: detail.bvid)
        {
            detail = detail.mergingFilledValues(from: cached)
            hasResolvedDetailMetadata = true
            syncCommentsRenderStore()
            selectedCID = selectedCID ?? cached.pages?.first?.cid ?? cached.cid
            if activateCurrentDetailForFastStart(source: "cache") {
                await startPlaybackAfterFastStartActivation()
                return
            }
        }
        await loadFullDetailAndMetadata(priority: .userInitiated)
    }
    private func loadMacReferenceInitial(_ reference:MobileMacReferencePlaybackReceipt,
        shouldResumePlayback:Bool?=nil,playbackRate:BiliPlaybackRate?=nil,referenceStandby:PortraitFeedStandbyEntry?=nil,
        pendingResolvedAt:Double?=nil) {
        var standbyHandled=false
        defer{if !standbyHandled{referenceStandby?.playerViewModel.stop(reason:.replacedByAnotherPlayer)}}
        guard !isPlaybackInvalidatedForNavigation else{return}
        if activeMacReferencePlan != nil {return}
        guard let cid=selectedCID,let plan=reference.take(bvid:detail.bvid,cid:cid),
              let manifest=plan.manualManifest,manifest.bvid==detail.bvid,manifest.cid==cid else{
            state = .failed("Mac 参考后端请求已失效")
            return
        }
        failedMacReferencePending=nil
        referenceFailureRequiresReopen=false
        hasStartedInitialLoad=true
        initialLoadExecutionCount += 1
        hasResolvedDetailMetadata=true
        didEnterMacReferenceRoute=true
        activeMacReferenceReceipt=reference
        activeMacReferencePlan=plan
        currentPlayURLData=manifest.data
        currentPlayURLContextScope=currentPlaybackSourceContextScope()
        playVariants=[plan.variant]
        selectedPlayVariant=plan.variant
        lastPlayURLSource="macReferenceShared"
        detailLoadElapsedMilliseconds=reference.trace.detailsWorkMs.rounded().isFinite ? Int(reference.trace.detailsWorkMs.rounded()):nil
        playURLElapsedMilliseconds=reference.trace.playURLWorkMs.rounded().isFinite ? Int(reference.trace.playURLWorkMs.rounded()):nil
        state = .loaded
        playURLState = .loaded
        if let intent=startupTapIntent,StartupTapMeasurementLedger.shared.bind(intent,bvid:detail.bvid,cid:cid) {
            StartupTapMeasurementLedger.shared.recordAPIReady(intent,bvid:detail.bvid,cid:cid,
                cacheDisposition:reference.trace.cacheDisposition,playURLSource:"macReferenceShared",at:reference.trace.readyAt)
            StartupTapMeasurementLedger.shared.evidence(intent,values:[
                "backend":"macReferenceShared","referenceOwner":reference.id.uuidString,
                "referenceDriverEnteredMs":StartupTapMeasurementLedger.formatTraceOffset(reference.driverEnteredAt,since:intent.at),
                "referenceSearchReturnedMs":StartupTapMeasurementLedger.formatTraceOffset(reference.searchReturnedAt,since:intent.at),
                "referenceStreamRequestedMs":StartupTapMeasurementLedger.formatTraceOffset(reference.streamRequestedAt,since:intent.at),
                "offMainPreReturnMs":StartupTapMeasurementLedger.formatTraceOffset(reference.offMainPreReturnAt,since:intent.at),
                "mainResumedAfterOffMainMs":StartupTapMeasurementLedger.formatTraceOffset(reference.mainResumedAfterOffMainAt,since:intent.at),
                "pendingResolvedMs":StartupTapMeasurementLedger.formatTraceOffset(pendingResolvedAt,since:intent.at),
                "referenceProducer":String(reference.trace.producerOrder),"referenceOrigin":reference.trace.origin.rawValue,
                "requestedQuality":String(reference.trace.requestedQuality),"selectedQuality":String(reference.trace.selectedQuality),
                "networkEpoch":String(reference.trace.networkEpoch),"referenceJoinBudgetNs":String(reference.trace.joinBudgetNanoseconds),
                "detailWorkMs":String(format:"%.1f",reference.trace.detailsWorkMs),
                "playURLWorkMs":String(format:"%.1f",reference.trace.playURLWorkMs)
            ])
            StartupTapMeasurementLedger.shared.recordPlayURLTrace(intent,bvid:detail.bvid,cid:cid,
                values:DesktopCatalog.startupNetworkEvidence(clock:reference.trace.networkClock,
                    wbiWindowScope:reference.trace.wbiWindowScope,tapAt:intent.at,cache:reference.trace.cacheDisposition))
        }
        PlayerMetricsLog.record(.manifestStage,metricsID:detail.bvid,message:
            "backend=macReferenceShared phase=planAssigned owner=\(reference.id.uuidString) producer=\(reference.trace.producerOrder) cid=\(cid) q=\(plan.variant.quality) cache=\(reference.trace.cacheDisposition)")
        reference.commitAssignedPlan()
        // No old detail/PlayURL/preload/history orchestration. Shared plan
        // is handed directly to the platform's MPV surface adapter.
        if let catalog=reference.catalogIfCurrent {
            let historyDefaults=libraryStore.sharedMacReferenceCatalogAuthority().defaults
            reference.historyCoordinator.prepare(movie:reference.movie,cid:cid,details:reference.details,
                plan:plan,catalog:catalog,mediaID:reference.id,
                localElapsed:{MacLocalHistory(catalog:catalog,defaults:historyDefaults).entries.first(where:{$0.id==reference.movie.bvid && $0.cid==cid})?.elapsed},
                ownerCurrent:{[weak self,weak reference] in
                    guard let self,let reference else{return false}
                    return !self.isPlaybackInvalidatedForNavigation && self.macReferenceReceipt===reference && reference.isCurrentScope()
                },
                nativeSubmitted:{[weak reference] in reference?.initialHistorySourceCommitted ?? true},
                applyInitial:{[weak reference] target in reference?.setAutomaticInitialResumeTarget(target)})
        }
        // For MPV, delay freezing `initialHistorySourceCommitted` until `loadMedia`
        // submission so cloud `/x/v2/history` arriving during `prepareInit` +
        // `relayPreflight` is adopted natively as `start=` with zero late jump.
        // AVPlayer (including portrait standby promotion) commits immediately here.
        let resume:Double
        if reference.enginePreference == .mpv {
            resume=reference.pendingInitialResumeTarget()
        } else {
            resume=reference.commitInitialResumeTarget()
        }
        let wantsPlayback=shouldResumePlayback ?? reference.initialWantsPlayback
        isAwaitingInitialManualPlayback = !wantsPlayback
        let rate=playbackRate ?? BiliPlaybackRate(rawValue:libraryStore.defaultPlaybackRate) ?? .x10
        let didInstallStandby:Bool
        if let referenceStandby,resume==0 {
            didInstallStandby=installReferencePortraitStandby(referenceStandby,reference:reference,plan:plan,
                wantsPlayback:wantsPlayback,rate:rate)
        }else{didInstallStandby=false}
        standbyHandled=true
        if !didInstallStandby {
            referenceStandby?.playerViewModel.stop(reason:.replacedByAnotherPlayer)
            updateStablePlayerViewModelIfNeeded(resumeTimeOverride:resume,shouldResumePlayback:wantsPlayback,
                playbackRateOverride:rate)
        }
        scheduleMacReferenceRenditionOptions(plan,receipt:reference)
        scheduleReferenceDetailSidecars(reference,wantsPlayback:wantsPlayback)
    }
    /// The shared startup owner already supplied authoritative detail and signed
    /// plan. Only platform UI metadata is released here; no separate /view,
    /// PlayURL, speculative media or legacy playback owner is created.
    private func scheduleReferenceDetailSidecars(_ reference:MobileMacReferencePlaybackReceipt,wantsPlayback:Bool) {
        referenceStartupSidecarGate.begin(reference.id)
        trackBackgroundTask(Task(priority:.utility){[weak self,weak reference] in
            guard let self,let reference else{return}
            if wantsPlayback {
                // Native first-frame/failure is the platform's presentation
                // release; share Mac's bounded starvation deadline.
                let release=await self.waitForPlaybackStartupReleaseBounded(acceptsFailure:true,
                    timeoutNanoseconds:MacStartupSidecarGate.deadlineNanoseconds)
                if release == .firstFrame {
                    try? await Task.sleep(nanoseconds:150_000_000)
                }
            }
            guard !Task.isCancelled,!self.isPlaybackInvalidatedForNavigation,
                  self.macReferenceReceipt===reference,reference.isCurrentScope(),
                  self.referenceStartupSidecarGate.release(reference.id) else{return}
            self.scheduleRelatedLoadAfterPlaybackStartIfNeeded(referenceGateReleased:true)
            self.scheduleUploaderAndInteractionLoadIfNeeded(referenceGateReleased:true)
            self.beginInitialCommentsLoadIfNeeded(waitForPlaybackStart:false)
        })
    }
    /// User-selected part/episode and automatic/related advance share the
    /// same Catalog entry as Mac. UI resets and native teardown are adapters;
    /// no legacy detail fetch, PlayURL request, or preload owner is created.
    func switchMacReferenceContent(to target:VideoItem,preferredCID:Int?,referenceStandby:PortraitFeedStandbyEntry?=nil) {
        guard isMacReferenceRoute,!isPlaybackInvalidatedForNavigation,!isPlaybackTerminatedForNavigation else{
            referenceStandby?.playerViewModel.stop(reason:.replacedByAnotherPlayer);return
        }
        let inFlightReferencePending = activeMacReferencePending
            ?? (!supersededInitialReferenceReceipt ? playbackOptions.macReferencePending : nil)
        let previousWantsPlayback: Bool
        if pendingAutomaticPlaybackIntent != nil || pendingVideoListenPlaybackIntent != nil
            || stablePlayerViewModel != nil
        {
            previousWantsPlayback = currentPlaybackIntent()
        } else if let inheritedWantsPlayback = inFlightReferencePending?.initialWantsPlayback
            ?? failedMacReferencePending?.initialWantsPlayback
            ?? macReferenceReceipt?.initialWantsPlayback
        {
            previousWantsPlayback = inheritedWantsPlayback
        } else {
            previousWantsPlayback = currentPlaybackIntent()
        }
        let decision=SharedPlaybackEntryDecision.resolve(
            requestedEntry:target.isPGCEpisode || target.prefersPGCPlaceholder ? .manualPage:nil,
            explicitResume:false,preferredCID:preferredCID,previousBVID:detail.bvid,nextBVID:target.bvid,
            previousWantsPlayback:previousWantsPlayback,autoplay:libraryStore.videoDetailAutoplayEnabled,
            playbackIntentOverride:pendingAutomaticPlaybackIntent)
        let defaultRate=BiliPlaybackRate(rawValue:libraryStore.defaultPlaybackRate) ?? .x10
        let rate=decision.retainsRate ? (stablePlayerViewModel?.playbackRate ?? defaultRate):defaultRate
        saveCurrentPlaybackProgressBeforeContentSwitch()
        clearPendingReferencePortraitStandby()
        let pending:MobileMacReferencePending
        do {
            pending=try preferredCID.map{try api.macReferenceCoordinator.beginPart(video:target,cid:$0,entryDecision:decision)}
                ?? api.macReferenceCoordinator.beginCard(video:target,entryDecision:decision)
        }catch{
            referenceStandby?.playerViewModel.stop(reason:.replacedByAnotherPlayer)
            transientFeedbackToast=VideoDetailTransientToast(message:"Mac 参考后端：\(error.localizedDescription)")
            return
        }
        referenceContentSwitchTask?.cancel()
        activeMacReferencePending?.retire()
        activeMacReferencePending=pending
        failedMacReferencePending=nil;referenceFailureRequiresReopen=false
        pendingPageSwitchPlaybackIntent=nil
        pendingReferencePortraitStandby=referenceStandby
        pendingReferencePortraitStandbyOwnerID=referenceStandby == nil ? nil:pending.id
        didEnterMacReferenceRoute=true;supersededInitialReferenceReceipt=true
        activeMacReferenceReceipt=nil;activeMacReferencePlan=nil
        cancelBackgroundTasks()
        resetPlaybackStateForSelectedPage()
        resetInlineStateForContentSwitch()
        detail=target;selectedCID=preferredCID ?? target.cid
        hasResolvedDetailMetadata=false
        state = .loading;playURLState = .loading
        observePendingReferencePortraitStandbyScope()
        let wantsPlayback=pending.initialWantsPlayback
        referenceContentSwitchTask=Task(priority:.userInitiated){[weak self] in
            var deliveredStandby=false
            defer{if !deliveredStandby{referenceStandby?.playerViewModel.stop(reason:.replacedByAnotherPlayer)}}
            guard let self else{return}
            defer{
                if self.pendingReferencePortraitStandbyOwnerID==pending.id {
                    self.clearPendingReferencePortraitStandby(stopsPending:!deliveredStandby)
                }
                if self.activeMacReferencePending===pending {
                    self.activeMacReferencePending=nil;self.referenceContentSwitchTask=nil
                }
            }
            do{
                let reference=try await pending.resolve()
                try Task.checkCancellation()
                guard self.activeMacReferencePending===pending,!self.isPlaybackInvalidatedForNavigation,
                      pending.matches(reference),reference.isCurrent() else{reference.retire();return}
                self.detail=reference.video;self.selectedCID=reference.cid
                if wantsPlayback {
                    let ledger=StartupTapMeasurementLedger.shared
                    let intent=ledger.beginConfirmedAdmissionOnly(bvid:reference.video.bvid,cid:reference.cid,
                        at:pending.confirmedAt,ownerID:self.startupDiagnosticsOwnerID)
                    self.startupTapIntent=intent;self.activeDiagnosticsTapID=intent?.id
                    if let intent{
                        ledger.recordConfirmedAdmission(bvid:reference.video.bvid,cid:reference.cid,at:pending.confirmedAt,
                            ownerID:self.startupDiagnosticsOwnerID,expectedTapID:intent.id)
                    }
                }
                deliveredStandby=true
                self.loadMacReferenceInitial(reference,shouldResumePlayback:wantsPlayback,playbackRate:rate,referenceStandby:referenceStandby)
            }catch{
                guard self.activeMacReferencePending===pending,!Task.isCancelled,!self.isPlaybackInvalidatedForNavigation else{return}
                self.recordReferencePendingFailure(error,pending:pending)
            }
        }
    }

    private func recordReferencePendingFailure(_ error:Error,pending:MobileMacReferencePending) {
        failedMacReferencePending=pending
        switch error {
        case CatalogError.rejected,CatalogError.unsupported: referenceFailureRequiresReopen=true
        default: referenceFailureRequiresReopen=false
        }
        let message="Mac 参考后端：\(error.localizedDescription)"+(referenceFailureRequiresReopen ? "，请返回后重新打开":"")
        state = .failed(message);playURLState = .failed(message)
    }

    /// Explicit retry and a returned evicted route use the very same shared
    /// Catalog transaction as Mac, with a fresh owner and exact known part.
    /// No failed single-take receipt or separate old mobile request survives.
    func reloadMacReferencePlayback(entry:PlaybackLoadEntryIntent = .recovery,target:Double?=nil,
        wantsPlaybackOverride:Bool?=nil,rateOverride:BiliPlaybackRate?=nil) async {
        guard isMacReferenceRoute,!isPlaybackInvalidatedForNavigation,!isPlaybackTerminatedForNavigation,
              !isInitialLoadInFlight,referenceContentSwitchTask==nil,isRouteVisibleForPlaybackReturn?() != false,
              referenceRetryAllowed || entry == .evictedReturn,entry == .recovery || entry == .evictedReturn else{return}
        let video=detail,cid=selectedCID ?? failedMacReferencePending?.requestedCID ?? detail.cid
        let previousWants=stablePlayerViewModel?.wantsAutoplay ?? failedMacReferencePending?.initialWantsPlayback
            ?? activeMacReferenceReceipt?.initialWantsPlayback ?? currentPlaybackIntent()
        let decision=SharedPlaybackEntryDecision.resolve(requestedEntry:entry,explicitResume:target != nil,
            preferredCID:cid,previousBVID:video.bvid,nextBVID:video.bvid,previousWantsPlayback:previousWants,
            autoplay:libraryStore.videoDetailAutoplayEnabled,playbackIntentOverride:wantsPlaybackOverride)
        let defaultRate=BiliPlaybackRate(rawValue:libraryStore.defaultPlaybackRate) ?? .x10
        let rate=rateOverride ?? (decision.retainsRate ? stablePlayerViewModel?.playbackRate ?? defaultRate:defaultRate)
        let failed=failedMacReferencePending
        saveCurrentPlaybackProgressBeforeContentSwitch()
        // Initiate exact old native close before a recovery/evicted request;
        // its actual engine shutdown drain remains in the native adapter.
        activeMacReferencePending?.retire()
        activeMacReferenceReceipt?.retire()
        activeMacReferencePending=nil;activeMacReferenceReceipt=nil;activeMacReferencePlan=nil
        didEnterMacReferenceRoute=true;supersededInitialReferenceReceipt=true
        cancelBackgroundTasks();resetPlaybackStateForSelectedPage()
        failedMacReferencePending=nil;referenceFailureRequiresReopen=false
        state = .loading;playURLState = .loading
        let pending:MobileMacReferencePending
        do {
            if let failed,entry == .recovery {
                pending=try failed.readmitAfterFailure(decision:decision,target:target)
            }else{
                pending=try api.macReferenceCoordinator.beginReload(video:video,cid:cid,decision:decision,target:target)
            }
        }catch{
            if let failed{recordReferencePendingFailure(error,pending:failed)}
            else{state = .failed(error.localizedDescription);playURLState = .failed(error.localizedDescription)}
            return
        }
        activeMacReferencePending=pending;isInitialLoadInFlight=true
        defer {
            isInitialLoadInFlight=false
            if activeMacReferencePending===pending{activeMacReferencePending=nil}
        }
        do{
            let receipt=try await pending.resolve()
            try Task.checkCancellation()
            guard activeMacReferencePending===pending,!isPlaybackInvalidatedForNavigation,
                  !isPlaybackTerminatedForNavigation,pending.matches(receipt),receipt.isCurrent() else{receipt.retire();return}
            detail=receipt.video;selectedCID=receipt.cid
            // Mac's explicit recovery isn't a new cold sample. A valid evicted
            // return records an admission/resume in its own real cohort.
            if entry != .recovery,decision.wantsPlayback {
                let ledger=StartupTapMeasurementLedger.shared
                let intent=ledger.beginConfirmedAdmissionOnly(bvid:receipt.video.bvid,cid:receipt.cid,
                    at:pending.confirmedAt,ownerID:startupDiagnosticsOwnerID)
                startupTapIntent=intent;activeDiagnosticsTapID=intent?.id
            }
            loadMacReferenceInitial(receipt,shouldResumePlayback:decision.wantsPlayback,playbackRate:rate)
        }catch{
            guard activeMacReferencePending===pending,!Task.isCancelled,!isPlaybackInvalidatedForNavigation else{return}
            recordReferencePendingFailure(error,pending:pending)
        }
    }

    private func resumeLoadedDetailIfNeeded() async {
        guard !isPlaybackInvalidatedForNavigation else { return }
        beginCloudHistoryResumeFetchIfNeeded()
        scheduleDanmakuLoadIfNeeded()
        scheduleRelatedLoadIfNeeded()
        scheduleUploaderAndInteractionLoadIfNeeded()
        beginInitialCommentsLoadIfNeeded(waitForPlaybackStart: false)
        if !hasResolvedDetailMetadata { scheduleFullDetailLoadIfNeeded(priority: .utility, waitsForFirstFrame: false) }
        guard stablePlayerViewModel == nil else { return }
        if hasEvictedNavigationPage, currentEvictedNavigationIntent == nil, !playURLState.isLoading {
            // Even an offline selection must be resolved for the current page/account.
            currentPlayURLData = nil
            clearVideoListenAudioVariants()
            selectedPlayVariant = nil
            playVariants = []
            playURLState = .idle
        }
        if selectedPlayVariant?.isPlayable == true {
            guard !isPlaybackInvalidatedForNavigation else { return }
            let navigationReturn = consumePendingNavigationReturnState()
            updateStablePlayerViewModelIfNeeded(
                resumeTimeOverride: navigationReturn.resumeTime,
                shouldResumePlayback: navigationReturn.shouldResumePlayback,
                playbackRateOverride: navigationReturn.playbackRate)
        } else if hasEvictedNavigationPage, !playURLState.isLoading {
            // The original part is already selected; do not apply a cloud-history CID redirect.
            await loadPlayURL(entryIntent: .evictedReturn)
        } else {
            await loadPlayURLIfNeeded()
        }
    }
    private func startPlaybackAfterFastStartActivation() async {
        beginCloudHistoryResumeFetchIfNeeded()
        Task(priority: .userInitiated) { @MainActor [weak self] in
            await self?.prioritizeCurrentPlaybackForStartup()
        }
        scheduleUploaderAndInteractionLoadIfNeeded()
        let waitsForFirstFrame = Self.shouldWaitForFirstFrameForDetailMetadata(
            autoplayEnabled: libraryStore.videoDetailAutoplayEnabled,
            shouldPreferConservativePlayback: PlaybackEnvironment.current.shouldPreferConservativePlayback)
        scheduleFullDetailLoadIfNeeded(priority: .utility, waitsForFirstFrame: waitsForFirstFrame)
        beginInitialCommentsLoadIfNeeded(waitForPlaybackStart: true)
        await loadPlayURLIfNeeded()
    }
    @discardableResult func activateCurrentDetailForFastStart(source: String) -> Bool {
        guard !isPlaybackInvalidatedForNavigation else { return false }
        selectedCID = selectedCID ?? detail.pages?.first?.cid ?? detail.cid
        guard !detail.bvid.isEmpty, selectedCID != nil,
            !detail.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return false }
        state = .loaded
        detailLoadElapsedMilliseconds = elapsedMilliseconds(since: detailLoadStartTime) ?? 0
        recordDetailLoadedIfNeeded(source: source)
        scheduleRelatedLoadAfterPlaybackStartIfNeeded()
        return true
    }
    func recordDetailLoadedIfNeeded(source: String) {
        guard !didRecordDetailLoadedEvent else { return }
        didRecordDetailLoadedEvent = true
        if source != "offline", !isPlaybackInvalidatedForNavigation, let intent = startupTapIntent,
           StartupTapMeasurementLedger.shared.matches(intent, bvid: detail.bvid, cid: selectedCID)
        {
            StartupTapMeasurementLedger.shared.recordDetailReady(
                intent,
                bvid: detail.bvid,
                cid: nil,
                at: CACurrentMediaTime())
        }
        PlayerMetricsLog.record(.detailLoaded, metricsID: detail.bvid, title: detail.title, message: source)
    }
    var detailLoadIdentity: VideoDetailLoadIdentity {
        if detail.isPGCEpisode, detail.cid == nil, let episodeID = detail.pgcEpisodeID, episodeID > 0 {
            return .pgcEpisode(episodeID: episodeID, seasonID: detail.pgcSeasonID)
        }
        if detail.bvid.hasPrefix("av"), let aid = detail.aid, aid > 0 { return .aid(aid) }
        if !detail.bvid.isEmpty { return .bvid(detail.bvid) }
        if let aid = detail.aid, aid > 0 { return .aid(aid) }
        return .bvid(detail.bvid)
    }
    func fetchFullDetail(identity: VideoDetailLoadIdentity, priority: TaskPriority) async throws -> VideoItem {
        switch identity {
        case .bvid(let bvid):
            if !playbackOptions.usesStartupCaches {
                return try await api.fetchVideoDetail(bvid: bvid, bypassesCache: true)
            }
            return try await VideoPreloadCenter.shared.detail(for: bvid, api: api, priority: priority)
        case .aid(let aid): return try await api.fetchVideoDetail(aid: aid)
        case .pgcEpisode(let episodeID, let seasonID):
            var season = try await api.fetchPgcSeasonInfo(
                seasonID: seasonID, epID: episodeID,
                priority: priority == .userInitiated ? URLSessionTask.highPriority : URLSessionTask.defaultPriority)
            try Task.checkCancellation()
            if let seasonID { season = season.withFallbackSeasonID(seasonID) }
            let route = PgcSeasonRoute(episodeID: episodeID, seasonID: seasonID, title: detail.title, cover: detail.pic)
            guard let video = route.playbackEpisode(in: season)?.videoItem(in: season) else {
                throw PgcEpisodePlaybackError.unavailable
            }
            return video
        }
    }
    func isCurrentDetailLoadIdentity(_ identity: VideoDetailLoadIdentity) -> Bool { detailLoadIdentity == identity }
    func scheduleFullDetailLoadIfNeeded(priority: TaskPriority = .utility, waitsForFirstFrame: Bool = false) {
        guard !detail.isPGCEpisode, !isPlaybackInvalidatedForNavigation, detailLoadingTask == nil else { return }
        let token = UUID()
        detailLoadingToken = token
        detailLoadingTask = Task(priority: priority) { [weak self] in
            guard let self else { return }
            defer {
                if self.detailLoadingToken == token {
                    self.detailLoadingTask = nil
                    self.detailLoadingToken = nil
                }
            }
            if waitsForFirstFrame {
                guard await self.waitForPlaybackStartupRelease(acceptsFailure: true) != nil, !Task.isCancelled,
                    !self.isPlaybackInvalidatedForNavigation
                else { return }
            }
            await self.loadFullDetailAndMetadata(priority: priority)
        }
    }
    func loadFullDetailAndMetadata(priority: TaskPriority = .userInitiated) async {
        guard !isPlaybackInvalidatedForNavigation else { return }
        let detailIdentity = detailLoadIdentity
        let coldDemandScope:MobileAuthoritativeDemandScope? = isInitialLoadInFlight && priority == .userInitiated
            && SharedColdForegroundDemandAdmission.allows(bvid:detail.bvid,
                seedCID:detail.cid ?? detail.pages?.first?.cid,selectedCID:selectedCID,isPGC:detail.isPGCEpisode)
            ? currentMobileAuthoritativeDemandScope():nil
        let signpostState = PlayerMetricsLog.beginSignpostedInterval(
            "VideoDetailDetailLoad",
            message: "\(detailIdentity.metricsMessage) priority=\(String(describing: priority))")
        var signpostMessage = "\(detailIdentity.metricsMessage) loading"
        defer {
            PlayerMetricsLog.endSignpostedInterval("VideoDetailDetailLoad", signpostState, message: signpostMessage)
        }
        let isCurrentDetailTask = detailLoadingTask != nil
        if state != .loaded {
            state = .loading
            if detailLoadStartTime == nil {
                detailLoadStartTime = CACurrentMediaTime()
                detailLoadElapsedMilliseconds = nil
            }
        }
        do {
            let fullDetail = try await PlayerMetricsLog.withSignpostedInterval(
                "VideoDetailDetailFetch",
                message: "\(detailIdentity.metricsMessage) priority=\(String(describing: priority))"
            ) { try await fetchFullDetail(identity: detailIdentity, priority: priority) }
            guard !Task.isCancelled, !isPlaybackInvalidatedForNavigation else {
                signpostMessage = "\(detailIdentity.metricsMessage) cancelled"
                return
            }
            guard isCurrentDetailLoadIdentity(detailIdentity) else {
                signpostMessage = "\(detailIdentity.metricsMessage) stale"
                return
            }
            let wasPGCEpisode = detail.isPGCEpisode
            detail = detail.mergingFilledValues(from: fullDetail)
            if detail.isPGCEpisode {
                libraryStore.recordPGCIdentity(
                    bvid: detail.bvid, seasonID: detail.pgcSeasonID, episodeID: detail.pgcEpisodeID)
            }
            if !wasPGCEpisode && detail.isPGCEpisode {
                cancelRelatedLoadingTask()
                cancelRelatedRefreshTask()
                related = []
                relatedState = .idle
                lastRelatedLoadTimedOut = false
                if case .failed = playURLState {
                    await api.clearCachedPlayURLFailures(bvid: detail.bvid)
                    playURLState = .idle
                }
            }
            hasResolvedDetailMetadata = true
            syncCommentsRenderStore()
            selectedCID = selectedCID ?? fullDetail.pages?.first?.cid ?? fullDetail.cid
            if !activateCurrentDetailForFastStart(source: "network") {
                state = .loaded
                detailLoadElapsedMilliseconds = elapsedMilliseconds(since: detailLoadStartTime) ?? 0
                recordDetailLoadedIfNeeded(source: "network")
                scheduleRelatedLoadIfNeeded()
            }
            let sharedDemand:MobileAuthoritativeDemandOwner?
            if let captured=coldDemandScope,captured==currentMobileAuthoritativeDemandScope(),
                case .bvid(let bvid)=detailIdentity,!detail.isPGCEpisode,
                let candidate=MobileAuthoritativeDemandOwner(bvid:bvid,authoritativeBVID:fullDetail.bvid,
                    defaultCID:fullDetail.cid,selectedCID:selectedCID,pages:fullDetail.pages,scope:captured),
                candidate.identity.page==selectedPageNumber {
                sharedDemand=candidate
            } else {sharedDemand=nil}
            beginCloudHistoryResumeFetchIfNeeded()
            schedulePlayURLLoadIfNeeded(authoritativeDemand:sharedDemand)
            scheduleUploaderAndInteractionLoadIfNeeded()
            beginInitialCommentsLoadIfNeeded(waitForPlaybackStart: true)
            if isCurrentDetailTask { detailLoadingTask = nil }
            signpostMessage = "bvid=\(detail.bvid) loaded"
        } catch {
            if Task.isCancelled {
                signpostMessage = "\(detailIdentity.metricsMessage) cancelled"
                return
            }
            if isPlaybackInvalidatedForNavigation {
                signpostMessage = "\(detailIdentity.metricsMessage) invalidated"
                return
            }
            guard isCurrentDetailLoadIdentity(detailIdentity) else {
                signpostMessage = "\(detailIdentity.metricsMessage) stale"
                return
            }
            if isCurrentDetailTask { detailLoadingTask = nil }
            detailLoadElapsedMilliseconds = elapsedMilliseconds(since: detailLoadStartTime)
            if state != .loaded, hydrateDetailFromOfflineManifestIfAvailable() {
                state = .loaded
                detailLoadElapsedMilliseconds = elapsedMilliseconds(since: detailLoadStartTime) ?? 0
                recordDetailLoadedIfNeeded(source: "offline")
                schedulePlayURLLoadIfNeeded()
                signpostMessage = "bvid=\(detail.bvid) offline-fallback"
                return
            }
            if state != .loaded { state = .failed(error.localizedDescription) }
            hasResolvedDetailMetadata = true
            signpostMessage = "\(detailIdentity.metricsMessage) failed \(error.localizedDescription)"
        }
    }
    @discardableResult func hydrateDetailFromOfflineManifestIfAvailable() -> Bool {
        let store = OfflineVideoCacheStore.shared
        let candidateCID = selectedCID ?? detail.cid ?? 0
        guard let offlineEntry = store.completedEntry(bvid: detail.bvid, cid: candidateCID)
            ?? store.completedEntry(for: detail.bvid)
        else { return false }
        let coverURL = store.localCoverURL(for: offlineEntry)
        let siblings = store.siblingPages(for: offlineEntry.bvid)
        let hydrated = offlineEntry.toVideoItem(
            coverFileURL: coverURL,
            siblingPages: siblings.isEmpty ? nil : siblings)
        detail = detail.mergingFilledValues(from: hydrated)
        selectedCID = selectedCID ?? offlineEntry.cid
        hasResolvedDetailMetadata = true
        syncCommentsRenderStore()
        return true
    }
    func isCurrentVideoContext(aid: Int? = nil, bvid: String? = nil, ownerMID: Int? = nil) -> Bool {
        guard !Task.isCancelled, !isPlaybackInvalidatedForNavigation else { return false }
        if let aid, detail.aid != aid { return false }
        if let bvid, detail.bvid != bvid { return false }
        if let ownerMID, detail.owner?.mid != ownerMID { return false }
        return true
    }
    func isCurrentPlaybackContext(bvid: String? = nil, cid: Int? = nil, page: Int? = nil) -> Bool {
        guard isCurrentVideoContext(bvid: bvid) else { return false }
        if let cid, selectedCID != cid { return false }
        if let page, selectedPageNumber != page { return false }
        return true
    }
    func trackBackgroundTask(_ task: Task<Void, Never>) {
        let id = UUID()
        backgroundTasks[id] = task
        Task(priority: .utility) { [weak self, task] in
            _ = await task.value
            await MainActor.run { if let self, self.backgroundTasks[id] != nil { self.backgroundTasks[id] = nil } }
        }
    }
    func clearPageLoadingTaskIfCurrent(_ token: UUID) {
        guard pageLoadingToken == token else { return }
        pageLoadingTask = nil
        pageLoadingToken = nil
    }
    func clearCommentsLoadingTaskIfCurrent(_ token: UUID) {
        guard commentsLoadingToken == token else { return }
        commentsLoadingTask = nil
        commentsLoadingToken = nil
        commentListState.activeLoad = nil
        if commentState.isLoading {
            commentState = comments.isEmpty ? .idle : .loaded
        }
    }
    @discardableResult func advanceCommentPageLoadGeneration() -> Int {
        commentPageLoadGeneration += 1
        return commentPageLoadGeneration
    }
    func isCurrentCommentPageLoad(
        target: VideoDetailCommentTarget, sort: CommentSort, accountIdentity: String, generation: Int
    ) -> Bool {
        commentPageLoadGeneration == generation
            && selectedCommentSort == sort
            && commentFirstPageCacheAccountIdentity == accountIdentity
            && isCurrentCommentTarget(target)
    }
    func clearDanmakuStartupLoadTaskIfCurrent(_ token: UUID) {
        guard danmakuStartupLoadToken == token else { return }
        danmakuStartupLoadTask = nil
        danmakuStartupLoadToken = nil
    }
    @discardableResult func advanceStartupPlayURLGeneration() -> Int {
        startupPlayURLGeneration += 1
        return startupPlayURLGeneration
    }
    func cancelBackgroundTasks() {
        endedOverlayController.reset()
        backgroundTasks.values.forEach { $0.cancel() }
        backgroundTasks.removeAll()
        danmakuPrefetchTask?.cancel()
        danmakuPrefetchTask = nil
        commentMediaPrefetchTask?.cancel()
        commentMediaPrefetchTask = nil
        cloudHistoryResumeFetch?.task.cancel()
        cloudHistoryResumeFetch = nil
    }
    func elapsedMilliseconds(since startTime: CFTimeInterval?) -> Int? {
        startTime.map { Int(((CACurrentMediaTime() - $0) * 1000).rounded()) }
    }
    func elapsedMilliseconds(since startTime: CFTimeInterval) -> Int {
        Int(((CACurrentMediaTime() - startTime) * 1000).rounded())
    }
    func formattedMilliseconds(_ value: Int?) -> String { value.map(formatMilliseconds) ?? "n/a" }
    func formatMilliseconds(_ value: Int) -> String {
        value >= 1000 ? String(format: "%.2fs", Double(value) / 1000) : "\(value)ms"
    }
}
