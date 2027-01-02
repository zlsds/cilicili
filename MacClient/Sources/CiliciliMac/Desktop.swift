import SwiftUI
import Combine
#if !canImport(Libmpv)
import AVKit
#endif
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreText
import QuartzCore
import UniformTypeIdentifiers

/// Mac teardown and the next distinct-video API request need not be
/// serial. Only the commit/start follows both; same-video and history,
/// recovery or evicted return preserve close-before-admission semantics. Uses the existing load owner.
nonisolated enum MacPlaybackOpenOrdering {
    static func permitsOverlap(entry:PlaybackLoadEntryIntent,previousBVID:String?,nextBVID:String,
                               selectedCID:Int?,isPGC:Bool,explicitPlaybackIntent:Bool)->Bool {
        guard previousBVID != nextBVID,!isPGC,!explicitPlaybackIntent else{return false}
        // An explicit cross-video link with an authoritative CID is also a new
        // video; only a same-video part switch can depend on the retired state.
        return (entry == .newOpen && selectedCID == nil) || (entry == .manualPage && (selectedCID ?? 0)>0)
    }
    @MainActor static func load<Value>(overlap:Bool, awaitClose:() async throws->Void,
                                      request:() async throws->Value) async throws->Value {
        if !overlap {try await awaitClose()}
        let result=try await request()
        if overlap {try await awaitClose()}
        return result
    }
}

/// A single real queue-drain receipt for the existing no-history close.
nonisolated final class MacCloseDrainReceipt:@unchecked Sendable {
    private let lock=NSLock()
    private var stoppedAt:CFTimeInterval?
    func complete(at time:CFTimeInterval){lock.withLock{if stoppedAt==nil{stoppedAt=time}}}
    var completedAt:CFTimeInterval?{lock.withLock{stoppedAt}}
}

/// Separates Mac resume-aware transport optimizations (`openAudio`, compatible
/// hedge, overlap prewarm, early terminal audio recovery) from strict zero-start
/// cold-cohort proofs, native body-health samples, and cold-cohort raw drawable
/// telemetry so resume opens benefit from fast transport without polluting cold
/// proofs or telemetry.
nonisolated enum MacDesktopResumeTransportPolicy {
    static func allowsActiveAudioTransport(
        resumePaused: Bool,
        editingSeek: Bool,
        manualSwitchPending: Bool,
        ready: Bool = false
    ) -> Bool {
        !resumePaused && !editingSeek && !manualSwitchPending && !ready
    }

    static func allowsExperimentalAudioRelayIntent(
        relayEnabled: Bool,
        hasLateHistory: Bool,
        gesturePreviewActive: Bool,
        ready: Bool,
        usesCompatibilityFallback: Bool
    ) -> Bool {
        relayEnabled && !hasLateHistory && !gesturePreviewActive && !ready && !usesCompatibilityFallback
    }

    static func allowsHistoryContinuationOpenAudioTransport(
        entryIntent: PlaybackLoadEntryIntent?,
        resumeTime: TimeInterval
    ) -> Bool {
        entryIntent == .historyContinuation && resumeTime.isFinite && resumeTime >= 0
    }

    static func allowsAdmittingLateOpenAudioTake(
        hasConfirmedReadyColdProof: Bool,
        resumeTime: TimeInterval,
        resumePaused: Bool,
        editingSeek: Bool,
        gesturePreviewActive: Bool,
        surfaceVisible: Bool,
        localAdmissionAllowed: Bool
    ) -> Bool {
        if hasConfirmedReadyColdProof && resumeTime != 0 { return false }
        return !resumePaused && !editingSeek && !gesturePreviewActive && surfaceVisible && localAdmissionAllowed
    }

    // MARK: - Strict Zero-Start Cold-Cohort Proof & Telemetry Gates

    static func allowsConfirmedReadyColdProof(
        resumeTime: TimeInterval,
        entryIntent: PlaybackLoadEntryIntent
    ) -> Bool {
        resumeTime == 0 && entryIntent == .newOpen
    }

    static func allowsZeroStartColdObservation(
        resumeTime: TimeInterval,
        resumePaused: Bool,
        editingSeek: Bool,
        gesturePreviewActive: Bool = false
    ) -> Bool {
        resumeTime.isFinite && resumeTime <= 0.25 && !resumePaused && !editingSeek && !gesturePreviewActive
    }
}

/// Actual enabled settings at a claimed tap, not requested CLI switches or a
/// claim that a particular media attempt was eligible for every experiment.
nonisolated enum MacStartupExperimentFlagSnapshot {
    enum Flag:UInt16,CaseIterable {
        case audioPrefix=0,audioOwner=1,audioNative=2,compatibleAudio=3,videoOpenRange=4,preNativeRetention=5
        case viewport=6,immediateAdmission=7,pendingDetailReuse=8,rawDrawable=9,earlyTerminalAudioFirst=10,audioLateReadyHandoff=15
    }
    static func mask(_ flags:[Flag])->UInt16 {flags.reduce(0){$0 | (UInt16(1)<<$1.rawValue)}}
    static func current()->UInt16 {
        var flags=[Flag]()
#if DEBUG
#if canImport(Libmpv)
        if MPVAudioStartupPrecheck.experimentalPrefixRetentionEnabled{flags.append(.audioPrefix)}
        if !MPVAudioStartupPrecheck.experimentalSingleOpenAudioEnabled {
            if MPVAudioStartupPrecheck.experimentalOwnerBoundHandoffEnabled{flags.append(.audioOwner)}
            if MPVAudioStartupPrecheck.experimentalNativeAudioAttachmentEnabled{flags.append(.audioNative)}
        }
        if MPVAudioStartupPrecheck.experimentalAudioLateReadyHandoffEnabled{flags.append(.audioLateReadyHandoff)}
        if MPVAudioStartupPrecheck.experimentalCompatibleHedgeEnabled{flags.append(.compatibleAudio)}
        if MPVVideoOpenRangeHandoff.enabled{flags.append(.videoOpenRange)}
        if UserDefaults.standard.bool(forKey:"experimentalPreNativeVideoRelayRetention"){flags.append(.preNativeRetention)}
        if MacRawDrawableObservation.experimentEnabled{flags.append(.rawDrawable)}
        if MacEarlyTerminalAudioFirstPolicy.enabled{flags.append(.earlyTerminalAudioFirst)}
#endif
        if MacStartupMetadataExperiment.enabled(MacStartupMetadataExperiment.viewportKey){flags.append(.viewport)}
        if MacStartupMetadataExperiment.enabled(MacStartupMetadataExperiment.earlyAdmissionKey){flags.append(.immediateAdmission)}
        if MacStartupMetadataExperiment.enabled(MacStartupMetadataExperiment.pendingDetailKey){flags.append(.pendingDetailReuse)}
#endif
        return mask(flags)
    }
}

@MainActor final class Shortcuts: ObservableObject {
    @Published var map = KeyMap(data: UserDefaults.standard.data(forKey:"mac.bindings.v1"))
    func save() { UserDefaults.standard.set(map.data, forKey:"mac.bindings.v1") }
}
/// Logical navigation only. All signed URLs and rendering resources stay in
/// the existing single playback owner; returning uses the shared evicted entry policy.
nonisolated struct MacRelatedReturnStack {
    struct Entry: Sendable {
        let mediaID: UUID
        let movie: Movie
        let cid: Int?
        var seconds: Double
        let wantsPlayback: Bool
        let rate: Double
        let auth: BiliAccountCredentialSnapshot
    }
    private(set) var entries: [Entry] = []
    mutating func push(_ value: Entry) {
        entries.append(value)

    }
    mutating func updatePosition(mediaID: UUID, seconds: Double?) {
        guard let seconds, seconds.isFinite, seconds >= 0,
              let index = entries.lastIndex(where: { $0.mediaID == mediaID }) else { return }
        entries[index].seconds = seconds
    }
    func contains(mediaID: UUID) -> Bool { entries.contains { $0.mediaID == mediaID } }
    mutating func pop(auth: BiliAccountCredentialSnapshot) -> Entry? {
        guard let top = entries.last, top.auth == auth else {
            entries.removeAll()
            return nil
        }
        return entries.removeLast()
    }
    mutating func clear() { entries.removeAll() }
}

@MainActor final class MacPlaybackClockStore: ObservableObject {
    @Published var position: Double = 0
    @Published var duration: Double = 0
    @Published var sliderValue: Double = 0
    @Published var editingSeek: Bool = false
    @Published var gesturePreviewSeconds: Double?
    @Published var playbackDiagnostics = MacPlaybackDiagnosticsSnapshot()

    var nativeControlDuration: TimeInterval? {
        duration > 0 && duration.isFinite ? duration : nil
    }
    var nativeSeekActualTime: Double { position }
    var displayCurrentTime: Double {
        let time = editingSeek ? sliderValue : (gesturePreviewSeconds ?? position)
        return time.isFinite ? min(max(0, time), nativeControlDuration ?? Double(Int32.max)) : 0
    }
    var displayProgress: Double {
        nativeControlDuration.map { min(1, displayCurrentTime / $0) } ?? 0
    }
}

@MainActor final class WindowState: ObservableObject {
    let playbackClock = MacPlaybackClockStore()
    @Published private(set) var isScrubbingOrPreviewing = false
    @Published private(set) var hasPlayableDuration = false
    let seekUndo = PlayerSeekUndoController()
    private var relatedReturnStack = MacRelatedReturnStack()
    enum Section: String, CaseIterable, Identifiable {
        case recommend="推荐", popular="热门", dynamic="动态", favorites="收藏", watchLater="稍后再看", history="观看历史", search="搜索"
        var id:Self{self}
        var icon:String{switch self{case .recommend:"house";case .popular:"flame";case .dynamic:"person.2";case .favorites:"star";case .watchLater:"clock.badge.checkmark";case .history:"clock";case .search:"magnifyingglass"}}
        var isFeed:Bool{self == .recommend || self == .popular || self == .dynamic || self == .search}
        static let browseSidebarSections: [Section] = [.recommend, .popular, .dynamic]
        static let librarySidebarSections: [Section] = [.favorites, .watchLater, .history]
    }
    struct BrowseSectionCacheEntry {
        var listing: [Movie]
        var browseRawVideos: [VideoItem]
        var page: Int
        var canLoadMore: Bool
        var recommendIndex: Int
        var recommendCursor: BiliAppRecommendCursor
        var recommendationActualSource: HomeRecommendFeedSourcePreference?
        var recommendSnapshotVideos: [VideoItem]
        var recommendationSnapshotEligible: Bool
        var submittedSearch: String
        var accountScope: BiliAccountCredentialSnapshot
        var recommendSource: HomeRecommendFeedSourcePreference
    }
    private(set) var browseSectionCache: [Section: BrowseSectionCacheEntry] = [:]
    @Published var focusSearchRequestID = 0
    @Published var libraryRefreshTrigger = 0
    @Published var section:Section = .recommend
    @Published var listing=[Movie]()
    @Published var history=[MacHistoryEntry]()
    @Published var searchText="" { didSet { if oldValue != searchText, searchResolveTask != nil { cancelSearchResolution() } } }
    private var searchResolveTask: Task<Void, Never>?
    private var searchResolveID = UUID()
    @Published var searchResolveIssue: String?
    @Published var submittedSearch=""
    @Published var canLoadMore=false
    @Published var comments=[MacCommentPreview]()
    @Published var selectedCommentSort: CommentSort = CommentSort.readDefault()
    @Published private(set) var commentInputDisabled = false
    @Published private(set) var commentsClosed = false
    @Published private(set) var detailInteractionEpoch = 0
    @Published var commentsLoading=false
    @Published var commentsIssue:String?
    @Published var relatedLoading=false
    @Published var relatedIssue:String?
    @Published var canLoadMoreComments=false
    @Published var canLoadMoreRelated=false
    var panelIssue:String?{shelfPanel == .comments ? commentsIssue:relatedIssue}
    var panelLoading:Bool{shelfPanel == .comments ? commentsLoading:relatedLoading}
    @Published var related=[Movie]()
    @Published var dynamicItems=[DynamicFeedItem]()
    var position: Double {
        get { playbackClock.position }
        set { playbackClock.position = newValue }
    }
    var duration: Double {
        get { playbackClock.duration }
        set {
            playbackClock.duration = newValue
            syncDurationEdge()
        }
    }
    @Published var playbackPaused=false
    @Published var speed:Double=1
    @Published var speedBoostPhase: PlayerSpeedBoostPhase = .idle
    @Published var speedBoostRate: Double = PlayerSpeedBoostPolicy.defaultBoostRate
    @Published var isSpeedBoostLockHighlighted = false
    @Published var volume:Double=100
    var sliderValue: Double {
        get { playbackClock.sliderValue }
        set { playbackClock.sliderValue = newValue }
    }
    var editingSeek: Bool {
        get { playbackClock.editingSeek }
        set {
            playbackClock.editingSeek = newValue
            syncScrubbingEdge()
        }
    }
    var gesturePreviewSeconds: Double? {
        get { playbackClock.gesturePreviewSeconds }
        set {
            playbackClock.gesturePreviewSeconds = newValue
            syncScrubbingEdge()
        }
    }
    private func syncScrubbingEdge() {
        let next = playbackClock.editingSeek || playbackClock.gesturePreviewSeconds != nil
        if isScrubbingOrPreviewing != next { isScrubbingOrPreviewing = next }
    }
    private func syncDurationEdge() {
        let next = playbackClock.nativeControlDuration != nil
        if hasPlayableDuration != next { hasPlayableDuration = next }
    }
    private var page=1
    private var recommendIndex=0
    private var recommendCursor=BiliAppRecommendCursor()
    private var activeRecommendSource=HomeRecommendFeedSourcePreference.stored()
    @Published private(set) var recommendationActualSource:HomeRecommendFeedSourcePreference?
    // Raw, display-only snapshot inputs; bounded by the shared disk policy, never a playback URL cache.
    private var recommendSnapshotVideos=[VideoItem]()
    private var recommendationSnapshotEligible=true
    private var attemptedRecommendationColdStart=false
    // Current recommendation/search raw pool, including filtered items. It is
    // scoped to this browse generation; the disk snapshot remains separately capped.
    private var browseRawVideos=[VideoItem]()
    private struct SupplementalContext:Equatable {
        let mediaID:UUID
        let bvid:String
        let cid:Int
        let auth:BiliAccountCredentialSnapshot
        let network:PlaybackCDNRouteHealthScope
    }
    private var supplementalOwnership=VideoSupplementalLoadOwnership<SupplementalContext>()
    private var supplementalTask:Task<Void,Never>?
    private var supplementalContext:SupplementalContext?
    @Published private var supplementalInfo:VideoPlayerSupplementalInfo?
    private let chapterStore=VideoChapterStore()
    let subtitleStore=VideoDetailSubtitleStore()
    private var subtitleTask:Task<Void,Never>?
    private var subtitleSelectionID=UUID()
    private var subtitleManualOverride=false
    private var nativeMuted=false
    var subtitleContextIsCurrent:Bool{
        guard let context=supplementalContext,supplementalInfo != nil else{return false}
        return context.mediaID==generation && context.bvid==current?.bvid && context.cid==currentCID
            && context.auth==catalog.snapshot(BiliRequestAccountUse.commentWeb.purpose) && context.network.isCurrent()
    }

    var chapterTimeline:VideoChapterTimeline?{
        guard let context=supplementalContext,supplementalInfo != nil,
              context.mediaID==generation,context.bvid==current?.bvid,context.cid==currentCID,
              context.auth==catalog.snapshot(BiliRequestAccountUse.commentWeb.purpose),
              context.network.isCurrent() else{return nil}
        return chapterStore.timeline(forCID:currentCID,duration:playbackClock.nativeControlDuration)
    }
    private var relatedRawVideos=[VideoItem]()
    private var relatedPagination=VideoDetailRelatedPaginationEngine()
    private var dynamicOffset:String?
    private var dynamicAllItems=[DynamicFeedItem]()
    private var dynamicVisibleWindow=DynamicFeedVisibleWindow<DynamicFeedItem>()
    private var dynamicVisitedCursors=Set<String>()
    private var dynamicServerHasMore=false
    private struct DynamicBrowseContext:Equatable {
        let auth:BiliAccountCredentialSnapshot
        let hostMID:Int?
        let blocksAds,blocksGoods,blocksCharging:Bool
        let keywords:[String]
    }
    private struct DynamicBrowseSnapshot {
        let allItems:[DynamicFeedItem]
        let window:DynamicFeedVisibleWindow<DynamicFeedItem>
        let offset:String?
        let visited:Set<String>
        let serverHasMore:Bool
    }
    private var dynamicLoadedContext:DynamicBrowseContext?
    private var retainedDynamicFeeds=MacDynamicRetainedFeedCache<DynamicBrowseContext,DynamicBrowseSnapshot>()

    private var recoveryCoordinator=VideoDetailPlaybackRecoveryCoordinator()
    private var routeRetryBudget=SameRepresentationRouteRetryBudget()
    private var chainFailedVideoURLMemory=MPVChainFailedVideoURLMemory()
    private var recoveryAttemptCount=0
    private let maxRecoveryReloadAttempts=1
    let followingDirectory=MacFollowingDirectory()
    @Published var dynamicHostMID:Int?
    @Published var browseAccountEpoch=0
    var browseFilterKey:String{
        guard section == .dynamic else{return section.rawValue}
        return "\(browseAccountEpoch)|\(section.rawValue)|\(dynamicHostMID.map(String.init) ?? "all")"
    }
    func chooseDynamicCreator(_ mid:Int?){
        guard section == .dynamic,dynamicHostMID != mid,mid.map({$0>0}) ?? true else{return}
        clearCardStartup();listGeneration=UUID();loading=false;listIssue=nil
        dynamicHostMID=mid
        clearDynamicFeedLane()
        _ = restoreDynamicFeedIfPresent(dynamicBrowseContext())
    }
    private var controlsPending=false
    private var commentTask:Task<Void,Never>?
    private var relatedTask:Task<Void,Never>?
    private var commentRequestID=UUID()
    private var relatedRequestID=UUID()
    private var commentSubject:Int?
    private var loadedCommentSort: CommentSort?
    private let previewHydrator = CommentReplyPreviewHydrator()
    private var commentCursor:String?
    private var commentsFetched=false
    @Published private(set) var commentsRefreshRevision = 0
    private var relatedFetched=false
    @Published var selectedRoute: PlaybackCDNRouteEndpoint?
    @Published var current: Movie?
    @Published var currentDetail:DesktopCatalog.Details?
    @Published var currentCID:Int?
    let videoShotPreview = MacVideoShotPreviewStore()
    @Published var rightInspector = MacRightInspectorStateMachine()
    @Published var shelfPanel:ShelfPanel?
    enum ShelfPanel:String {case info, episodes, continued, comments, related}
    @Published var fileTitle: String?
    @Published var listIssue: String?
    @Published var playbackIssue: String?
    @Published var loading = false
    @Published var visibility:NavigationSplitViewVisibility = .all
    // Keep the user's normal split-view visibility even while the player is immersive.
    // Native NSWindow fullscreen is independent; this state never changes the window frame.
    @Published private var playerPresentation=PlayerFullscreenPresentation()
    var isPlayerFullscreen:Bool {playerPresentation.isActive}
    var playerColumnVisibility:Binding<NavigationSplitViewVisibility>{
        Binding(get:{self.playerPresentation.effectiveVisibility(normal:self.visibility,immersive:.detailOnly)},set:{if !self.isPlayerFullscreen{self.visibility=$0}})
    }
    var canTogglePlayerFullscreen:Bool {current != nil || fileTitle != nil}
    func enterPlayerFullscreen(){playerPresentation.enter(hasMedia:canTogglePlayerFullscreen)}
    func togglePlayerFullscreen(){playerPresentation.toggle(hasMedia:canTogglePlayerFullscreen)}
    func exitPlayerFullscreen(){if isPlayerFullscreen{playerPresentation.exit()}}
    #if canImport(Libmpv)
    var playbackInputActivationID:UUID {nativeGeneration ?? generation}
    #else
    var playbackInputActivationID:UUID {generation}
    #endif
    func updateGesturePreview(_ seconds:Double?){
        guard let seconds,seconds.isFinite,ready,duration>0 else{
            if gesturePreviewSeconds != nil{gesturePreviewSeconds=nil}
            videoShotPreview.endScrub()
            return
        }
        let clamped = max(0,min(seconds,duration))
        gesturePreviewSeconds = clamped
        videoShotPreview.updateScrub(
            bvid: current?.bvid, cid: currentCID, progress: clamped / duration, duration: duration, catalog: catalog)
    }
    @Published var ready = false
    @Published var loadingPlayback = false {
        didSet {
            if oldValue && !loadingPlayback {releaseStartupSidecars(mediaID:generation,reason:"playbackSettled")}
        }
    }
    @Published var apiMilliseconds:Double?
    @Published var fileLoadedMilliseconds:Double?
    @Published var restartMilliseconds:Double?
    @Published var rawRestartMilliseconds:Double?
    @Published var drawableMilliseconds:Double?
    @Published var audioReadyMilliseconds:Double?
    private var audioReadySinceSubmitMilliseconds:Double?
    @Published var audioPrecheckMilliseconds:Double?
    @Published var audioSwitchCount=0
    @Published var selectedAudioHost:String?
    @Published private(set) var selectedAudioSpecification:MacObservedAudioSpec?
    var playbackDiagnostics: MacPlaybackDiagnosticsSnapshot {
        get { playbackClock.playbackDiagnostics }
        set { playbackClock.playbackDiagnostics = newValue }
    }
    private var lastDiagLogClock:CFTimeInterval=0
    private var mediaOpenClock:CFTimeInterval?
    private let startupMeasurementOwner=UUID()
    private var searchResolveTapIntent:StartupTapIntent?
    private var startupTapIntent:StartupTapIntent?
    private var activeDiagnosticsTapID:UUID?
    private var startupTapAttempt:UUID?
    private var startupMediaSnapshotEligibleNativeID:UUID?
    private var startupSubphaseKeys=Set<String>()
    private var startupSidecarGate=MacStartupSidecarGate()
    private var startupSidecarDeadlineTask:Task<Void,Never>?
    private func beginStartupSidecarGate(mediaID:UUID){
        startupSidecarDeadlineTask?.cancel()
        startupSidecarGate.begin(mediaID)
        startupSidecarDeadlineTask=Task(priority:.utility){@MainActor [weak self] in
            // Bound automatic sidebar starvation even if native admission stalls.
            do{try await Task.sleep(nanoseconds:MacStartupSidecarGate.deadlineNanoseconds)}catch{return}
            guard let self,!Task.isCancelled else{return}
            self.releaseStartupSidecars(mediaID:mediaID,reason:"deadline")
        }
    }
    private func cancelStartupSidecarGate(){
        startupSidecarDeadlineTask?.cancel();startupSidecarDeadlineTask=nil;startupSidecarGate.cancel()
    }
    private func releaseStartupSidecars(mediaID:UUID,reason:String){
        guard generation==mediaID,startupSidecarGate.release(mediaID) else{return}
        startupSidecarDeadlineTask?.cancel();startupSidecarDeadlineTask=nil
        guard current != nil else{return}
        noteStartupSubphase("macSidecarsScheduledMs",extra:["macSidecarsReleaseReason":reason])
        ensureDetailContentLoaded()
    }
    private func noteStartupSubphase(_ key:String, at now:Double=CACurrentMediaTime(), extra:[String:String]=[:]){
        guard let intent=startupTapIntent,now.isFinite,now>=intent.at,startupSubphaseKeys.insert(key).inserted else{return}
        var fields=extra;fields[key]=String(format:"%.1f",(now-intent.at)*1000)
        StartupTapMeasurementLedger.shared.evidence(intent,values:fields)
    }
    private func startupStage(_ name:String){
        guard let startupTapIntent,let startupTapAttempt else{return}
        StartupTapMeasurementLedger.shared.stage(startupTapIntent,attempt:startupTapAttempt,name:name)
    }
    private func cancelStartupTapNativeObservers(){
#if canImport(Libmpv)
        // C1 proof belongs to this confirmed cold tap, including a seek issued
        // before native playback is ready. Do not let its tail open after invalidation.
        cancelExperimentalAudioProof()
        if let attempt=nativeGeneration,MPVAudioStartupPrecheck.readyAudioHandoffEnabled {
            native.cancelLateExperimentalAudioProposal(expected:attempt)
        }
        nativeRelay?.cancelNativeBodyHealthSample()
        nativeRelay?.discardVideoStartupHandoff()
#endif
    }
    private func invalidateStartupTap(_ reason:String){
        cancelStartupTapNativeObservers()
        if let startupTapIntent{
            StartupTapMeasurementLedger.shared.invalidate(startupTapIntent,reason:reason)
            if activeDiagnosticsTapID == startupTapIntent.id,
               StartupTapMeasurementLedger.shared.snapshot(
                   ownerID:startupMeasurementOwner,
                   tapID:startupTapIntent.id,
                   bvid:current?.bvid ?? startupTapIntent.bvid,
                   cid:currentCID ?? requestedPlaybackCID ?? startupTapIntent.cid) == nil
            {
                activeDiagnosticsTapID=nil
            }
        }
        startupTapIntent=nil;startupTapAttempt=nil;startupSubphaseKeys.removeAll(keepingCapacity:true)
        #if canImport(Libmpv)
        nativeSurface?.metalLayer.cancelQualified()
        #endif
    }
    private func recordTerminalStartupFailure(_ reason:String){
        cancelStartupTapNativeObservers()
        if let startupTapIntent{
            let boundedReason=StartupTapMeasurementLedger.boundedRedactedFailureReason(reason)
            StartupTapMeasurementLedger.shared.recordLaunchFailure(
                startupTapIntent,
                attempt:startupTapAttempt,
                reason:boundedReason)
            activeDiagnosticsTapID=startupTapIntent.id
        }
        startupTapIntent=nil;startupTapAttempt=nil;startupSubphaseKeys.removeAll(keepingCapacity:true)
        #if canImport(Libmpv)
        nativeSurface?.metalLayer.cancelQualified()
        #endif
    }
    private var mpvSubmitClock:CFTimeInterval?
#if !canImport(Libmpv)
    let player = AVPlayer()
#endif
#if canImport(Libmpv)
    private let native = MacMPVBackend()
    private weak var nativeSurface:MacMPVMetalHostView?
    private var earlyAdmissionSurfaceOwner:UUID?
    private var attachedSurfaceOwner:UUID?
    func needsEarlyAdmissionSurface(for owner:UUID)->Bool{
        earlyAdmissionSurfaceOwner==owner && generation==owner && attachedSurfaceOwner != owner
    }
    private func currentNativeSurfaceAdmissionState()->MacStartupSurfaceAdmissionState {
        let view=nativeSurface
        let attached=view?.window != nil
        let validGeometry:Bool
        if earlyAdmissionSurfaceOwner==generation,attachedSurfaceOwner != generation {
            validGeometry=false
        }else if let view,attached {
            let pixels=view.convertToBacking(view.bounds)
            validGeometry=MacMPVMetalHostView.pixelSize(width:pixels.width,height:pixels.height) != nil
        }else{validGeometry=false}
        return .resolve(mediaOwner:generation,earlyOwner:earlyAdmissionSurfaceOwner,attachedOwner:attachedSurfaceOwner,
            hasHost:view != nil,attached:attached,validGeometry:validGeometry)
    }
    private func permitsSingleOpenAudioForeground()->Bool {
        guard let view=nativeSurface,let window=view.window else{return false}
        return MacReadyAudioHandoffPolicy.permitsOpenForegroundReservation(surface:currentNativeSurfaceAdmissionState(),
            appActive:NSApp.isActive,keyWindow:window.isKeyWindow,
            windowVisible:window.isVisible && window.occlusionState.contains(.visible),
            viewVisible:!view.isHiddenOrHasHiddenAncestor && view.alphaValue>0.01,
            retirementObserved:view.hasStrictStartupForegroundRetirement)
    }
    private func permitsReferenceOpenAudioPreflight(_ origin:HLSVerifiedStartupPrefix.MacWinnerOrigin?)->Bool {
        guard let origin,let reference=referencePreparation,let plan=activePlan,
              reference.mediaID==generation,reference.attempt==origin.attempt else{return false}
        return MacReadyAudioHandoffPolicy.permitsReferenceOpenPreflight(confirmed:true,
            ownerCurrent:nativeSession.ownsPreparation(origin.attempt) && catalog.isCurrentSelection(plan),
            appActive:NSApp.isActive,
            wantsPlayback:MacDesktopResumeTransportPolicy.allowsActiveAudioTransport(
                resumePaused:nativeResumePaused,editingSeek:editingSeek,manualSwitchPending:manualSwitchPending))
    }
    private var pendingNativeURL:URL?
    private var audioPrecheckTask:Task<MacAudioPrecheckResult,Never>?
    // Optional C1 experiment only. One task and one bound proof on this existing
    // native attempt. Never passed into the native command yet.
    private var pendingReadyAudioAdmission:MacReadyAudioHandoffPolicy.PendingForegroundAdmission?
    private var experimentalAudioPrepareTask:Task<Void,Never>?
    private var experimentalAudioSpentMediaID:UUID?
    private var pendingPreNativeTrapSingleOpen:(mediaID:UUID,variantID:String)?
    private var preNativeTrapSingleOpenAllowed:(mediaID:UUID,variantID:String,tapAttemptID:UUID)?
    private var experimentalAudioLease:HLSVerifiedStartupPrefix.MacWinnerLease?
    private var experimentalAudioOwner:MPVAudioRelayBindingExperiment.Owner?
    private var experimentalAudioProofObservation:MacAudioProofObservation?

    private var preNativeAudioRound=1
    private var preNativeRetainedRound:SharedAudioRecoveryVideoRetention.Receipt?
    private struct DesktopDeferredReconnect {
        var ticket:SharedReferenceDASHRecoveryOwner.DeferredReconnect
        let reference:SharedReferenceDASHRecoveryOwner
        let mediaID:UUID
        let terminalAttempt:UUID
        var requiresExplicitRetry=false
    }
    private var deferredReferenceReconnect:DesktopDeferredReconnect?
    private var referenceReconnectReopenPosition:Double?
    private var reconnectConnectivityObserver:AnyCancellable?
    private var audioRecoveryRefreshTask: Task<Void,Never>?
    private var retainedAudioRecoveryTaskID:UUID?
    private var earlyAudioFreshTask:Task<MacEarlyAudioFreshResult,Error>?
    private var earlyAudioVerificationTask:Task<Void,Never>?
    private var earlyAudioPrechecked:(owner:MacEarlyAudioRefreshOwnership.PreparedOwner,plan:MacDeclaredPlaybackPlan,result:MacAudioPrecheckResult)?
    private var audioRefreshHadGenuineExhaustion=false
    private var compatibilityPrecheckSpent=false
    private var audioReadyNativeAttempt:UUID?
    private var earlyAudioRefreshOwner=MacEarlyAudioRefreshOwnership()
    private var audioRecoveryFailedURLs = Set<URL>()
    private var audioRecoveryRefreshAttempts = 0
    private var audioRecoveryCompatibilityHistory=MPVAudioCompatibilityHistory()
    private var audioRecoveryCompatibilityAttempts:Int {audioRecoveryCompatibilityHistory.attempts}
    private var compatibleAudioReceipt:MacAudioContinuityReceipt?
    private var audioRecoveryCDNConfiguration:MacAudioRecoveryCDNConfiguration?
    private var audioLaunchTask:Task<Void,Never>?
    private var activeBackupProbeLease:MPVAudioStartupPrecheck.BackupProbeLease?
    private var nativeResumeTime:Double=0
    private func disposeActiveBackupProbeLease(){
        activeBackupProbeLease?.dispose();activeBackupProbeLease=nil
    }
    private var nativeGeneration:UUID? {nativeSession.attempt}
    private struct PreparedNativeLaunch {
        let url: URL
        let relay: MPVStableVideoRangeRelay?
        let mediaID: UUID
        let attempt: UUID
        let audio: URL?
        let fallback: [URL]?
        let deferredPrimary: URL?
        let lease: MPVAudioStartupPrecheck.BackupProbeLease?
        let audioReceipt:SharedAudioAttemptReceipt?
        var compatiblePreparedProof:MPVAudioStartupPrecheck.CompatibleHedgeProof?=nil
        var committedCompatiblePlan:MacDeclaredPlaybackPlan?=nil
        var absoluteAudioDeadline:DispatchTime?=nil
        var rawRebuildAuthorization:(@Sendable ()->Bool)?=nil
        var openRawAuthorization:(@Sendable ()->Bool)?=nil
        var awaitingOverlappedAudio:Bool=false
    }
    private var nativeSession = MacNativeLaunchOwnership<PreparedNativeLaunch>()
    private var referencePreparation:SharedReferenceDASHPreparation?
    private var referenceRecovery:SharedReferenceDASHRecoveryOwner?
    private var preflightJoinTelemetry: MacPreflightJoinTelemetry?
    private var surfaceWaitTask: Task<Void,Never>?
    private var relayStartTask:Task<Void,Never>?
    private var relayStartOp:Task<SharedRelayStartupExecution.Result,Never>?
    private var overlappedAudioDeliveryTask:Task<Void,Never>?
    private var nativeRelay:MPVStableVideoRangeRelay?
    private var nativeResumePaused=false
    // Only restored from an actual retired playback snapshot, never guessed.
    private var nativeResumeMuted:Bool?
    private var playbackCompletionTask:Task<Void,Never>?
    private var playbackCompletionID=UUID()
    private struct ManualRenditionTrace {
        let id:UUID
        let start:CFTimeInterval
        let to:MacRenditionKey
    }
    private var manualRenditionTrace: ManualRenditionTrace?
    private var manualRestoreControls:(rate:Double,volume:Double)?
    private var manualSwitchTask:Task<Void,Never>?
    @Published private(set) var manualSwitchPending=false
    @Published private(set) var manualVariantIssue:String?
    var currentManualChoice:MacRenditionKey? { activePlan.flatMap { MacRenditionKey($0.variant) } }
    var activePlayVariant:PlayVariant? { activePlan?.variant }
    func manualChoices()->[MacRenditionKey] {
        guard let plan=activePlan,catalog.isCurrentSelection(plan),let source=plan.manualManifest,source.bvid==current?.bvid,source.cid==currentCID else {return []}
        return source.options(plan:plan)
    }
    func selectManual(_ requested:MacRenditionKey) {
        guard ready,!editingSeek,speedBoostPhase == .idle, !manualSwitchPending,let original=activePlan,
              let movie=current,let cid=currentCID,requested != currentManualChoice,catalog.isCurrentSelection(original) else{return}
        let mediaID=generation, trace=ManualRenditionTrace(id:UUID(),start:CACurrentMediaTime(),to:requested)
        invalidateCloudResume()
        cancelPlaybackCompletion()
        let retainedAudio=compatibleAudioReceipt.flatMap{receipt in
            receipt.matches(plan:original,bvid:movie.bvid,cid:cid,mediaID:mediaID,nativeAttempt:nativeGeneration) ? receipt:nil
        }
        MacPlaybackDiagLogger.write(["event":"manualRenditionRequested","id":trace.id.uuidString,"to":requested.testIdentifier,"cid":cid])
        manualSwitchPending=true;manualVariantIssue=nil
        manualSwitchTask=Task { @MainActor [weak self] in
            guard let self else{return}
            do {
                let next=try await self.catalog.exactManualPlan(movie:movie,cid:cid,original:original,requested:requested,retainedAudio:retainedAudio)
                try Task.checkCancellation()
                guard self.generation==mediaID,self.current?.bvid==movie.bvid,self.currentCID==cid,self.ready,
                      self.speedBoostPhase == .idle,!self.editingSeek,self.catalog.isCurrentSelection(next),let url=next.videoCandidates.first else {throw CatalogError.changedScope}
                if next.audioContinuitySettings != nil {
                    guard let retainedAudio,self.compatibleAudioReceipt==retainedAudio,
                        retainedAudio.matches(plan:original,bvid:movie.bvid,cid:cid,mediaID:mediaID,nativeAttempt:self.nativeGeneration)
                    else{throw CatalogError.changedScope}
                }
                self.invalidateStartupTap("manualRendition")
                let restore=(rate:self.speed,volume:self.volume)
                let priorPos=self.position,priorPause=self.playbackPaused,oldKey=self.currentManualChoice
                guard let capture=self.nativeSession.beginCapture() else {throw CatalogError.changedScope}
                self.controlsPending=false;self.ready=false;self.loadingPlayback=true
                self.native.snapshotStateAndStop { [weak self] pos,_,paused in
                    Task { @MainActor [weak self] in
                        guard let self,self.generation==mediaID,self.current?.bvid==movie.bvid,self.currentCID==cid,
                              self.nativeSession.ownsCapture(capture) else{return}
                        self.manualSwitchPending=false
                        guard self.catalog.isCurrentSelection(next),next.audioContinuitySettings?.matchesCurrent() ?? true else {self.close();return}
                        self.stopRelay()
                        self.nativeResumeTime=pos.flatMap { $0.isFinite && $0>=0 ? $0 : nil } ?? priorPos
                        self.nativeResumePaused=paused ?? priorPause
                        self.manualRestoreControls=restore;self.manualRenditionTrace=trace
                        self.recoveryCoordinator.reset();self.routeRetryBudget.resetForExplicitUserChange();self.chainFailedVideoURLMemory.clear()
                        self.confirmedUnplayableVideoURLs.removeAll();self.recoveryAttemptCount=0
                        self.audioRecoveryRefreshTask?.cancel();self.audioRecoveryRefreshTask=nil;self.retainedAudioRecoveryTaskID=nil;self.earlyAudioRefreshOwner.reset()
                        self.audioRecoveryFailedURLs.removeAll();self.audioRecoveryRefreshAttempts=0;self.audioRecoveryCompatibilityHistory = .init();self.audioRefreshHadGenuineExhaustion=false;self.compatibilityPrecheckSpent=false;self.audioRecoveryCDNConfiguration=next.audioContinuitySettings?.cdn;self.selectedAudioSpecification=nil;self.compatibleAudioReceipt=nil
                        self.restartMilliseconds=nil;self.rawRestartMilliseconds=nil;self.drawableMilliseconds=nil
                        self.fileLoadedMilliseconds=nil;self.audioReadyMilliseconds=nil;self.audioReadySinceSubmitMilliseconds=nil;self.playbackIssue=nil
                        if self.referenceRecovery != nil {
                            self.referenceRecovery?.retire()
                            self.referenceRecovery=SharedReferenceDASHRecoveryOwner(mediaID:mediaID,movie:movie,cid:cid,catalog:self.catalog)
                        }
                        self.activePlan=next;self.pendingNativeURL=url;self.selectedRoute = .selected(url:url)
                        MacPlaybackDiagLogger.write(["event":"manualRenditionCommitted","id":trace.id.uuidString,"from":oldKey?.testIdentifier ?? "unknown",
                            "to":requested.testIdentifier,"cid":cid,"resume":self.nativeResumeTime,"paused":self.nativeResumePaused,"rate":restore.rate,
                            "retainedDecodedAudio":next.audioContinuitySettings != nil,"plannedAudioStreamID":next.variant.audioStream?.id ?? -1])
                        self.startNativeIfReady()
                    }
                }
            } catch {
                guard self.generation==mediaID,!Task.isCancelled else{return}
                self.manualSwitchPending=false;self.manualVariantIssue=error.localizedDescription
                MacPlaybackDiagLogger.write(["event":"manualRenditionRejected","id":trace.id.uuidString,"to":requested.testIdentifier,"cid":cid])
            }
        }
    }
    private var confirmedUnplayableVideoURLs=Set<URL>()
    @Published var relayStage=""
    @Published var nativeStage = ""
    func attachNativeSurface(_ view:MacMPVMetalHostView,mediaOwner:UUID?=nil){
        guard view.window != nil else{return}
        if earlyAdmissionSurfaceOwner==generation {
            guard mediaOwner==generation else{return}
            attachedSurfaceOwner=mediaOwner
        }
        noteStartupSubphase("macSurfaceAttachedMs",extra:["macSurfaceReused":nativeSurface === view ? "1":"0"])
        if nativeSurface === view { startNativeIfReady();return }
        nativeSurface?.onDrawableChange = nil
        nativeSurface?.retireStartupVideoHandoff = nil
        nativeSurface=view
        view.retireStartupVideoHandoff = { [weak self,weak view] in
            guard let self,let view,self.nativeSurface===view else{return}
            self.nativeRelay?.discardVideoStartupHandoff()
            if MPVAudioStartupPrecheck.strictReadyAudioHandoffEnabled {
                self.pendingReadyAudioAdmission?.retire()
                self.cancelExperimentalAudioProof()
                if let attempt=self.nativeGeneration {self.native.cancelLateExperimentalAudioProposal(expected:attempt)}
            }
        }
        view.onDrawableChange = { [weak self, weak view] pixels in
            guard let self, let view, self.nativeSurface === view else { return }
            if let attempt = self.nativeSession.submittedAttempt {
                self.native.drawableSizeChanged(pixels, expected: attempt)
            } else if self.nativeSession.waitingForSurface {
                self.startNativeIfReady()
            } else {
                self.submitPreparedNativeIfReady()
            }
        }
        // Reattachment of the same NSView retains the exact handle/layer; only a truly new
        // layer requires teardown. Preserve current media and paused intent before replacing it.
        if let capture=nativeSession.beginCapture() {
            let oldID=generation
            controlsPending=false
            cancelNativePreparation()
            native.snapshotStateAndStop{ [weak self] pos,_,paused in
                Task{@MainActor [weak self] in
                    guard let self,self.generation==oldID,self.nativeSession.ownsCapture(capture) else{return}
                    self.stopRelay()
                    if let pos,pos.isFinite,pos>=0{self.nativeResumeTime=pos}
                    if let paused{self.nativeResumePaused=paused}
                    self.ready=false;self.loadingPlayback=true;self.startNativeIfReady()
                }
            }
        }else{startNativeIfReady()}
    }
    func detachNativeSurface(_ view:MacMPVMetalHostView){
        // A transient detach (window toolbar/full-screen/layout) does not own media lifetime.
        // Explicit close()/window disappearance owns termination and pending task cancellation.
        guard nativeSurface === view, let attempt = nativeSession.submittedAttempt else { return }
        native.drawableSizeChanged(nil, expected: attempt)
    }
    private func cancelEarlyAudioRefresh(){
        earlyAudioFreshTask?.cancel();earlyAudioFreshTask=nil
        earlyAudioVerificationTask?.cancel();earlyAudioVerificationTask=nil
        earlyAudioPrechecked?.result.outcome.backupProbeLease?.dispose();earlyAudioPrechecked=nil
        earlyAudioRefreshOwner.cancelUntransferred()
    }
    private func cancelExperimentalAudioProof(){
        if let proof=activePlan?.confirmedReadyStartupProof,let attempt=nativeGeneration {
            proof.retirePreparation(ownerID:generation,attempt:.desktop(attempt))
        }
        pendingReadyAudioAdmission?.retire();pendingReadyAudioAdmission=nil
        experimentalAudioPrepareTask?.cancel();experimentalAudioPrepareTask=nil
        experimentalAudioLease?.discard();experimentalAudioLease=nil
        if let owner=experimentalAudioOwner{nativeRelay?.discardExperimentalAudioRoute(for:owner)}
        experimentalAudioOwner=nil
        experimentalAudioProofObservation=nil
    }

    /// Snapshot originating plan before precheck launches; later calls construct
    /// a candidate current snapshot ONLY for equality comparison. No auth
    /// material, signed address, or proof leaves the existing media owner.
    private func experimentalAudioOrigin(plan:MacDeclaredPlaybackPlan,mediaID:UUID,attempt:UUID,
        recordDecision:Bool=false) -> HLSVerifiedStartupPrefix.MacWinnerOrigin? {
        // Only the initial attempted admission writes one existing tap field;
        // producer/consumer rechecks do not overwrite the original result.
        @MainActor func record(_ reason:String) {
            guard recordDecision,MPVAudioStartupPrecheck.strictReadyAudioHandoffEnabled,
                  let tap=startupTapIntent,let measurement=startupTapAttempt,
                  StartupTapMeasurementLedger.shared.isInitialAttempt(tap,attempt:measurement) else{return}
            StartupTapMeasurementLedger.shared.evidence(tap,attempt:measurement,
                values:["macReadyAudioOrigin":reason])
        }
        guard MPVAudioStartupPrecheck.experimentalOwnerBoundHandoffEnabled,
              generation==mediaID,nativeGeneration==attempt,catalog.isCurrentSelection(plan) else{
            record("ownerIneligible");return nil
        }
        guard plan.networkSelection.isAutomatic,plan.scope.networkClass=="wifi",
              (!MPVAudioStartupPrecheck.readyAudioHandoffEnabled ||
                (plan.networkSelection.excludeBiliMCDN && !MPVAudioStartupPrecheck.experimentalCompatibleHedgeEnabled)),
              !plan.scope.isUnknown,NetworkPathSnapshot.shared.networkUnavailable != true,
              !NetworkPathSnapshot.shared.usesCellular,!NetworkPathSnapshot.shared.isLowDataModeEnabled else{
            record("networkIneligible");return nil
        }
        guard plan.audioProbePrefixBytes>1,audioRecoveryRefreshAttempts==0,audioRecoveryCompatibilityAttempts==0,
              recoveryAttemptCount==0,
              MacDesktopResumeTransportPolicy.allowsActiveAudioTransport(
                resumePaused:nativeResumePaused,editingSeek:editingSeek,manualSwitchPending:manualSwitchPending) else{
            record("audioOrRecoveryIneligible");return nil
        }
        guard let movie=current,!movie.isPGC,let cid=currentCID,let manifest=plan.manualManifest,
              manifest.bvid==movie.bvid,manifest.cid==cid,
              let tap=startupTapIntent,!tap.measurementOnly,tap.matches(bvid:movie.bvid,cid:cid,now:CACurrentMediaTime()),
              let video=plan.variant.videoStream,let audio=plan.variant.audioStream,
              PlayURLMediaExpiration.isReusable(expirationDate:manifest.expiresAt) else{
            record("manifestOrTapIneligible");return nil
        }
        var confirmedReadyProof:DesktopCatalog.ReferenceReadyStartupProof?
        if MPVAudioStartupPrecheck.strictReadyAudioHandoffEnabled {
            if MPVAudioStartupPrecheck.experimentalSingleOpenAudioEnabled,referencePreparation==nil,!permitsSingleOpenAudioForeground(){
                record("preSurfaceIneligible");return nil
            }
            let auth=catalog.snapshot()
            let accountScope=(plan.accountMID.map(String.init) ?? "guest")+"|"+String(plan.credentialVersion)
            let chain=MPVChainFailedVideoURLMemory.Key.make(bvid:movie.bvid,cid:cid,videoStream:video,
                accountScope:accountScope,networkGeneration:plan.scope.networkGeneration)
            guard let measurement=startupTapAttempt,
                  StartupTapMeasurementLedger.shared.matches(tap,bvid:movie.bvid,cid:cid) else{
                record("coldCapabilityIneligible");return nil
            }
            let initialAttempt=StartupTapMeasurementLedger.shared.isInitialAttempt(tap,attempt:measurement)
            let coldCapabilityAllowed=plan.confirmedColdAudioCapability?.matches(tap:tap,entry:playURLLoadCoordinator.activeEntryIntent,
                bvid:movie.bvid,cid:cid,requestedCID:requestedPlaybackCID,now:CACurrentMediaTime())==true &&
                (initialAttempt || (preNativeTrapSingleOpenAllowed?.mediaID == mediaID
                    && preNativeTrapSingleOpenAllowed?.variantID == plan.variant.id
                    && preNativeTrapSingleOpenAllowed?.tapAttemptID == measurement))
            // A genuine READY admission is its own capability. It never
            // authorizes a trap retry, cold telemetry, or any replacement
            // worker. Re-check the exact common key/scope at each consumer.
            if !coldCapabilityAllowed,initialAttempt,MPVAudioStartupPrecheck.experimentalSingleOpenAudioEnabled,
               let proof=plan.confirmedReadyStartupProof,
               MacDesktopResumeTransportPolicy.allowsConfirmedReadyColdProof(resumeTime:nativeResumeTime,entryIntent:proof.entry),
               proof.matches(ownerID:mediaID,plan:plan),proof.key==catalog.startupSpeculationIdentity(movie),
               catalog.referenceReadyForegroundScope(for:proof.key) != nil {
                confirmedReadyProof=proof
            }
            let resumeTransportAllowed:Bool = {
                guard !coldCapabilityAllowed,confirmedReadyProof == nil,
                      initialAttempt,MPVAudioStartupPrecheck.experimentalSingleOpenAudioEnabled,
                      MacDesktopResumeTransportPolicy.allowsHistoryContinuationOpenAudioTransport(
                        entryIntent:playURLLoadCoordinator.activeEntryIntent,resumeTime:nativeResumeTime),
                      let origin=manifest.data.audioRecoveryLaneOrigin,
                      auth.isLoggedIn,auth.isPurposeEnabled,let mid=auth.accountMID,mid>0,
                      plan.accountMID==mid,plan.credentialVersion==auth.version,
                      let expectedScope=MPVExhaustedAudioLaneRecovery.OriginScope(
                        bvid:movie.bvid,cid:cid,accountMID:mid,credentialVersion:auth.version,
                        networkGeneration:plan.scope.networkGeneration,configured:plan.streamSource,
                        authenticated:true),
                      origin.scope==expectedScope
                else{return false}
                return true
            }()
            guard coldCapabilityAllowed || confirmedReadyProof != nil || resumeTransportAllowed else{
                record("coldCapabilityIneligible");return nil
            }
            guard auth.isLoggedIn,auth.isPurposeEnabled,let mid=auth.accountMID,mid>0,
                  plan.accountMID==mid,plan.credentialVersion==auth.version else{
                record("accountIneligible");return nil
            }
            guard NSApp.isActive,!PlaybackEnvironment.current.isLowPowerModeEnabled,
                  !PlaybackEnvironment.current.isThermallyConstrained,NetworkPathSnapshot.shared.isVerifiedUnmeteredWiFi else{
                record("foregroundResourceOrMetered");return nil
            }
            guard MacDesktopResumeTransportPolicy.allowsExperimentalAudioRelayIntent(
                    relayEnabled:MPVStableVideoRangeRelayPolicy.stored(),
                    hasLateHistory:referenceHistory.hasLate,
                    gesturePreviewActive:gesturePreviewSeconds != nil,
                    ready:ready,
                    usesCompatibilityFallback:plan.usesAudioCompatibilityFallback) else{
                record("relayOrPlaybackIntent");return nil
            }
            guard !plan.videoCandidates.contains(where:{confirmedUnplayableVideoURLs.contains($0)}),
                  chainFailedVideoURLMemory.urls(for:chain).isEmpty,
                  audioRecoveryFailedURLs.isEmpty,plan.knownFailedAudioCandidates.isEmpty else{
                record("failedChain");return nil
            }
            guard manifest.data.dash?.video?.contains(video)==true,manifest.data.dash?.audio?.contains(audio)==true,
                  !plan.audioCandidates.isEmpty,
                  plan.audioCandidates.allSatisfy({url in
                      !url.isPCDNOrMCDNURL && BiliDeclaredMediaPolicy.acceptsRelay(url) &&
                      plan.networkSelection.permitsDeclaredMediaURL(url) &&
                      plan.networkSelection.admitsMediaURL(url,for:audio) &&
                      MPVVideoOpenRangeHandoff.signedURLHasReusableExpiry(url)
                  }),
                  let primary=plan.videoCandidates.first,!primary.isPCDNOrMCDNURL,
                  MPVVideoOpenRangeHandoff.signedURLHasReusableExpiry(primary) else{
                record("signedDeclarationIneligible");return nil
            }
        }
        if let proof=confirmedReadyProof {
            // Only the existing actual shared preparation producer may take
            // the one READY grant. The final native consumer rechecks its
            // bound attempt after takeNative has cleared referencePreparation.
            if recordDecision {
                guard let reference=referencePreparation,reference.mediaID==mediaID,reference.attempt==attempt,
                      proof.claimPreparation(ownerID:mediaID,plan:plan,attempt:.desktop(attempt),producerID:reference.producerID) else{
                    record("readyPreparationNotGranted");return nil
                }
            }else{
                let producer=referencePreparation.flatMap{ $0.mediaID==mediaID && $0.attempt==attempt ? $0.producerID:nil }
                guard proof.permitsPreparation(ownerID:mediaID,plan:plan,attempt:.desktop(attempt),producerID:producer) else{return nil}
            }
            record("confirmedReadyAdmitted")
        }else{record("admitted")}
        return .init(mediaID:mediaID,attempt:attempt,tapID:tap.id,accountMID:plan.accountMID,credentialVersion:plan.credentialVersion,
            network:plan.scope,networkSelection:plan.networkSelection,streamSource:plan.streamSource,
            bvid:movie.bvid,cid:cid,seekEpoch:0,reusableUntil:manifest.expiresAt,video:video,audio:audio)
    }

    /// Observe the EXISTING precheck task while the video relay starts. No
    /// duplicate probe and no waiting in submitPreparedNativeIfReady.
    private func beginExperimentalAudioProof(origin:HLSVerifiedStartupPrefix.MacWinnerOrigin,
        precheck:Task<MacAudioPrecheckResult,Never>,relay:MPVStableVideoRangeRelay) {
        guard experimentalAudioPrepareTask==nil else{return}
        // Capture the same originating owner as the native late take. At
        // producer time the video listener may not yet have a local URL.
        let lateStrict=MPVAudioStartupPrecheck.readyAudioHandoffEnabled
        let ownerAllowed=experimentalAudioOwnerAuthorization(origin:origin,lateStrict:lateStrict)
        let readyAdmission=lateStrict ? confirmedReadyStartupAdmission(origin:origin):nil
        let ongoingOwnerAllowed=experimentalAudioOwnerAuthorization(origin:origin,lateStrict:false)
        let production=MPVAudioStartupPrecheck.strictReadyAudioHandoffEnabled
        let admissionAllowed:@Sendable ()->Bool={
            ownerAllowed() && (readyAdmission?() ?? true) && (!production || (!PlaybackEnvironment.current.isLowPowerModeEnabled &&
                !PlaybackEnvironment.current.isThermallyConstrained))
        }
        experimentalAudioPrepareTask=Task{@MainActor [weak self] in
            let result=await precheck.value
            if let self,!Task.isCancelled,self.experimentalAudioProofObservation?.attempt==origin.attempt {
                self.experimentalAudioProofObservation?.winnerAt=CACurrentMediaTime()
                self.experimentalAudioProofObservation?.winnerDisposition=result.outcome.verifiedWinnerDisposition
                if result.outcome.verifiedWinner==nil{self.experimentalAudioProofObservation?.phase = .noWinner}
            }
            guard let lease=result.outcome.verifiedWinner else{return}
            guard let self,!Task.isCancelled,self.nativeRelay===relay,
                  let plan=self.activePlan,self.experimentalAudioOrigin(plan:plan,mediaID:origin.mediaID,attempt:origin.attempt)==origin,
                  lease.origin==origin,(!lateStrict || (ownerAllowed() && (readyAdmission?() ?? true))),
                  let raw=result.outcome.deferredInitialPrimary,let winner=URL(string:raw) else {
                if let self,self.experimentalAudioProofObservation?.attempt==origin.attempt{
                    self.experimentalAudioProofObservation?.phase = .ownerChanged
                }
                lease.discard();return
            }
            let receipt=SharedAudioAttemptReceipt(admitted:plan.audioCandidates,scopedExcluded:plan.knownFailedAudioCandidates,
                confirmed:result.outcome.confirmedFailedURLs,redirects:result.outcome.confirmedRedirectFailures,
                unconfirmed:result.outcome.unconfirmedProbeURLs,diagnosticProbePlan:result.outcome.diagnosticProbePlan)
            guard (!production || receipt.exactFailedURLs.isEmpty),
                  let bound=lease.bind(current:origin,videoScope:relay.scope,winner:winner,receipt:receipt,
                currentNetworkGeneration:NetworkPathSnapshot.shared.networkGeneration) else{
                    self.experimentalAudioProofObservation?.phase = .bindRejected
                    lease.discard();return
            }
            guard !lateStrict || admissionAllowed() else{lease.discard();return}
            self.experimentalAudioLease=lease;self.experimentalAudioOwner=bound.owner
            self.experimentalAudioProofObservation?.boundAt=CACurrentMediaTime()
            self.experimentalAudioProofObservation?.phase = .tailPreparing
            do {
                let prepared=try await relay.prepareExperimentalAudioRoute(prefix:bound.prefix,owner:bound.owner,
                    deadlineAt:CACurrentMediaTime()+1,enabled:true,isCurrentOwner:{
                        lease.isLive && ongoingOwnerAllowed()
                    },isCurrentAdmission:lateStrict ? admissionAllowed:nil)
                // The Relay uses this captured predicate at each admission
                // and publication boundary. Re-check before exposing the
                // observation, too, without disturbing a valid taken route.
                if lateStrict,!(ownerAllowed() && (readyAdmission?() ?? true)){return}
                if self.experimentalAudioProofObservation?.attempt==origin.attempt {
                    self.experimentalAudioProofObservation?.prepareDisposition=prepared
                    self.experimentalAudioProofObservation?.tailAt=CACurrentMediaTime()
                    self.experimentalAudioProofObservation?.phase = .tailReturned
                }
            }catch{
                if self.experimentalAudioProofObservation?.attempt==origin.attempt {
                    self.experimentalAudioProofObservation?.tailAt=CACurrentMediaTime()
                    self.experimentalAudioProofObservation?.phase = .tailTransportError
                }
            }
            // Only that still-current task can leave readiness to the existing
            // submit gate; cancellation cannot expose a route into a new owner.
            if Task.isCancelled {lease.discard();relay.discardExperimentalAudioRoute(for:bound.owner)}
        }
    }

    /// Optional READY startup witness for local optimization admission only.
    /// Never fold this transient READY TTL/retirement check into the ongoing
    /// playback security owner; expiry or retirement must fall back to ordinary
    /// raw audio instead of aborting the whole video.
    private func confirmedReadyStartupAdmission(origin:HLSVerifiedStartupPrefix.MacWinnerOrigin)->(@Sendable ()->Bool)? {
        guard let plan=activePlan,let proof=plan.confirmedReadyStartupProof else{return nil}
        return catalog.makeConfirmedReadyStartupSecurityOwner(proof,ownerID:origin.mediaID,
            plan:plan,attempt:.desktop(origin.attempt)) ?? {false}
    }

    nonisolated static func makeLateLocalAdmission(
        foreground:MacReadyAudioHandoffPolicy.PendingForegroundAdmission?,
        readyAdmission:(@Sendable ()->Bool)?
    )->(@Sendable ()->Bool)? {
        guard foreground != nil || readyAdmission != nil else{return nil}
        return {
            (foreground?.permitsConsumption ?? true) && (readyAdmission?() ?? true) &&
                (foreground == nil || (!PlaybackEnvironment.current.isLowPowerModeEnabled &&
                    !PlaybackEnvironment.current.isThermallyConstrained))
        }
    }

    /// One captured account/network/expiry policy for producer and consumer.
    /// Legacy C3 producer keeps its existing policy; late adds strict expiry
    /// and explicit network availability from first tail admission.
    private func experimentalAudioOwnerAuthorization(origin:HLSVerifiedStartupPrefix.MacWinnerOrigin,
        lateStrict:Bool)->(@Sendable ()->Bool) {
        let accountStore=catalog.account
        let production=MPVAudioStartupPrecheck.strictReadyAudioHandoffEnabled
        return {
            guard (!lateStrict || origin.network.isCurrent()),origin.networkSelection == .current(),
                  origin.streamSource == .stored(),!NetworkPathSnapshot.shared.usesCellular,
                  !NetworkPathSnapshot.shared.isLowDataModeEnabled,
                  (!lateStrict || (NetworkPathSnapshot.shared.networkUnavailable != true &&
                    PlayURLMediaExpiration.isReusable(expirationDate:origin.reusableUntil))),
                  (!production || !lateStrict || NetworkPathSnapshot.shared.isVerifiedUnmeteredWiFi) else{return false}
            let auth=accountStore.requestAccountScope(for:.playback,multiAccountEnabled:true,guestModeEnabled:false).credential
            return auth.accountMID==origin.accountMID && auth.version==origin.credentialVersion &&
                (!production || (auth.isLoggedIn && auth.isPurposeEnabled && (auth.accountMID ?? 0)>0))
        }
    }

    private func experimentalAudioAuthorization(origin:HLSVerifiedStartupPrefix.MacWinnerOrigin,
        relay:MPVStableVideoRangeRelay,videoURL:URL,approvedVideoCandidates:[URL]=[])->(@Sendable ()->Bool) {
        let ownerAllowed=experimentalAudioOwnerAuthorization(origin:origin,
            lateStrict:MPVAudioStartupPrecheck.readyAudioHandoffEnabled)
        return {
            ownerAllowed() && PlayURLMediaExpiration.isReusable(expirationDate:origin.reusableUntil) &&
                MacReadyAudioHandoffPolicy.permitsVideoForAudioRelayRetirement(
                    videoURL:videoURL,relay:relay,approvedCandidates:approvedVideoCandidates)
        }
    }

    /// Legacy C1 takes at enqueue. Late-ready ablation transfers only an
    /// already-bound and already-reserved exact owner, never waits or launches
    /// a second probe/tail. The native queue takes once at FILE_LOADED.
    private func finishExperimentalAudioProofBeforeNativeLaunch(_ launch:PreparedNativeLaunch)
        -> (MacMPVBackend.ExperimentalAudioAttachment?,MacMPVBackend.ExperimentalAudioLateTake?) {
        guard experimentalAudioPrepareTask != nil || experimentalAudioProofObservation?.attempt==launch.attempt else{return(nil,nil)}
        var lateDecline="lateNoBoundReservation"
        var observedReservation:MPVStableVideoRangeRelay.ExperimentalAudioTakeDisposition?
        if MPVAudioStartupPrecheck.readyAudioHandoffEnabled,
           let lease=experimentalAudioLease,lease.isLive,let owner=experimentalAudioOwner,
           let relay=launch.relay,nativeRelay===relay,let plan=activePlan,
           plan.networkSelection.excludeBiliMCDN,launch.absoluteAudioDeadline==nil,
           experimentalAudioOrigin(plan:plan,mediaID:launch.mediaID,attempt:launch.attempt)==lease.origin,
           let raw=launch.deferredPrimary,owner.attempt == .desktop(launch.attempt),owner.seekEpoch==0,
           owner.relayScope.approvedURLs.map(\.absoluteString)==[raw.absoluteString],
           let receipt=launch.audioReceipt,receipt.isValid,receipt.nativeSubmittedURLs.isEmpty,
           receipt.decodedURL==nil,receipt.matchesDeclaredStream(plan.variant.audioStream),
           receipt.admittedURLs.contains(raw),!receipt.exactFailedURLs.contains(raw) {
            let reservation=relay.experimentalAudioReservationDisposition(for:owner)
            let authorization=experimentalAudioAuthorization(origin:lease.origin,relay:relay,videoURL:launch.url,approvedVideoCandidates:plan.videoCandidates)
            let readyAdmission=confirmedReadyStartupAdmission(origin:lease.origin)
            let production=MPVAudioStartupPrecheck.strictReadyAudioHandoffEnabled
            let productionSurfaceAllowed:Bool = {
                guard production else{return true}
                let pinnedAllowed=MPVAudioStartupPrecheck.experimentalSingleOpenAudioEnabled
                    ? MacReadyAudioHandoffPolicy.permitsVideoForAudioRelay(videoURL:launch.url,relay:relay,in:plan.videoCandidates)
                    : MacReadyAudioHandoffPolicy.permitsPinnedVideo(relay.pinnedDeclaredVideoURL(for:launch.url),first:plan.videoCandidates.first)
                guard let view=nativeSurface,let window=view.window,NSApp.isActive,window.isKeyWindow,
                    window.isVisible,window.occlusionState.contains(.visible),!view.isHiddenOrHasHiddenAncestor,view.alphaValue>0.01,
                    pinnedAllowed
                else{return false}
                return true
            }()
            observedReservation=reservation
            let reservationAllowed=MacReadyAudioHandoffPolicy.permitsReservation(ready:reservation == .ready,pending:reservation == .tailPending,
                production:production)
            let presentationAllowed=pendingReadyAudioAdmission?.requiresPresentationReady==true
                ? permitsSingleOpenAudioForeground():true
            let ownerAllowed=productionSurfaceAllowed && presentationAllowed && reservationAllowed && authorization() &&
                (readyAdmission?() ?? true) &&
                (!MPVAudioStartupPrecheck.experimentalSingleOpenAudioEnabled || pendingReadyAudioAdmission?.isCurrent==true)
            if !productionSurfaceAllowed {lateDecline="lateSurfaceOrPinnedIneligible"}
            else if !reservationAllowed {lateDecline="lateReservationIneligible"}
            else if !ownerAllowed {lateDecline="lateOwnerIneligible"}
            if ownerAllowed {
                let foreground=production
                    ? (MPVAudioStartupPrecheck.experimentalSingleOpenAudioEnabled ? pendingReadyAudioAdmission:MacReadyAudioHandoffPolicy.PendingForegroundAdmission())
                    : nil
                pendingReadyAudioAdmission=foreground
                if foreground?.requiresPresentationReady==true {foreground?.confirmPresentation(eligible:presentationAllowed && productionSurfaceAllowed)}
                let localAdmission=Self.makeLateLocalAdmission(foreground:foreground,readyAdmission:readyAdmission)
                let proposed=MacMPVBackend.ExperimentalAudioLateTake(raw:raw,owner:owner,lease:lease,relay:relay,
                    authorization:authorization,preparation:experimentalAudioPrepareTask,localAdmission:localAdmission,
                    openRawAuthorization:launch.openRawAuthorization)
                var fields:[String:Any]=["event":"experimentalAudioOwnerBoundProofC1","bvid":current?.bvid ?? "local",
                    "mediaGeneration":launch.mediaID.uuidString,"nativeAttemptID":launch.attempt.uuidString,
                    "nativeTokenSubmitted":false,"nativeTokenTransferred":false,
                    "c1GateReason":"lateOwnerTransferred","lateEnqueueReservation":reservation.rawValue]
                if let observation=experimentalAudioProofObservation,observation.attempt==launch.attempt{
                    fields.merge(observation.fields(nativeGateAt:CACurrentMediaTime())){_,new in new}
                }
                MacPlaybackDiagLogger.write(fields)
                // Producer already bound and entered the existing relay reservation;
                // moving the task handle does not cancel it or create another task.
                experimentalAudioPrepareTask=nil;experimentalAudioLease=nil;experimentalAudioOwner=nil
                experimentalAudioProofObservation=nil
                return(nil,proposed)
            }
        }
        if MPVAudioStartupPrecheck.readyAudioHandoffEnabled {
            // This is the FILE_LOADED-only arm. Ineligible/unbound owners use
            // the existing raw precheck result, never a hidden enqueue take.
            var fields:[String:Any]=["event":"experimentalAudioOwnerBoundProofC1","bvid":current?.bvid ?? "local",
                "mediaGeneration":launch.mediaID.uuidString,"nativeAttemptID":launch.attempt.uuidString,
                "preNativeEnqueueOpportunity":false,"nativeTokenSubmitted":false,"nativeTokenTransferred":false,
                "c1GateReason":lateDecline]
            if let observedReservation{fields["lateObservedReservation"]=observedReservation.rawValue}
            if let observation=experimentalAudioProofObservation,observation.attempt==launch.attempt{
                fields.merge(observation.fields(nativeGateAt:CACurrentMediaTime())){_,new in new}
            }
            MacPlaybackDiagLogger.write(fields);cancelExperimentalAudioProof()
            return(nil,nil)
        }
        var attachment:MacMPVBackend.ExperimentalAudioAttachment?
        var ready=false
        var gateReason=launch.relay==nil ? "noVideoRelay":"noBoundProof"
        var takeDisposition:MPVStableVideoRangeRelay.ExperimentalAudioTakeDisposition?
        if let lease=experimentalAudioLease,let owner=experimentalAudioOwner,
           let relay=launch.relay,nativeRelay===relay,let plan=activePlan,
           experimentalAudioOrigin(plan:plan,mediaID:launch.mediaID,attempt:launch.attempt)==lease.origin {
            let result=relay.takeReadyExperimentalAudioResult(for:owner)
            takeDisposition=result.disposition
            gateReason=result.disposition.rawValue
            if let token=result.url {
                ready=true
                gateReason=MPVAudioStartupPrecheck.experimentalNativeAudioAttachmentEnabled ? "nativeInputNotEligible":"nativeAttachmentDisabled"
                if MPVAudioStartupPrecheck.experimentalNativeAudioAttachmentEnabled,let raw=launch.deferredPrimary,
                   launch.absoluteAudioDeadline==nil,confirmedReadyStartupAdmission(origin:lease.origin)?() ?? true {
                    let authorization=experimentalAudioAuthorization(origin:lease.origin,relay:relay,videoURL:launch.url)
                    attachment = .init(token:token,raw:raw,owner:owner,lease:lease,relay:relay,authorization:authorization)
                    gateReason="tokenTransferred"
                }
            }
        }else if experimentalAudioLease != nil,launch.relay != nil{
            gateReason="ownerChanged"
        }
        var fields:[String:Any]=["event":"experimentalAudioOwnerBoundProofC1","bvid":current?.bvid ?? "local",
            "mediaGeneration":launch.mediaID.uuidString,"nativeAttemptID":launch.attempt.uuidString,
            "preNativeEnqueueOpportunity":ready,"nativeTokenSubmitted":false,"nativeTokenTransferred":attachment != nil,
            "c1GateReason":gateReason]
        if let takeDisposition{fields["c1TakeDisposition"]=takeDisposition.rawValue}
        if let observation=experimentalAudioProofObservation,observation.attempt==launch.attempt{
            fields.merge(observation.fields(nativeGateAt:CACurrentMediaTime())){_,new in new}
        }
        MacPlaybackDiagLogger.write(fields)
        if attachment != nil {
            // Queue now owns the exact route. Do not cancel a completed tail
            // task whose final return may still be draining on MainActor.
            experimentalAudioPrepareTask=nil;experimentalAudioLease=nil;experimentalAudioOwner=nil
            experimentalAudioProofObservation=nil
        }else{cancelExperimentalAudioProof()}
        return(attachment,nil)
    }

    private func cancelNativePreparation(){
        referencePreparation?.retire();referencePreparation=nil
        cancelExperimentalAudioProof()
        cancelEarlyAudioRefresh()
        surfaceWaitTask?.cancel();surfaceWaitTask=nil
        disposeActiveBackupProbeLease()
        // The detached start may not have entered its cancellation handler yet.
        // Close only this still-pending relay now, not a submitted/retained one.
        if let op=relayStartOp {relayStartOp=nil;op.cancel();nativeRelay?.stop()}
        overlappedAudioDeliveryTask?.cancel();overlappedAudioDeliveryTask=nil
        relayStartTask?.cancel();relayStartTask=nil;audioPrecheckTask?.cancel();audioPrecheckTask=nil;audioLaunchTask?.cancel();audioLaunchTask=nil
    }
    private func stopRelay(next:MacNativeLaunchOwnership<PreparedNativeLaunch>.RestingPhase = .idle){
        if let attempt=nativeGeneration{catalog.cancelLiveCDNProbe(source:attempt)}
        nativeSession.reset(to:next)
        preNativeRetainedRound=nil
        cancelNativePreparation()
        nativeRelay?.stop();nativeRelay=nil
    }
    // A surface may attach after refresh finished; revalidate again at actual start.
    private func validateAudioRecoveryCDN()->Bool{
        let retained=activePlan?.audioContinuitySettings
        guard audioRecoveryCDNConfiguration != nil || retained != nil else{return true}
        guard audioRecoveryCDNConfiguration?.permits(.current()) ?? true,
            retained?.matchesCurrent() ?? true,
            retained == nil || activePlan?.manualManifest.map({PlayURLMediaExpiration.isReusable(expirationDate:$0.expiresAt)}) == true else{
            invalidateStartupTap("audioRefreshCDNChanged");pendingNativeURL=nil
            stopRelay(next:.terminal);ready=false;loadingPlayback=false;playbackIssue=CatalogError.changedScope.localizedDescription
            return false
        }
        return true
    }
    private func experimentalCompatiblePlan(_ plan:MacDeclaredPlaybackPlan,mediaID:UUID,attempt:UUID)
        ->(MacDeclaredPlaybackPlan, @Sendable ()->Bool)? {
        guard MPVAudioStartupPrecheck.experimentalCompatibleHedgeEnabled,
              generation==mediaID,nativeGeneration==attempt,audioRefreshHadGenuineExhaustion,
              audioRecoveryRefreshAttempts==1,audioRecoveryCompatibilityAttempts==0,!compatibilityPrecheckSpent,
              !editingSeek,!plan.usesAudioCompatibilityFallback,
              plan.networkSelection.isAutomatic,plan.scope.networkClass=="wifi",!plan.scope.isUnknown,
              !NetworkPathSnapshot.shared.usesCellular,!NetworkPathSnapshot.shared.isLowDataModeEnabled,
              NetworkPathSnapshot.shared.networkUnavailable != true,
              let movie=current,!movie.isPGC,let cid=currentCID,let tap=startupTapIntent,!tap.measurementOnly,
              tap.matches(bvid:movie.bvid,cid:cid,now:CACurrentMediaTime()),
              let manifest=plan.manualManifest,manifest.bvid==movie.bvid,manifest.cid==cid,
              PlayURLMediaExpiration.isReusable(expirationDate:manifest.expiresAt),catalog.isCurrentSelection(plan)
        else{return nil}
        let cdn=audioRecoveryCDNConfiguration ?? plan.networkSelection
        guard cdn.permits(.current()),
              let candidate=catalog.compatibilityAudioRecoveryPlan(movie:movie,cid:cid,original:plan,
                excludedAudioURLs:audioRecoveryFailedURLs,cdnConfiguration:cdn),
              candidate.usesAudioCompatibilityFallback,candidate.audioProbePrefixBytes>1,
              Set(candidate.audioCandidates).isDisjoint(with:plan.audioCandidates)
        else{return nil}
        let accountStore=catalog.account
        let authorization:@Sendable ()->Bool={
            guard plan.scope.isCurrent(),plan.networkSelection == .current(),plan.streamSource == .stored(),
                  !NetworkPathSnapshot.shared.usesCellular,!NetworkPathSnapshot.shared.isLowDataModeEnabled,
                  NetworkPathSnapshot.shared.networkUnavailable != true,
                  PlayURLMediaExpiration.isReusable(expirationDate:manifest.expiresAt) else{return false}
            let auth=accountStore.requestAccountScope(for:.playback,multiAccountEnabled:true,guestModeEnabled:false).credential
            return auth.accountMID==plan.accountMID && auth.version==plan.credentialVersion
        }
        // Same existing speculative budget as the later native-pending
        // compatibility path. Reserve now, not after an asynchronous result.
        guard MacAudioCompatibilityRecoveryBudget.reservePrecheck(&compatibilityPrecheckSpent) else{return nil}
        return (candidate,authorization)
    }
    private func startNativeIfReady(){
        guard audioRecoveryRefreshTask==nil,nativeSession.canStart else { return }
        // A submitted engine owns its relay until explicit shutdown/replacement.
        // A CDN setting change affects future starts, not same-surface reattachment.
        if nativeSession.submittedAttempt != nil { return }
        guard validateAudioRecoveryCDN() else { return }
        if nativeGeneration != nil {
            submitPreparedNativeIfReady()
            return
        }
        if nativeSession.waitingForSurface {
            guard let view=nativeSurface,view.window != nil else { return }
            let rect=view.convertToBacking(view.bounds)
            guard MacMPVMetalHostView.pixelSize(width:rect.width,height:rect.height) != nil else { return }
        }
        guard let url=pendingNativeURL else { return }
        if let plan=activePlan,!catalog.isCurrentSelection(plan){playbackIssue=CatalogError.changedScope.localizedDescription;loadingPlayback=false;nativeSession.reset(to:.terminal);return}
        let mediaID=generation,attempt=UUID()
        guard nativeSession.begin(attempt) else{return};nativeStage="打开媒体"
        preflightJoinTelemetry = MacPreflightJoinTelemetry(attempt: attempt)
        if let view=nativeSurface,view.window != nil {
            native.prewarmHandle(layer:view.metalLayer,
                forceHardwareDecode:activePlan?.requiresHardwareDecode ?? true,
                isLocal:url.isFileURL,generation:attempt)
        }
        preNativeAudioRound=1
        if let intent=startupTapIntent{
            startupTapAttempt=StartupTapMeasurementLedger.shared.beginAttempt(intent,bvid:current?.bvid ?? "")
            startupStage("prepareMs")
        }
        let pendingTrap=pendingPreNativeTrapSingleOpen
        pendingPreNativeTrapSingleOpen=nil
        if let pendingTrap,pendingTrap.mediaID==mediaID,pendingTrap.variantID==activePlan?.variant.id,
           startupTapIntent?.measurementOnly==false,let newTapAttempt=startupTapAttempt {
            preNativeTrapSingleOpenAllowed=(mediaID:mediaID,variantID:pendingTrap.variantID,tapAttemptID:newTapAttempt)
        } else {
            preNativeTrapSingleOpenAllowed=nil
        }
        var experimentalOrigin:HLSVerifiedStartupPrefix.MacWinnerOrigin?
        let createsInitialAudioPrecheck=audioPrecheckTask==nil
        // One actual shared Mac-reference owner for the initial ordinary
        // signed DASH attempt. Existing transferred recovery prechecks keep
        // their original ownership (never start another producer).
        if referenceRecovery?.mediaID != mediaID {referenceRecovery?.retire();referenceRecovery=nil}
        if let plan=activePlan,plan.variant.videoStream != nil,plan.expectsExternalAudio,
           createsInitialAudioPrecheck,let manifest=plan.manualManifest,
           SharedDeclaredPlaybackNetworkSelection.supportsMacSelection(plan.networkSelection.preference),
           !MPVAudioStartupPrecheck.experimentalCompatibleHedgeEnabled,
           let movie=current,let cid=currentCID,manifest.bvid==movie.bvid,manifest.cid==cid,
           (referenceRecovery != nil || (recoveryAttemptCount==0 && audioRecoveryRefreshAttempts==0 && audioRecoveryCompatibilityAttempts==0)) {
            if referenceRecovery==nil {referenceRecovery=SharedReferenceDASHRecoveryOwner(mediaID:mediaID,movie:movie,cid:cid,catalog:catalog)}
            referencePreparation=SharedReferenceDASHPreparation(plan:plan,mediaID:mediaID,attempt:attempt,nativeAttempt:.desktop(attempt))
        }else{referencePreparation=nil}
        if let plan=activePlan,SharedReferenceDASHPreparation.isSingleProgressive(plan) {
            if referenceRecovery==nil,let movie=current,let cid=currentCID {
                referenceRecovery=SharedReferenceDASHRecoveryOwner(mediaID:mediaID,movie:movie,cid:cid,catalog:catalog)
            }
            let reference=SharedReferenceDASHPreparation(plan:plan,mediaID:mediaID,attempt:attempt,nativeAttempt:.desktop(attempt))
            let exactOwner=generation==mediaID && nativeSession.ownsPreparation(attempt) && catalog.isCurrentSelection(plan)
                && plan.manualManifest?.bvid==current?.bvid && plan.manualManifest?.cid==currentCID
            guard case .submit(let selected)=reference.prepareProgressive(video:url,ownerCurrent:exactOwner) else{
                reference.retire();stopRelay(next:.terminal);loadingPlayback=false
                playbackIssue=CatalogError.changedScope.localizedDescription;return
            }
            referencePreparation=reference
            stagePreparedNative(url:selected.video,relay:nil,mediaID:mediaID,attempt:attempt,audio:nil,fallback:nil,
                deferredInitialPrimary:nil,backupProbeLease:nil)
            return
        }
        if let plan=activePlan,plan.expectsExternalAudio,createsInitialAudioPrecheck {
            experimentalOrigin=experimentalAudioSpentMediaID==mediaID ? nil:experimentalAudioOrigin(plan:plan,mediaID:mediaID,attempt:attempt,recordDecision:true)
            if experimentalOrigin != nil{
                experimentalAudioSpentMediaID=mediaID
                experimentalAudioProofObservation = .init(attempt:attempt,startedAt:CACurrentMediaTime())
            }
        }
        let singleOpenEnabled=MPVAudioStartupPrecheck.experimentalSingleOpenAudioEnabled
        let wantsSingleOpen=singleOpenEnabled && experimentalOrigin != nil && (referencePreparation != nil
            ? permitsReferenceOpenAudioPreflight(experimentalOrigin):permitsSingleOpenAudioForeground())
        @MainActor func beginInitialAudioPrecheck(openAudio:(relay:MPVStableVideoRangeRelay,reservation:MPVStableVideoRangeRelay.OpenAudioReservation)?=nil) {
            guard let plan=activePlan,plan.expectsExternalAudio,audioPrecheckTask==nil else{return}
            let captured=singleOpenEnabled ? nil:experimentalOrigin
            let compatible=singleOpenEnabled ? nil:experimentalCompatiblePlan(plan,mediaID:mediaID,attempt:attempt)
            if let reference=referencePreparation {
                audioPrecheckTask=reference.beginAudio(verifiedWinnerOrigin:captured,compatiblePlan:compatible?.0,
                    compatibleAuthorization:compatible?.1,openAudio:openAudio,overlapsVideoLoad:true)
            }else{
                audioPrecheckTask=Task.detached(priority:.userInitiated){
                    await MacAudioPrecheckAdapter.run(plan,mediaID:mediaID,attempt:attempt,audioRound:1,verifiedWinnerOrigin:captured,
                        compatiblePlan:compatible?.0,compatibleAuthorization:compatible?.1,openAudio:openAudio)
                }
            }
        }
        if !wantsSingleOpen{beginInitialAudioPrecheck()}
        guard let plan=activePlan,let stream=plan.variant.videoStream else{
            beginInitialAudioPrecheck()
            launchNative(url:url,relay:nil,mediaID:mediaID,attempt:attempt);return
        }
        let accountScope=(plan.accountMID.map(String.init) ?? "guest")+"|"+String(plan.credentialVersion)
        var excluded=confirmedUnplayableVideoURLs
        if let movie=current,let cid=currentCID {
            let key=MPVChainFailedVideoURLMemory.Key.make(bvid:movie.bvid,cid:cid,videoStream:stream,
                accountScope:accountScope,networkGeneration:plan.scope.networkGeneration)
            excluded.formUnion(chainFailedVideoURLMemory.urls(for:key))
        }
        let eligible=SharedReferenceDASHPreparation.orderedVideoCandidates(preferred:url,plan:plan,excluded:excluded)
        guard let preferred=eligible.first else{
            stopRelay(next:.terminal)
            playbackIssue="没有其他可用的已声明视频线路。";loadingPlayback=false;return
        }
        let resolution=SharedReferenceDASHPreparation.resolveScope(plan:plan,preferred:preferred,sessionID:attempt.uuidString,excluded:excluded)
        guard case .success(let scope)=resolution else{
            stopRelay(next:.terminal)
            playbackIssue="视频线路未通过中继身份校验。";loadingPlayback=false;return
        }
        guard MPVStableVideoRangeRelayPolicy.stored() else{
            beginInitialAudioPrecheck()
            relayStage="中继已关闭 · 直连"
            if let reference=referencePreparation,let recovery=referenceRecovery {
                launchReferencePreparation(reference,recovery:recovery,initialDirectURL:preferred,mediaID:mediaID,attempt:attempt,
                    deadline:CACurrentMediaTime()+Double(MPVStableVideoRangeRelayPolicy.preflightTimeoutNanoseconds)/1_000_000_000,
                    securityOwner:referenceSecurityOwner(plan))
            }else{launchNative(url:preferred,relay:nil,mediaID:mediaID,attempt:attempt)}
            return
        }
        let started=CACurrentMediaTime()
        let videoAuthorization:MPVVideoOpenRangeHandoff.Authorization? = {
            guard MPVVideoOpenRangeHandoff.enabled,NSApp.isActive,
                  MPVVideoOpenRangeHandoff.permitsPath(scope:plan.scope,selection:plan.networkSelection),
                  scope.approvedURLs.first?.absoluteString==preferred.absoluteString,!preferred.isPCDNOrMCDNURL,
                  !excluded.contains(preferred),
                  MPVVideoOpenRangeHandoff.signedURLHasReusableExpiry(preferred),
                  let accountMID=plan.accountMID,accountMID>0,
                  recoveryAttemptCount==0,
                  !manualSwitchPending,!editingSeek,!nativeResumePaused,
                  let movie=current,!movie.isPGC,let cid=currentCID,let manifest=plan.manualManifest,
                  manifest.bvid==movie.bvid,manifest.cid==cid,
                  let tap=startupTapIntent,!tap.measurementOnly,let measurement=startupTapAttempt,
                  (StartupTapMeasurementLedger.shared.isInitialAttempt(tap,attempt:measurement) || !excluded.isEmpty ||
                    audioRecoveryRefreshAttempts>0 || audioRecoveryCompatibilityAttempts>0),
                  StartupTapMeasurementLedger.shared.matches(tap,bvid:movie.bvid,cid:cid),
                  PlayURLMediaExpiration.isReusable(expirationDate:manifest.expiresAt) else{return nil}
            let account=catalog.account
            let securityOwner:@Sendable ()->Bool={
                let current=SharedDeclaredPlaybackNetworkSelection.current(),selection=plan.networkSelection
                guard current.mode==selection.mode,current.customHost==selection.customHost,
                      current.protocolFamily==selection.protocolFamily,current.excludeBiliMCDN==selection.excludeBiliMCDN,
                      current.allowSameOriginEstgMirrorAcceleration==selection.allowSameOriginEstgMirrorAcceleration,
                      plan.streamSource == .stored() else{return false}
                let auth=account.requestAccountScope(for:.playback,multiAccountEnabled:true,guestModeEnabled:false).credential
                return auth.accountMID==accountMID && auth.version==plan.credentialVersion && auth.isLoggedIn && auth.isPurposeEnabled
            }
            // The existing Mac tap already authorizes ordinary video
            // startup. If this initial common producer also claimed a new
            // READY audio grant, fence its video startup handoff with the
            // same ephemeral witness, not the long-lived route authority.
            let readyStartupAdmission:(@Sendable ()->Bool)?
            if experimentalOrigin != nil,let proof=plan.confirmedReadyStartupProof {
                guard let witness=catalog.makeConfirmedReadyStartupSecurityOwner(proof,ownerID:mediaID,
                    plan:plan,attempt:.desktop(attempt)) else{return nil}
                readyStartupAdmission=witness
            }else{readyStartupAdmission=nil}
            return SharedReferenceDASHPreparation.videoAuthorization(plan:plan,relayScope:scope,preferred:preferred,
                foregroundProof:true,securityOwner:securityOwner,startupAdmission:readyStartupAdmission)
        }()
        do{
            let relay=try SharedReferenceDASHPreparation.makeRelay(scope:scope,metricsID:attempt.uuidString,authorization:videoAuthorization)
            nativeRelay=relay;relayStage="中继探测"
            if wantsSingleOpen,(referencePreparation != nil ? permitsReferenceOpenAudioPreflight(experimentalOrigin):permitsSingleOpenAudioForeground()),let origin=experimentalOrigin {
                let openOwners:[MPVAudioRelayBindingExperiment.Owner]
                if referencePreparation != nil {
                    openOwners=SharedReferenceDASHPreparation.openAudioOwners(plan:plan,scope:relay.scope,attempt:.desktop(attempt),
                        foregroundProof:true,chainClean:true)
                }else{
                    openOwners=Array(plan.audioCandidates.prefix(MPVAudioStartupPrecheck.maxConcurrency)).reduce(into:[]){acc,candidate in
                        guard !acc.contains(where:{$0.relayScope.approvedURLs.first?.absoluteString==candidate.absoluteString}),
                              let owner=origin.bindingOwner(videoScope:relay.scope,winner:candidate) else{return}
                        acc.append(owner)
                    }
                }
                if let firstOwner=openOwners.first {
                    let life=HLSVerifiedStartupPrefix.MacWinnerLease(origin:origin)
                    let foreground=MacReadyAudioHandoffPolicy.PendingForegroundAdmission(requiresPresentationReady:referencePreparation != nil,
                        retirementNotification:referencePreparation != nil ? NSApplication.didResignActiveNotification:nil)
                    let ownerAllowed=experimentalAudioOwnerAuthorization(origin:origin,lateStrict:false)
                    let admissionAllowed=experimentalAudioOwnerAuthorization(origin:origin,lateStrict:true)
                    let readyAdmission=confirmedReadyStartupAdmission(origin:origin)
                    if let reserved=relay.reserveOpenAudioInitializations(owners:openOwners,
                        isCurrentOwner:{life.isLive && ownerAllowed()},
                        isCurrentAdmission:{foreground.isCurrent && admissionAllowed() && (readyAdmission?() ?? true) &&
                            !PlaybackEnvironment.current.isLowPowerModeEnabled && !PlaybackEnvironment.current.isThermallyConstrained}) {
                        experimentalAudioLease=life;experimentalAudioOwner=firstOwner;pendingReadyAudioAdmission=foreground
                        beginInitialAudioPrecheck(openAudio:(relay,reserved))
                    }else{life.discard();foreground.retire()}
                }
            }
            beginInitialAudioPrecheck() // no-op if the exact substituted task already exists
            // Match mobile: the immediate signed anchor Range opens the shared connection.
            // Schedule just this same operation ahead of the queued UI join;
            // it owns the original relay's cancellation and unchanged deadline.
            let reference=referencePreparation
            let startOp:Task<SharedRelayStartupExecution.Result,Never>
            if let reference {
                guard let operation=reference.beginVideo(relay) else{relay.stop();stopRelay(next:.terminal);return}
                startOp=operation
            }else{startOp=SharedRelayStartupExecution.launch(start:{try await relay.start()},stop:{relay.stop()})}
            relayStartOp=startOp
            if let reference,let recovery=referenceRecovery {
                launchReferencePreparation(reference,recovery:recovery,initialDirectURL:nil,mediaID:mediaID,attempt:attempt,
                    deadline:started+Double(MPVStableVideoRangeRelayPolicy.preflightTimeoutNanoseconds)/1_000_000_000,
                    securityOwner:referenceSecurityOwner(plan))
                return
            }
            let earlyAudioHandler=createsInitialAudioPrecheck && audioPrecheckTask != nil
                ? earlyTerminalAudioFirstHandler(plan:plan,relay:relay,mediaID:mediaID,attempt:attempt,
                    deadline:started+Double(MPVStableVideoRangeRelayPolicy.preflightTimeoutNanoseconds)/1_000_000_000)
                : nil
            let observedAudio=earlyAudioHandler != nil ? audioPrecheckTask:nil
            relayStartTask=Task{@MainActor [weak self] in
                guard let self else{startOp.cancel();observedAudio?.cancel();relay.stop();return}
                let joined:SharedRelayStartupExecution.Joined<MacAudioPrecheckResult>
                if let reference {
                    joined=await reference.collect(observeEarlyAudio:earlyAudioHandler != nil,
                        ownerCurrent:{self.generation==mediaID && self.nativeGeneration==attempt && self.nativeSession.ownsPreparation(attempt) && self.nativeRelay===relay},
                        onEarlyAudio:{result in earlyAudioHandler?(result) ?? .wait})
                }else{
                    joined=await SharedRelayStartupExecution.collect(video:startOp,audio:observedAudio,
                        boundary:.videoAdmissionFirst,stopOwnedVideo:{relay.stop()},
                        onEarlyAudio:{result in earlyAudioHandler?(result) ?? .wait})
                }
                guard case .video(let startResult,let joinedAudio)=joined else{return}
                let actorReturnAt=CACurrentMediaTime()
                let localURL=startResult.url
                guard !Task.isCancelled,self.generation==mediaID,self.nativeGeneration==attempt,
                      self.nativeSession.ownsPreparation(attempt),self.nativeRelay===relay else{relay.stop();return}
                if self.preflightJoinTelemetry?.attempt == attempt {
                    self.preflightJoinTelemetry?.videoWorkerDoneAt = startResult.workerDoneAt
                    self.preflightJoinTelemetry?.videoActorReturnAt = actorReturnAt
                }
                // Cleared only by the exact live join, before any synchronous
                // fallback, retained audio round or native submission.
                self.relayStartOp=nil
                guard self.catalog.isCurrentSelection(plan) else{self.loadingPlayback=false;self.playbackIssue=CatalogError.changedScope.localizedDescription;self.stopRelay(next:.terminal);return}
                let elapsed=Int((CACurrentMediaTime()-started)*1000)
                let observedEvidence=relay.startCandidateEvidenceSnapshot()
                let telemetrySnap=relay.telemetrySnapshot
                let hedgeDiagFields=telemetrySnap.hedgeTelemetry.diagFields
                let diagBVID=self.current?.bvid ?? "local"
                let diagTapID=self.startupTapIntent?.id.uuidString ?? "-"
                let diagTapAttemptID=self.startupTapAttempt?.uuidString ?? "-"
                let diagTapAt=self.startupTapIntent?.at
                let workerDoneAt=startResult.workerDoneAt
                let emitPreflightDiag: () -> Void = {
                    guard MacPlaybackDiagLogger.isEnabled else { return }
                    let probeRows=scope.approvedURLs.enumerated().compactMap { index,url -> [String:Any]? in
                        guard let observed=observedEvidence[url] else{return nil}
                        var row:[String:Any]=["index":index,"host":MPVStableVideoRangeRelay.strictCDNHostLabel(for:url.host),
                            "disposition":observed.disposition.rawValue,"reason":observed.reason]
                        if let ms=observed.elapsedMilliseconds { row["ms"]=ms }
                        if let code=observed.statusCode { row["status"]=code }
                        if let fields=observed.redirectDiagnostics {
                            // Rejected routes expose only the fixed public family,
                            // never a first label that could encode a peer address.
                            row["host"]=fields["sourcePublicFamily"] ?? "unknown"
                            for (key,value) in fields where row[key]==nil {row[key]=value}
                        }
                        return row
                    }
                    var payload:[String:Any]=["event":"relayPreflightV1","bvid":diagBVID,
                        "nativeAttemptID":attempt.uuidString,"tapID":diagTapID,"tapAttemptID":diagTapAttemptID,"totalMs":elapsed,"approvedCount":scope.approvedURLs.count,"cdnMode":plan.networkSelection.mode,
                        "probes":probeRows,"relayStarted":localURL != nil,
                        "state":telemetrySnap.startOutcome,"reason":telemetrySnap.fallbackReason,
                        "primary":telemetrySnap.primaryCDN,"selected":telemetrySnap.selectedCDN,
                        "validatorReject":telemetrySnap.validatorRejects]
                    for (key,value) in hedgeDiagFields { payload[key]=value }
                    if let diagTapAt, diagTapAt.isFinite {
                        if workerDoneAt >= diagTapAt { payload["workerDoneMs"]=(workerDoneAt-diagTapAt)*1000 }
                        if actorReturnAt >= diagTapAt { payload["actorReturnMs"]=(actorReturnAt-diagTapAt)*1000 }
                    }
                    if actorReturnAt >= workerDoneAt {
                        payload["workerToActorReturnMs"]=(actorReturnAt-workerDoneAt)*1000
                    }
                    MacPlaybackDiagLogger.write(payload)
                }
                if scope.isAutomaticSelection,plan.scope.isCurrent(),!plan.scope.isUnknown,
                   NetworkPathSnapshot.shared.networkUnavailable != true {
                    for entry in observedEvidence.values where entry.disposition == .confirmedUnplayable && entry.reason == "disallowedRedirect" {
                        MPVVideoRedirectHostAvoidance.shared.markAvoided(host: entry.url.host, scope: plan.scope, ttl: 180)
                    }
                }
                let evidence=observedEvidence
                if localURL==nil {
                    self.confirmedUnplayableVideoURLs.formUnion(evidence.values.filter{$0.disposition == .confirmedUnplayable}.map(\.url))
                    if scope.isAutomaticSelection,plan.scope.isCurrent(),!plan.scope.isUnknown,
                       NetworkPathSnapshot.shared.networkUnavailable != true {
                        for entry in evidence.values where entry.disposition == .confirmedUnplayable && entry.reason == "disallowedRedirect" {
                            PlaybackCDNRouteHealthStore.shared.record(
                                url: entry.url, scope: plan.scope, succeeded: false, isStartup: true,
                                slowStartup: false, startupMilliseconds: entry.elapsedMilliseconds,
                                nativeVideoLegToFirstObservedBodyMilliseconds: nil)
                        }
                    }
                }
                let cleanAlternate:()->SharedRelayStartupExecution.VideoAlternateCandidate<MacDeclaredPlaybackPlan>? = {
                    guard !self.ready,let replacement=plan.sameQualityCleanRedirectAlternative(excludingFailedURLs:self.confirmedUnplayableVideoURLs),
                          self.catalog.isCurrentSelection(replacement),let alternateURL=replacement.videoCandidates.first else{return nil}
                    return .init(payload:replacement,url:alternateURL)
                }
                let admission:SharedRelayStartupExecution.VideoRouteAdmission<MacDeclaredPlaybackPlan>
                if let reference {
                    admission=reference.resolveVideo(local:localURL,excluded:self.confirmedUnplayableVideoURLs,
                        ownerCurrent:self.catalog.isCurrentSelection(plan),cleanAlternate:cleanAlternate)
                }else{
                    admission=SharedRelayStartupExecution.resolveVideo(localURL:localURL,
                        pinnedAnchor:localURL.flatMap{relay.pinnedDeclaredVideoURL(for:$0)},approvedURLs:scope.approvedURLs,
                        evidence:evidence,excludedURLs:self.confirmedUnplayableVideoURLs,
                        isAutomaticSelection:scope.isAutomaticSelection,excludeBiliMCDN:plan.networkSelection.excludeBiliMCDN,
                        ownerCurrent:self.catalog.isCurrentSelection(plan),cleanAlternate:cleanAlternate)
                }
                switch admission {
                case .ready(let local):
                    self.relayStage="中继已接管 · \(elapsed) ms"
                    self.launchNative(url:local,relay:relay,mediaID:mediaID,attempt:attempt,joinedAudio:joinedAudio)
                    emitPreflightDiag()
                    return
                case .stale:
                    emitPreflightDiag()
                    self.loadingPlayback=false;self.playbackIssue=CatalogError.changedScope.localizedDescription
                    self.stopRelay(next:.terminal);return
                case .direct(let candidate):
                    emitPreflightDiag();relay.stop();self.nativeRelay=nil
                    self.relayStage="直连 · \(elapsed) ms";self.pendingNativeURL=candidate
                    self.selectedRoute = .selected(url:candidate)
                    self.launchNative(url:candidate,relay:nil,mediaID:mediaID,attempt:attempt,joinedAudio:joinedAudio)
                case .sameQualityAlternate(let replacement,let proof,let skippedDirect):
                    emitPreflightDiag();relay.stop();self.nativeRelay=nil
                    guard let alternateURL=replacement.videoCandidates.first else{return}
                    if self.experimentalAudioOwner != nil || self.experimentalAudioSpentMediaID == mediaID {
                        self.audioPrecheckTask?.cancel()
                        self.audioPrecheckTask = nil
                        self.cancelExperimentalAudioProof()
                        if self.experimentalAudioSpentMediaID == mediaID {
                            self.experimentalAudioSpentMediaID = nil
                        }
                    }
                    self.pendingPreNativeTrapSingleOpen = (mediaID: mediaID, variantID: replacement.variant.id)
                    self.relayStartTask = nil
                    self.nativeSession.reset(to:.idle)
                    self.activePlan = replacement
                    self.pendingNativeURL = alternateURL
                    self.selectedRoute = .selected(url: alternateURL)
                    self.relayStage = proof == .redirectTrap ? "重定向受限 · 同清晰度切换编码":"线路不可用 · 同清晰度切换编码"
                    MacPlaybackDiagLogger.write(["event":"relayDirectSkipTrap","bvid":self.current?.bvid ?? "unknown",
                        "reason":proof == .redirectTrap ? "disallowedRedirect" : (evidence[preferred]?.reason ?? "preflightExhausted"),
                        "decision":"sameQualityCleanAlternate","mediaGeneration":mediaID.uuidString,
                        "directCandidate":skippedDirect == nil ? "none" : "unverifiedMCDN",
                        "fromQuality":plan.variant.quality,"toQuality":replacement.variant.quality,
                        "fromCodec":plan.variant.codec ?? "unknown","toCodec":replacement.variant.codec ?? "unknown",
                        "videoHost":MPVStableVideoRangeRelay.strictCDNHostLabel(for: alternateURL.host)])
                    self.startNativeIfReady()
                    return
                case .terminal(let terminal):
                    emitPreflightDiag();relay.stop();self.nativeRelay=nil
                    let rejected=terminal.rejection
                    var fields:[String:Any]=["event":"videoPreflightRejected","bvid":self.current?.bvid ?? "local",
                        "nativeAttemptID":attempt.uuidString,"tapID":self.startupTapIntent?.id.uuidString ?? "-",
                        "tapAttemptID":self.startupTapAttempt?.uuidString ?? "-","reason":terminal.reason,
                        "disposition":rejected?.disposition.rawValue ?? "unknown","approvedCount":scope.approvedURLs.count,
                        "confirmedFailedCount":terminal.confirmedFailures.count,
                        "confirmedCoverage":terminal.hasCurrentConfirmedCoverage,
                        "cdnMode":plan.networkSelection.mode,"elapsedMs":elapsed]
                    if let code=rejected?.statusCode{fields["httpStatus"]=code}
                    MacPlaybackDiagLogger.write(fields)
                    self.recordTerminalStartupFailure("videoPreflightRejected: \(terminal.reason)")
                    self.pendingNativeURL=nil;self.stopRelay(next:.terminal)
                    if terminal.hasCurrentTransient {
                        self.relayStage="节点暂不可用";self.playbackIssue="当前线路暂不可用，请重试"
                    }else if terminal.hasCurrentConfirmedCoverage {
                        self.relayStage="确认节点不可用";self.playbackIssue="已确认不可播放的线路，未盲目重连。"
                    }else{
                        self.relayStage="线路校验未完成";self.playbackIssue="没有通过当前线路校验的可用地址，请重试。"
                    }
                    self.ready=false;self.loadingPlayback=false;return
                }
            }
            if !singleOpenEnabled,let origin=experimentalOrigin,let precheck=audioPrecheckTask {
                beginExperimentalAudioProof(origin:origin,precheck:precheck,relay:relay)
            }
        }catch{
            // This is a local listener failure, not signed route evidence.
            // Use the same scoped declaration admission as mobile; never score
            // the initializer failure or reopen an already excluded candidate.
            let directAdmission:SharedRelayStartupExecution.VideoRouteAdmission<Void>=SharedRelayStartupExecution.resolveVideo(
                localURL:nil,pinnedAnchor:nil,approvedURLs:scope.approvedURLs,evidence:[:],
                excludedURLs:confirmedUnplayableVideoURLs,isAutomaticSelection:scope.isAutomaticSelection,
                excludeBiliMCDN:plan.networkSelection.excludeBiliMCDN,
                ownerCurrent:generation==mediaID && nativeGeneration==attempt && nativeSession.ownsPreparation(attempt)
                    && catalog.isCurrentSelection(plan),cleanAlternate:{nil})
            guard case .direct(let declared)=directAdmission else{
                guard generation==mediaID,nativeGeneration==attempt else{return}
                self.stopRelay(next:.terminal);self.loadingPlayback=false;self.ready=false
                self.relayStage="线路校验未完成";self.playbackIssue="没有通过当前线路校验的可用地址，请重试。";return
            }
            beginInitialAudioPrecheck()
            relayStage="中继不可用 · 直连";pendingNativeURL=declared;selectedRoute = .selected(url:declared)
            if let reference=referencePreparation,let recovery=referenceRecovery {
                launchReferencePreparation(reference,recovery:recovery,initialDirectURL:declared,mediaID:mediaID,attempt:attempt,
                    deadline:CACurrentMediaTime()+Double(MPVStableVideoRangeRelayPolicy.preflightTimeoutNanoseconds)/1_000_000_000,
                    securityOwner:referenceSecurityOwner(plan))
            }else{launchNative(url:declared,relay:nil,mediaID:mediaID,attempt:attempt)}
        }
    }
    private func referenceSecurityOwner(_ plan:MacDeclaredPlaybackPlan)->@Sendable ()->Bool {
        let account=catalog.account
        return {
            let current=SharedDeclaredPlaybackNetworkSelection.current(),selection=plan.networkSelection
            guard current.mode==selection.mode,current.customHost==selection.customHost,
                  current.protocolFamily==selection.protocolFamily,current.excludeBiliMCDN==selection.excludeBiliMCDN,
                  current.allowSameOriginEstgMirrorAcceleration==selection.allowSameOriginEstgMirrorAcceleration,
                  plan.streamSource == .stored() else{return false}
            let auth=account.requestAccountScope(for:.playback,multiAccountEnabled:true,guestModeEnabled:false).credential
            return auth.accountMID==plan.accountMID && auth.version==plan.credentialVersion && auth.isLoggedIn && auth.isPurposeEnabled
        }
    }
    private func launchReferencePreparation(_ reference:SharedReferenceDASHPreparation,recovery:SharedReferenceDASHRecoveryOwner,
        initialDirectURL:URL?,mediaID:UUID,attempt:UUID,deadline:Double,securityOwner:@escaping @Sendable ()->Bool) {
        let loadID=playURLLoadCoordinator.activeLoadID
        let ownerCurrent:@MainActor @Sendable(MacDeclaredPlaybackPlan)->Bool={[weak self,weak recovery] plan in
            guard let self,let recovery,self.referenceRecovery===recovery,self.generation==mediaID,
                  self.nativeSession.ownsPreparation(attempt),self.playURLLoadCoordinator.owns(loadID),
                  self.current?.bvid==recovery.movie.bvid,self.currentCID==recovery.cid,
                  let active=self.activePlan,MacEarlyAudioRefreshOwnership.matchesPlanIdentity(active,plan,compatibility:plan.usesAudioCompatibilityFallback),
                  self.catalog.isCurrentSelection(plan),!self.editingSeek,!self.manualSwitchPending else{return false}
            return true
        }
        relayStartTask=Task{@MainActor [weak self,weak recovery] in
            guard let self,let recovery else{reference.retire();return}
            do{
                let executionOutcome=try await reference.executeAllowingAudioOverlap(recovery:recovery,initialDirectURL:initialDirectURL,
                    initialExcludedVideo:self.confirmedUnplayableVideoURLs,relaySessionID:attempt.uuidString,metricsID:attempt.uuidString,
                    deadline:deadline,ownerCurrent:ownerCurrent,foregroundProof:{
                        self.startupTapIntent.map{!$0.measurementOnly && $0.matches(bvid:recovery.movie.bvid,cid:recovery.cid,now:CACurrentMediaTime())}==true
                            && NSApp.isActive && !self.nativeResumePaused
                    },securityOwner:securityOwner,nativeOwner:{relay in
                        self.preNativeAudioRoundOwner(mediaID:mediaID,attempt:attempt,relay:relay)
                    },onPlanCommit:{old,next in
                        guard ownerCurrent(old),let url=next.videoCandidates.first else{return false}
                        self.cancelExperimentalAudioProof()
                        self.activePlan=next;self.pendingNativeURL=url;self.selectedRoute = .selected(url:url)
                        self.audioRecoveryRefreshAttempts=recovery.refreshAttempts
                        self.audioRecoveryCompatibilityHistory=recovery.compatibilityHistory
                        self.audioRecoveryFailedURLs=recovery.failedURLs
                        self.audioRefreshHadGenuineExhaustion=recovery.refreshHadGenuineExhaustion
                        self.nativeStage="共享取流恢复";return true
                    },onRound:{round in
                        self.referencePreparation=round;self.preNativeAudioRound=round.roundNumber
                    },onRelay:{relay in
                        self.nativeRelay=relay
                    },onVideoFailures:{failed in self.confirmedUnplayableVideoURLs.formUnion(failed)})
                switch executionOutcome {
                case .prepared(let prepared):
                    guard ownerCurrent(prepared.owner.plan),!Task.isCancelled else{prepared.owner.retire();return}
                    self.relayStartOp=nil;self.referencePreparation=prepared.owner
                    self.nativeRelay=prepared.relay;self.audioPrecheckTask=prepared.owner.audioTask
                    self.preNativeAudioRound=prepared.owner.roundNumber
                    self.relayStage=prepared.anchor != nil ? "中继已接管":"直连"
                    self.emitReferenceRelayPreflightDiag(relay:prepared.relay,plan:prepared.owner.plan,attempt:attempt,
                        elapsedMs:prepared.videoElapsedMs,relayStarted:prepared.anchor != nil)
                    guard let plan=self.activePlan,plan.expectsExternalAudio,self.audioPrecheckTask != nil else{
                        prepared.owner.retire();self.loadingPlayback=false
                        self.playbackIssue=CatalogError.changedScope.localizedDescription;self.stopRelay(next:.terminal);return
                    }
                    await self.finishNativeAudioLaunch(url:prepared.selection.video,relay:prepared.relay,mediaID:mediaID,
                        attempt:attempt,plan:plan,round:prepared.owner.roundNumber,initialResult:prepared.audio,
                        recheckedCompatiblePlan:nil,preparedRound:prepared)
                case .videoReadyAwaitingAudio(let videoReady):
                    guard ownerCurrent(videoReady.owner.plan),!Task.isCancelled else{videoReady.owner.retire();return}
                    self.relayStartOp=nil;self.referencePreparation=videoReady.owner
                    self.nativeRelay=videoReady.relay;self.audioPrecheckTask=videoReady.audioTask
                    self.preNativeAudioRound=videoReady.owner.roundNumber
                    self.relayStage=videoReady.anchor != nil ? "中继已接管":"直连"
                    self.emitReferenceRelayPreflightDiag(relay:videoReady.relay,plan:videoReady.owner.plan,attempt:attempt,
                        elapsedMs:videoReady.videoElapsedMs,relayStarted:videoReady.anchor != nil)
                    guard let plan=self.activePlan,plan.expectsExternalAudio else{
                        videoReady.owner.retire();self.loadingPlayback=false
                        self.playbackIssue=CatalogError.changedScope.localizedDescription;self.stopRelay(next:.terminal);return
                    }
                    self.stagePreparedNative(url:videoReady.video,relay:videoReady.relay,mediaID:mediaID,attempt:attempt,
                        audio:nil,fallback:nil,deferredInitialPrimary:nil,backupProbeLease:nil,awaitingOverlappedAudio:true)
                    let overlapRound = videoReady.owner.roundNumber
                    self.overlappedAudioDeliveryTask?.cancel()
                    self.overlappedAudioDeliveryTask = Task { @MainActor [weak self] in
                        guard let self else { videoReady.owner.retire(); return }
                        let stillCurrent: () -> Bool = {
                            !Task.isCancelled && self.generation == mediaID && self.nativeGeneration == attempt
                                && self.preNativeAudioRound == overlapRound && self.catalog.isCurrentSelection(plan)
                        }
                        guard let checked = await videoReady.owner.awaitOwnedAudio(ownerCurrent: stillCurrent) else {
                            videoReady.owner.retire()
                            if videoReady.anchor == nil, let relay = videoReady.relay, self.nativeRelay === relay {
                                relay.stop(); self.nativeRelay = nil
                            }
                            return
                        }
                        guard stillCurrent() else {
                            checked.outcome.backupProbeLease?.dispose(); checked.openAudioProof?.discard()
                            videoReady.owner.retire()
                            if videoReady.anchor == nil, let relay = videoReady.relay, self.nativeRelay === relay {
                                relay.stop(); self.nativeRelay = nil
                            }
                            return
                        }
                        // If surface wasn't ready yet, hand off through the normal prepared path!
                        if self.nativeSession.preparedPayload(for: attempt) != nil {
                            _ = self.nativeSession.reprepare(for: attempt)
                            await self.finishNativeAudioLaunch(url: videoReady.video, relay: videoReady.relay,
                                mediaID: mediaID, attempt: attempt, plan: plan, round: overlapRound,
                                initialResult: checked, recheckedCompatiblePlan: nil, preparedRound: nil)
                            return
                        }
                        guard self.nativeSession.submittedAttempt == attempt else {
                            checked.outcome.backupProbeLease?.dispose(); checked.openAudioProof?.discard()
                            videoReady.owner.retire()
                            if videoReady.anchor == nil, let relay = videoReady.relay, self.nativeRelay === relay {
                                relay.stop(); self.nativeRelay = nil
                            }
                            return
                        }
                        await self.deliverOverlappedAudioToNative(videoReady: videoReady, plan: plan,
                            mediaID: mediaID, attempt: attempt, round: overlapRound, result: checked)
                    }
                }
            }catch{
                guard !Task.isCancelled,self.generation==mediaID,self.nativeSession.ownsPreparation(attempt) else{return}
                recovery.retire();self.recordTerminalStartupFailure("referencePreparationFailed")
                self.ready=false;self.loadingPlayback=false;self.pendingNativeURL=nil
                if let failure=error as? SharedReferenceDASHPreparation.Failure {
                    switch failure {
                    case .videoTerminal(_,let confirmed,let transient,_):
                        self.playbackIssue=transient ? "当前线路暂不可用，请重试":(confirmed ? "已确认无可用线路":"视频线路校验失败")
                    case .audioTerminal:self.playbackIssue=DASHAudioRecovery.exhausted
                    default:self.playbackIssue=CatalogError.changedScope.localizedDescription
                    }
                }else{self.playbackIssue=error.localizedDescription}
                self.stopRelay(next:.terminal)
            }
        }
    }

    private func emitReferenceRelayPreflightDiag(
        relay: MPVStableVideoRangeRelay?,
        plan: MacDeclaredPlaybackPlan,
        attempt: UUID,
        elapsedMs: Double?,
        relayStarted: Bool
    ) {
        guard MacPlaybackDiagLogger.isEnabled else { return }
        let snap = relay?.telemetrySnapshot
        let totalMs = elapsedMs.map { max(0, Int($0.rounded())) } ?? snap?.startElapsedMs ?? 0
        var payload: [String: Any] = [
            "event": "relayPreflightV1",
            "bvid": current?.bvid ?? "local",
            "nativeAttemptID": attempt.uuidString,
            "tapID": startupTapIntent?.id.uuidString ?? "-",
            "tapAttemptID": startupTapAttempt?.uuidString ?? "-",
            "totalMs": totalMs,
            "approvedCount": relay?.scope.approvedURLs.count ?? plan.videoCandidates.count,
            "cdnMode": plan.networkSelection.mode,
            "relayStarted": relayStarted,
        ]
        if let snap {
            payload["state"] = snap.startOutcome
            payload["reason"] = snap.fallbackReason
            payload["primary"] = snap.primaryCDN
            payload["selected"] = snap.selectedCDN
            payload["origin"] = snap.selectedCDN != "none" ? snap.selectedCDN : snap.primaryCDN
            payload["backup"] = snap.backupState
            payload["validatorReject"] = snap.validatorRejects
            if let backupHost = snap.backupHost { payload["backupHost"] = backupHost }
            if let backupReason = snap.backupReason { payload["backupReason"] = backupReason }
            for (key, value) in snap.hedgeTelemetry.diagFields {
                payload[key] = value
            }
        }
        MacPlaybackDiagLogger.write(payload)
    }

    /// Only the initial, owned audio probe may move its already-bounded fresh
    /// exact recovery ahead of video proof. The ordinary join remains the sole
    /// consumer unless this callback synchronously commits the recovery.
    private func earlyTerminalAudioFirstHandler(plan:MacDeclaredPlaybackPlan,relay:MPVStableVideoRangeRelay,
        mediaID:UUID,attempt:UUID,deadline:Double)->(@MainActor (MacAudioPrecheckResult)->SharedRelayStartupExecution.EarlyAudioAction)?{
        guard MacEarlyTerminalAudioFirstPolicy.enabled,
              generation==mediaID,nativeSession.ownsPreparation(attempt),nativeRelay===relay,
              audioLaunchTask==nil,preNativeAudioRound==1,audioRecoveryRefreshAttempts==0,
              audioRecoveryCompatibilityAttempts==0,recoveryAttemptCount==0,!plan.usesAudioCompatibilityFallback,
              plan.networkSelection.isAutomatic,plan.networkSelection.excludeBiliMCDN,
              plan.scope.networkClass=="wifi",!plan.scope.isUnknown,!NetworkPathSnapshot.shared.usesCellular,
              !NetworkPathSnapshot.shared.isLowDataModeEnabled,NetworkPathSnapshot.shared.networkUnavailable != true,
              MacDesktopResumeTransportPolicy.allowsActiveAudioTransport(
                resumePaused:nativeResumePaused,editingSeek:editingSeek,manualSwitchPending:manualSwitchPending),
              let movie=current,!movie.isPGC,let cid=currentCID,let tap=startupTapIntent,!tap.measurementOnly,
              tap.matches(bvid:movie.bvid,cid:cid,now:CACurrentMediaTime()),
              let manifest=plan.manualManifest,manifest.bvid==movie.bvid,manifest.cid==cid,
              PlayURLMediaExpiration.isReusable(expirationDate:manifest.expiresAt),catalog.isCurrentSelection(plan),
              MacRenditionKey(plan.variant) != nil,!plan.videoCandidates.isEmpty,
              !relay.scope.approvedURLs.isEmpty,
              relay.scope.approvedURLs.allSatisfy({url in plan.videoCandidates.contains(url) && !url.isPCDNOrMCDNURL}),
              relay.scope.sessionID==attempt.uuidString,
              relay.scope.accountScope==(plan.accountMID.map(String.init) ?? "guest")+"|"+String(plan.credentialVersion)
        else{return nil}
        let loadID=playURLLoadCoordinator.activeLoadID
        guard playURLLoadCoordinator.owns(loadID) else{return nil}
        return { [weak self] result in
            guard let self,!Task.isCancelled,self.generation==mediaID,self.nativeSession.ownsPreparation(attempt),
                  self.nativeRelay===relay,self.audioLaunchTask==nil,self.preNativeAudioRound==1,
                  self.playURLLoadCoordinator.owns(loadID),self.startupTapIntent==tap,
                  self.current?.bvid==movie.bvid,self.currentCID==cid,
                  self.audioRecoveryRefreshAttempts==0,self.audioRecoveryCompatibilityAttempts==0,self.recoveryAttemptCount==0,
                  self.audioRecoveryRefreshTask==nil,
                  MacDesktopResumeTransportPolicy.allowsActiveAudioTransport(
                    resumePaused:self.nativeResumePaused,editingSeek:self.editingSeek,
                    manualSwitchPending:self.manualSwitchPending,ready:self.ready),
                  self.activePlan.map({MacEarlyAudioRefreshOwnership.matchesPreparedPlan(plan,$0)})==true,
                  self.catalog.isCurrentSelection(plan),plan.scope.isCurrent(),
                  !NetworkPathSnapshot.shared.usesCellular,!NetworkPathSnapshot.shared.isLowDataModeEnabled,
                  NetworkPathSnapshot.shared.networkUnavailable != true,
                  PlayURLMediaExpiration.isReusable(expirationDate:manifest.expiresAt),
                  result.verifiedPlayableURLs.isEmpty,result.outcome.deferredInitialPrimary==nil,
                  result.outcome.audioFiles.isEmpty,(result.outcome.fallbackAudio ?? []).isEmpty,
                  result.compatiblePrepared==nil,result.consumedCompatibleProof==nil,result.committedCompatiblePlan==nil
            else{return .wait}
            let receipt=SharedAudioAttemptReceipt(admitted:plan.audioCandidates,scopedExcluded:plan.knownFailedAudioCandidates,
                confirmed:result.outcome.confirmedFailedURLs,redirects:result.outcome.confirmedRedirectFailures,
                unconfirmed:result.outcome.unconfirmedProbeURLs,diagnosticProbePlan:result.outcome.diagnosticProbePlan)
            let cdn=self.audioRecoveryCDNConfiguration ?? plan.networkSelection
            let budget=self.earlyAudioRefreshOwner.canStartOrConsume(attempt:attempt) &&
                MacAudioRefreshRecoveryBudget.allows(attempts:self.audioRecoveryRefreshAttempts,isLoading:self.audioRecoveryRefreshTask != nil,
                    current:self.catalog.isCurrentSelection(plan),automatic:cdn.permits(.current()),
                    networkUnavailable:NetworkPathSnapshot.shared.networkUnavailable==true,hasExactRepresentation:true)
            guard MacEarlyTerminalAudioFirstPolicy.allows(receipt:receipt,stream:plan.variant.audioStream,runnable:plan.audioCandidates,
                denied302:result.exactDenied302URLs,allUnavailable:result.outcome.allConfirmedUnavailable,
                ownerPreparing:self.nativeSession.ownsPreparation(attempt),ordinaryJoinStarted:self.audioLaunchTask != nil,
                exactContext:true,refreshBudgetAvailable:budget,now:CACurrentMediaTime(),deadline:deadline)
            else{return .wait}
            guard SharedRelayStartupExecution.shouldResolveEarlyAudio(videoJoinStarted:self.audioLaunchTask != nil,
                evidence:.exactRedirectRecoveryAuthorized) else{return .wait}
            // No suspension between eligibility and existing recovery's budget
            // reservation. Its owner transition cancels the obsolete video,
            // this observer, and the original precheck. Never score its cancel.
            self.audioPrecheckMilliseconds=result.outcome.elapsedMs
            var fields=result.candidates.payload
            fields.merge(["event":"audioPrecheck","audioRound":1,"bvid":movie.bvid,"nativeAttemptID":attempt.uuidString,
                "tapID":tap.id.uuidString,"tapAttemptID":self.startupTapAttempt?.uuidString ?? "-",
                "prefixBytes":plan.audioProbePrefixBytes,"selection":"exhausted","outcomeReason":"allConfirmedUnavailable",
                "elapsedMs":result.outcome.elapsedMs,"probed":result.outcome.probedCount,"skippedDead":result.outcome.skippedDeadCount,
                "fallbackCount":0,"earlyTerminalAudioFirst":true]){_,new in new}
            if let stream=plan.variant.audioStream {
                fields["plannedAudioStreamID"]=stream.id ?? -1;fields["plannedAudioCodec"]=stream.codecs ?? "unknown"
                fields["plannedAudioBitrate"]=stream.bandwidth ?? 0;fields["audioCompatibilityPlan"]=false
            }
            MacPlaybackDiagLogger.write(fields)
            result.outcome.backupProbeLease?.dispose()
            self.handleExternalAudioExhaustion(plan:plan,mediaID:mediaID,attempt:attempt,source:"earlyConfirmed302",receipt:receipt)
            // The existing handler may reject the recovery. In that case,
            // continue waiting for the original video (never cancel it here).
            return self.nativeRelay !== relay || !self.nativeSession.ownsPreparation(attempt)
                ? .ownerTransitioned : .wait
        }
    }

    /// Same media/native attempt, exact committed declaration and signed manifest.
    /// Used before/after a normal expiry recheck as well as at actual native take.
    private func matchesCommittedCompatiblePlan(_ committed:MacDeclaredPlaybackPlan,relay:MPVStableVideoRangeRelay?,mediaID:UUID,attempt:UUID)->Bool{
        guard let plan=activePlan else{return false}
        return generation==mediaID && nativeGeneration==attempt && nativeRelay===relay
            && !editingSeek && catalog.isCurrentSelection(plan)
            && MacEarlyAudioRefreshOwnership.matchesPreparedPlan(committed,plan,compatibility:true)
            && plan.manualManifest?.bvid==current?.bvid && plan.manualManifest?.cid==currentCID
    }
    private func launchNative(url:URL,relay:MPVStableVideoRangeRelay?,mediaID:UUID,attempt:UUID,
        recheckedCompatiblePlan:MacDeclaredPlaybackPlan?=nil,joinedAudio:MacAudioPrecheckResult?=nil){
        if let committed=recheckedCompatiblePlan,
           !matchesCommittedCompatiblePlan(committed,relay:relay,mediaID:mediaID,attempt:attempt){
            guard generation==mediaID,nativeGeneration==attempt else{return}
            stopRelay(next:.terminal);loadingPlayback=false;playbackIssue=DASHAudioRecovery.exhausted;return
        }
        if let plan=activePlan,plan.expectsExternalAudio{
            guard let precheck=audioPrecheckTask else{playbackIssue=DASHAudioRecovery.exhausted;loadingPlayback=false;stopRelay(next:.terminal);return}
            let round=preNativeAudioRound
            audioLaunchTask=Task{@MainActor [weak self] in
                var result:MacAudioPrecheckResult
                if let self,let reference=self.referencePreparation,reference.attempt==attempt,reference.roundNumber==round {
                    guard let owned=await reference.awaitOwnedAudio(ownerCurrent:{
                        self.generation==mediaID && self.nativeGeneration==attempt && self.nativeSession.ownsPreparation(attempt) && self.catalog.isCurrentSelection(plan)
                    }) else{
                        guard !Task.isCancelled,self.generation==mediaID,self.nativeGeneration==attempt,self.nativeSession.ownsPreparation(attempt) else{return}
                        self.referenceRecovery?.retire();self.loadingPlayback=false
                        self.playbackIssue=CatalogError.changedScope.localizedDescription;self.stopRelay(next:.terminal);return
                    }
                    result=owned
                }else if let joinedAudio {result=joinedAudio}
                else{result=await withTaskCancellationHandler{await precheck.value}onCancel:{precheck.cancel()}}
                guard let self else{result.outcome.backupProbeLease?.dispose();return}
                await self.finishNativeAudioLaunch(url:url,relay:relay,mediaID:mediaID,attempt:attempt,
                    plan:plan,round:round,initialResult:result,recheckedCompatiblePlan:recheckedCompatiblePlan)
            }
        }else{
            let preparation=SharedRelayStartupExecution.admitPreparation(video:url,
                ownerCurrent:generation==mediaID && nativeGeneration==attempt,
                audio:.direct(files:[],fallback:nil,expectsExternalAudio:activePlan?.expectsExternalAudio==true))
            guard case .submit(let selected)=preparation else{return}
            stagePreparedNative(url:selected.video,relay:relay,mediaID:mediaID,attempt:attempt,
                audio:selected.audioFiles.first,fallback:selected.fallbackAudio,deferredInitialPrimary:selected.deferredInitialPrimary,backupProbeLease:nil)
        }
    }
    /// One native audio presentation continuation; SharedReferenceDASHPreparation
    /// remains the only owner of route/precheck/recovery selection and final grant.
    /// Legacy paths may await audio; a true PreparedRound already owns its result.
    private func finishNativeAudioLaunch(url:URL,relay:MPVStableVideoRangeRelay?,mediaID:UUID,attempt:UUID,
        plan:MacDeclaredPlaybackPlan,round:Int,initialResult:MacAudioPrecheckResult,
        recheckedCompatiblePlan:MacDeclaredPlaybackPlan?,preparedRound:SharedReferenceDASHPreparation.PreparedRound?=nil) async {
        var result=initialResult
        var sharedPreparedReceipt=preparedRound?.receipt
        let audioActorReturnAt=CACurrentMediaTime()
        guard !Task.isCancelled,self.generation==mediaID,self.nativeGeneration==attempt,
              self.preNativeAudioRound==round else{
            result.outcome.backupProbeLease?.dispose();return
        }
        if let preparedRound {
            // A replaced/retired round may share a native attempt identifier.
            // Never terminate the new owner on an obsolete audio continuation.
            guard self.referencePreparation===preparedRound.owner,
                  self.nativeSession.ownsPreparation(attempt) else{
                result.outcome.backupProbeLease?.dispose();result.openAudioProof?.discard();return
            }
            guard preparedRound.owner.attempt==attempt,preparedRound.owner.mediaID==mediaID,
                  preparedRound.owner.roundNumber==round,preparedRound.relay===relay,
                  preparedRound.selection.video==url else{
                result.outcome.backupProbeLease?.dispose();result.openAudioProof?.discard()
                self.stopRelay(next:.terminal);self.loadingPlayback=false
                self.playbackIssue=CatalogError.changedScope.localizedDescription;return
            }
        }
        if self.preflightJoinTelemetry?.attempt == attempt {
            self.preflightJoinTelemetry?.audioWorkerDoneAt = result.workerDoneAt
            self.preflightJoinTelemetry?.audioActorReturnAt = audioActorReturnAt
        }
        guard self.catalog.isCurrentSelection(plan) else{
            result.outcome.backupProbeLease?.dispose()
            self.loadingPlayback=false;self.playbackIssue=CatalogError.changedScope.localizedDescription;self.stopRelay(next:.terminal);return
        }
        // Keep the committed declaration even when normal precheck
        // replaces the expired proof. No new proof can be supplied
        // by the recheck, and the original plan must still own it.
        let committedCompatiblePlan=recheckedCompatiblePlan ?? result.committedCompatiblePlan
        if let committed=committedCompatiblePlan {
            guard self.matchesCommittedCompatiblePlan(committed,relay:relay,mediaID:mediaID,attempt:attempt),
                  MacEarlyAudioRefreshOwnership.matchesPreparedPlan(committed,plan,compatibility:true),
                  recheckedCompatiblePlan == nil || result.consumedCompatibleProof == nil else{
                result.outcome.backupProbeLease?.dispose()
                self.loadingPlayback=false;self.playbackIssue=DASHAudioRecovery.exhausted
                self.stopRelay(next:.terminal);return
            }
        }
        // A newly opened video Relay/surface may have consumed the
        // one-second proof lifetime. Retire the held proof, then use
        // the normal committed same-spec precheck once, not a stale
        // synthetic success or another speculative hedge.
        if let proof=result.consumedCompatibleProof {
            guard committedCompatiblePlan != nil,
                  plan.audioCandidates.contains(proof.url) else{
                self.loadingPlayback=false;self.playbackIssue=DASHAudioRecovery.exhausted
                self.stopRelay(next:.terminal);return
            }
            if !proof.isFresh {
                result.outcome.backupProbeLease?.dispose();self.cancelExperimentalAudioProof()
                MacPlaybackDiagLogger.write(["event":"audioCompatibleHedgeExpired","mediaGeneration":mediaID.uuidString,
                    "nativeAttemptID":attempt.uuidString])
                sharedPreparedReceipt=nil
                result=await MacAudioPrecheckAdapter.run(plan,mediaID:mediaID,attempt:attempt,audioRound:round)
                let recheckActorReturnAt=CACurrentMediaTime()
                guard !Task.isCancelled,self.generation==mediaID,self.nativeGeneration==attempt,self.preNativeAudioRound==round else{
                    result.outcome.backupProbeLease?.dispose();return
                }
                if self.preflightJoinTelemetry?.attempt == attempt {
                    self.preflightJoinTelemetry?.audioWorkerDoneAt = result.workerDoneAt
                    self.preflightJoinTelemetry?.audioActorReturnAt = recheckActorReturnAt
                }
                guard let committed=committedCompatiblePlan,
                      self.matchesCommittedCompatiblePlan(committed,relay:relay,mediaID:mediaID,attempt:attempt),
                      result.consumedCompatibleProof == nil else{
                    result.outcome.backupProbeLease?.dispose()
                    self.loadingPlayback=false;self.playbackIssue=DASHAudioRecovery.exhausted
                    self.stopRelay(next:.terminal);return
                }
            }
        }
        if let retained=self.preNativeRetainedRound,
           !self.validatesPreNativeRetention(retained,relay:relay,localURL:url) {
            result.outcome.backupProbeLease?.dispose()
            if committedCompatiblePlan != nil {
                self.stopRelay(next:.terminal);self.loadingPlayback=false
                self.playbackIssue=DASHAudioRecovery.exhausted
            }else{self.restartInvalidPreNativeRetention(mediaID:mediaID,attempt:attempt)}
            return
        }
        let audioReceipt=sharedPreparedReceipt ?? SharedReferenceDASHPreparation.audioReceipt(plan,result)
        let ownerCurrent = !Task.isCancelled && self.generation==mediaID && self.nativeGeneration==attempt
                && self.preNativeAudioRound==round && self.catalog.isCurrentSelection(plan)
        let preparation:SharedRelayStartupExecution.PreparationAdmission
        if let preparedRound {
            // If compatibility proof recheck suspended, all exact ownership
            // must still hold. Do not fall back to the old independent audio
            // preparation path when the shared grant has been superseded.
            guard ownerCurrent,self.referencePreparation===preparedRound.owner,
                  self.nativeSession.ownsPreparation(attempt),self.nativeRelay===relay else{
                result.outcome.backupProbeLease?.dispose();result.openAudioProof?.discard();return
            }
            preparation=preparedRound.owner.prepare(video:url,receipt:audioReceipt,ownerCurrent:true)
        }else if let reference=self.referencePreparation,reference.attempt==attempt,reference.roundNumber==round {
            preparation=reference.prepare(video:url,receipt:audioReceipt,ownerCurrent:ownerCurrent)
        }else{
            preparation=SharedRelayStartupExecution.admitPreparation(video:url,ownerCurrent:ownerCurrent,
                audio:.prechecked(result.outcome,receipt:audioReceipt))
        }
        if case .stale=preparation {
            result.outcome.backupProbeLease?.dispose()
            result.openAudioProof?.discard()
            guard self.generation==mediaID,self.nativeGeneration==attempt,!Task.isCancelled else{return}
            self.stopRelay(next:.terminal);self.loadingPlayback=false
            self.playbackIssue=CatalogError.changedScope.localizedDescription;return
        }
        var singleOpenDiagPayload: [String: Any]?
        if let reservation=result.openAudioReservation {
            let published = publishOpenAudioIfEligible(
                result: result, videoURL: url, relay: relay, plan: plan, mediaID: mediaID, attempt: attempt,
                deferredPrimary: preparation.selection?.deferredInitialPrimary, audioReceipt: audioReceipt,
                stopsRelayOnFailure: preparedRound?.anchor == nil, checksPinnedVideoURL: true)
            let winningIndex=result.openAudioProof.flatMap{reservation.candidateIndex(for:$0.source)} ?? -1
            singleOpenDiagPayload=["event":"audioSingleOpenInitializerV1","mediaGeneration":mediaID.uuidString,
                "nativeAttemptID":attempt.uuidString,"winnerProof":result.openAudioProof != nil,
                "published":published,"candidateIndex":winningIndex,"reservedCount":reservation.slots.count,
                "initializerBytes":result.openAudioProof?.receivedInitializationBytes ?? 0]
        }
        self.audioRecoveryFailedURLs.formUnion(audioReceipt.exactFailedURLs)
        audioPrecheckMilliseconds=result.outcome.elapsedMs
        let diagBVID=self.current?.bvid ?? "local"
        let diagTapID=self.startupTapIntent?.id.uuidString ?? "-"
        let diagTapAttemptID=self.startupTapAttempt?.uuidString ?? "-"
        let emitAudioPrecheckDiags: () -> Void = {
            if let singleOpenDiagPayload { MacPlaybackDiagLogger.write(singleOpenDiagPayload) }
            if result.outcome.compatibleHedgeStarted {
                MacPlaybackDiagLogger.write(["event":"audioCompatibleHedgeResult","mediaGeneration":mediaID.uuidString,
                    "nativeAttemptID":attempt.uuidString,"proofReady":result.compatiblePrepared != nil,
                    "primaryExhausted":result.outcome.allConfirmedUnavailable])
            }
            let selectionLabel=result.outcome.allConfirmedUnavailable ? "exhausted" : (result.outcome.deferredInitialPrimary != nil ? "deferredInitialPrimary" : (result.outcome.audioFiles.isEmpty ? "deferred" : (result.outcome.lastFailureReason=="initializerUnconfirmedLegacySync" ? "legacySync":"sync")))
            var fields=result.candidates.payload
            fields.merge(["event":"audioPrecheck","audioRound":round,"bvid":diagBVID,"nativeAttemptID":attempt.uuidString,"tapID":diagTapID,"tapAttemptID":diagTapAttemptID,
                "prefixBytes":plan.audioProbePrefixBytes,"requestProfile":"declaredGETRangeFromZeroIdentityMobileUABiliOriginRefererNoCredentials","selection":selectionLabel,"elapsedMs":result.outcome.elapsedMs,
                "probed":result.outcome.probedCount,"skippedDead":result.outcome.skippedDeadCount,
                "fallbackCount":result.outcome.fallbackAudio?.count ?? 0,"outcomeReason":result.outcome.allConfirmedUnavailable ? "allConfirmedUnavailable" : (selectionLabel == "deferred" ? "unresolved" : "selected")]){_,new in new}
            if let stream=plan.variant.audioStream {
                fields["plannedAudioStreamID"]=stream.id ?? -1
                fields["plannedAudioCodec"]=stream.codecs ?? "unknown"
                fields["plannedAudioBitrate"]=stream.bandwidth ?? 0
                fields["audioCompatibilityPlan"]=plan.usesAudioCompatibilityFallback
            }
            if let firstByteMs=result.outcome.primaryFirstByteMs { fields["primaryFirstByteMs"]=firstByteMs }
            if let completeBytesMs=result.outcome.primaryCompletePrefixMs { fields["primaryCompletePrefixMs"]=completeBytesMs }
            fields["preparationAdmission"]=preparation.diagnosticLabel
            MacPlaybackDiagLogger.write(fields)
        }
        if self.referencePreparation==nil {
            recordAudioAvoidance(plan: plan, result: result, audioReceipt: audioReceipt)
        }
        guard case .submit(let selected)=preparation else {
            emitAudioPrecheckDiags()
            result.outcome.backupProbeLease?.dispose()
            self.handleExternalAudioExhaustion(
                plan: plan, mediaID: mediaID, attempt: attempt,
                source: audioRecoveryFailureSource(for: preparation), receipt: audioReceipt,
                hedgePreparation: result.compatiblePrepared)
            return
        }
        let deferredPrimary=selected.deferredInitialPrimary
        let audio=selected.audioFiles.first
        let fallback=selected.fallbackAudio ?? []
        let openRawAuthorization:(@Sendable ()->Bool)?
        if result.openAudioReservation != nil {
            guard let authorization = makeOpenRawAuthorization(
                result: result, plan: plan, submitted: [audio, deferredPrimary].compactMap { $0 } + fallback,
                audioReceipt: audioReceipt)
            else {
                emitAudioPrecheckDiags()
                result.outcome.backupProbeLease?.dispose();self.stopRelay(next:.terminal)
                self.loadingPlayback=false;self.playbackIssue=CatalogError.changedScope.localizedDescription;return
            }
            openRawAuthorization=authorization
        }else{openRawAuthorization=nil}
        self.activeBackupProbeLease=result.outcome.backupProbeLease
        // Preserve non-nil fallback sentinel even for a single playable primary: decoded audio must be verified.
        self.stagePreparedNative(url:selected.video,relay:relay,mediaID:mediaID,attempt:attempt,audio:audio,fallback:fallback,
            deferredInitialPrimary:deferredPrimary,backupProbeLease:result.outcome.backupProbeLease,audioReceipt:audioReceipt,
            compatiblePreparedProof:result.consumedCompatibleProof,committedCompatiblePlan:committedCompatiblePlan,
            openRawAuthorization:openRawAuthorization)
        emitAudioPrecheckDiags()
    }
    private func recordAudioAvoidance(
        plan: MacDeclaredPlaybackPlan, result: MacAudioPrecheckResult, audioReceipt: SharedAudioAttemptReceipt
    ) {
        guard !plan.scope.isUnknown, NetworkPathSnapshot.shared.networkUnavailable != true else { return }
        for (host, reason) in result.transportFailures {
            MPVExternalAudioHostAvoidance.shared.markAvoided(
                host: host, scope: plan.scope, reason: reason, isConfirmedTransportFailure: true)
        }
        for redirected in audioReceipt.confirmedRedirectFailures {
            MPVExternalAudioHostAvoidance.shared.markAvoided(
                host: redirected.host, scope: plan.scope, reason: "redirectDenied302",
                isConfirmedTransportFailure: false, ttl: 180)
        }
    }
    private func audioRecoveryFailureSource(
        for preparation: SharedRelayStartupExecution.PreparationAdmission
    ) -> String {
        switch preparation {
        case .recoverAudio(.transientUnavailable): "precheckTransientUnavailable"
        case .recoverAudio(.noAdmissibleCandidate): "precheckNoAdmissibleCandidate"
        default: "precheck"
        }
    }
    private func makeOpenRawAuthorization(
        result: MacAudioPrecheckResult, plan: MacDeclaredPlaybackPlan,
        submitted: [URL], audioReceipt: SharedAudioAttemptReceipt
    ) -> (@Sendable () -> Bool)? {
        guard let reservation = result.openAudioReservation else { return nil }
        let owner = reservation.slot.owner
        guard let manifest = plan.manualManifest,
              owner.mediaBVID == manifest.bvid, owner.cid == manifest.cid,
              owner.reusableUntil == manifest.expiresAt,
              owner.selectedAudio == plan.variant.audioStream,
              owner.sourceScope.networkGeneration == plan.scope.networkGeneration,
              owner.sourceScope.accountScope == (plan.accountMID.map(String.init) ?? "guest") + "|" + String(plan.credentialVersion),
              self.catalog.isCurrentSelection(plan)
        else { return nil }
        let account = self.catalog.account
        let auth: @Sendable () -> Bool = {
            guard plan.scope.isCurrent(), plan.networkSelection == .current(), plan.streamSource == .stored() else { return false }
            let cred = account.requestAccountScope(for: .playback, multiAccountEnabled: true, guestModeEnabled: false).credential
            return cred.accountMID == plan.accountMID && cred.version == plan.credentialVersion
                && cred.isLoggedIn && cred.isPurposeEnabled
                && MacReadyAudioHandoffPolicy.permitsOpenRawCandidates(
                    submitted: submitted, receipt: audioReceipt, stream: plan.variant.audioStream,
                    selection: plan.networkSelection, manifestExpiry: manifest.expiresAt)
        }
        return auth() ? auth : nil
    }
    @discardableResult private func publishOpenAudioIfEligible(
        result: MacAudioPrecheckResult, videoURL: URL, relay: MPVStableVideoRangeRelay?,
        plan: MacDeclaredPlaybackPlan, mediaID: UUID, attempt: UUID,
        deferredPrimary: URL?, audioReceipt: SharedAudioAttemptReceipt,
        stopsRelayOnFailure: Bool, checksPinnedVideoURL: Bool
    ) -> Bool {
        var published = false
        if let reservation = result.openAudioReservation, let proof = result.openAudioProof,
           let relay, self.nativeRelay === relay,
           self.experimentalAudioOwner != nil,
           reservation.slots.contains(where: { $0.owner == proof.owner }),
           let life = self.experimentalAudioLease, life.isLive,
           self.experimentalAudioOrigin(plan: plan, mediaID: mediaID, attempt: attempt) == life.origin,
           MacReadyAudioHandoffPolicy.permitsVideoForAudioRelay(videoURL: videoURL, relay: relay, in: plan.videoCandidates),
           let raw = deferredPrimary, !audioReceipt.exactFailedURLs.contains(raw)
        {
            published = relay.publishOpenAudioInitialization(reservation, proof: proof, winner: raw, receipt: audioReceipt)
            if published { self.experimentalAudioOwner = proof.owner }
        }
        if !published {
            result.openAudioProof?.discard()
            self.cancelExperimentalAudioProof()
            if stopsRelayOnFailure, let relay, self.nativeRelay === relay,
               (!checksPinnedVideoURL || relay.pinnedDeclaredVideoURL(for: videoURL) == nil)
            {
                relay.stop(); self.nativeRelay = nil
            }
        } else {
            self.experimentalAudioProofObservation?.winnerAt = CACurrentMediaTime()
            self.experimentalAudioProofObservation?.boundAt = CACurrentMediaTime()
            self.experimentalAudioProofObservation?.phase = .openInitializerPublished
        }
        return published
    }
    private func retireVideoReadyRound(
        _ videoReady: SharedReferenceDASHPreparation.VideoReadyRound,
        result: MacAudioPrecheckResult, attempt: UUID
    ) {
        result.outcome.backupProbeLease?.dispose()
        result.openAudioProof?.discard()
        videoReady.owner.retire()
        if videoReady.anchor == nil, let relay = videoReady.relay, self.nativeRelay === relay {
            relay.stop(); self.nativeRelay = nil
        }
        self.native.cancelOverlappedAudioPrecheck(expected: attempt)
    }
    private func deliverOverlappedAudioToNative(
        videoReady: SharedReferenceDASHPreparation.VideoReadyRound,
        plan: MacDeclaredPlaybackPlan,
        mediaID: UUID,
        attempt: UUID,
        round: Int,
        result: MacAudioPrecheckResult
    ) async {
        let audioReceipt = SharedReferenceDASHPreparation.audioReceipt(plan, result)
        recordAudioAvoidance(plan: plan, result: result, audioReceipt: audioReceipt)
        let ownerCurrent = !Task.isCancelled && self.generation == mediaID && self.nativeGeneration == attempt
            && self.preNativeAudioRound == round && self.nativeSession.submittedAttempt == attempt
            && self.catalog.isCurrentSelection(plan)
        let preparation = videoReady.owner.prepare(video: videoReady.video, receipt: audioReceipt, ownerCurrent: ownerCurrent)
        self.audioRecoveryFailedURLs.formUnion(audioReceipt.exactFailedURLs)
        audioPrecheckMilliseconds = result.outcome.elapsedMs
        switch preparation {
        case .stale:
            retireVideoReadyRound(videoReady, result: result, attempt: attempt)
            if self.generation == mediaID && self.nativeGeneration == attempt && self.nativeSession.submittedAttempt == attempt {
                self.stopRelay(next: .terminal); self.loadingPlayback = false
                self.playbackIssue = CatalogError.changedScope.localizedDescription
            }
            return
        case .recoverAudio:
            retireVideoReadyRound(videoReady, result: result, attempt: attempt)
            self.handleExternalAudioExhaustion(
                plan: plan, mediaID: mediaID, attempt: attempt,
                source: audioRecoveryFailureSource(for: preparation), receipt: audioReceipt,
                hedgePreparation: result.compatiblePrepared)
            return
        case .submit(let selected):
            guard videoReady.owner.take(selection: selected, ownerCurrent: ownerCurrent, actualRelay: self.nativeRelay) else {
                retireVideoReadyRound(videoReady, result: result, attempt: attempt)
                if self.generation == mediaID && self.nativeGeneration == attempt && self.nativeSession.submittedAttempt == attempt {
                    self.stopRelay(next: .terminal); self.loadingPlayback = false
                    self.playbackIssue = CatalogError.changedScope.localizedDescription
                }
                return
            }
            if self.referencePreparation === videoReady.owner { self.referencePreparation = nil }
            let deferredPrimary = selected.deferredInitialPrimary
            let audio = selected.audioFiles.first
            let fallback = selected.fallbackAudio ?? []
            var openRawAuthorization: (@Sendable () -> Bool)?
            if result.openAudioReservation != nil {
                guard let auth = makeOpenRawAuthorization(
                    result: result, plan: plan, submitted: [audio, deferredPrimary].compactMap { $0 } + fallback,
                    audioReceipt: audioReceipt)
                else {
                    result.outcome.backupProbeLease?.dispose(); result.openAudioProof?.discard()
                    self.native.cancelOverlappedAudioPrecheck(expected: attempt)
                    self.stopRelay(next: .terminal); self.loadingPlayback = false
                    self.playbackIssue = CatalogError.changedScope.localizedDescription
                    return
                }
                openRawAuthorization = auth
            }
            publishOpenAudioIfEligible(
                result: result, videoURL: videoReady.video, relay: videoReady.relay, plan: plan,
                mediaID: mediaID, attempt: attempt, deferredPrimary: deferredPrimary, audioReceipt: audioReceipt,
                stopsRelayOnFailure: videoReady.anchor == nil, checksPinnedVideoURL: false)
            let syntheticLaunch = PreparedNativeLaunch(
                url: videoReady.video, relay: videoReady.relay, mediaID: mediaID, attempt: attempt,
                audio: audio, fallback: fallback, deferredPrimary: deferredPrimary,
                lease: result.outcome.backupProbeLease, audioReceipt: audioReceipt,
                openRawAuthorization: openRawAuthorization)
            let (_, lateTake) = finishExperimentalAudioProofBeforeNativeLaunch(syntheticLaunch)
            selectedAudioHost = (deferredPrimary ?? audio)?.host
            self.native.deliverOverlappedAudioPrecheck(
                expected: attempt,
                primary: audio,
                deferredPrimary: deferredPrimary,
                fallback: fallback,
                declaredAudio: plan.audioCandidates,
                receipt: audioReceipt,
                backupProbeLease: result.outcome.backupProbeLease,
                relay: videoReady.relay,
                experimentalAudioLateTake: lateTake,
                openRawAuthorization: openRawAuthorization)
        }
    }

    private func stagePreparedNative(url:URL,relay:MPVStableVideoRangeRelay?,mediaID:UUID,attempt:UUID,audio:URL?,fallback:[URL]?,deferredInitialPrimary:URL?,backupProbeLease:MPVAudioStartupPrecheck.BackupProbeLease?,audioReceipt:SharedAudioAttemptReceipt?=nil,
        compatiblePreparedProof:MPVAudioStartupPrecheck.CompatibleHedgeProof?=nil,committedCompatiblePlan:MacDeclaredPlaybackPlan?=nil,
        openRawAuthorization:(@Sendable ()->Bool)?=nil,awaitingOverlappedAudio:Bool=false){
        guard generation==mediaID,nativeGeneration==attempt,
              nativeSession.prepare(.init(url:url,relay:relay,mediaID:mediaID,attempt:attempt,
                  audio:audio,fallback:fallback,deferredPrimary:deferredInitialPrimary,lease:backupProbeLease,audioReceipt:audioReceipt,
                  compatiblePreparedProof:compatiblePreparedProof,committedCompatiblePlan:committedCompatiblePlan,
                  openRawAuthorization:openRawAuthorization,awaitingOverlappedAudio:awaitingOverlappedAudio),for:attempt)
        else { backupProbeLease?.dispose();return }
        startupStage("macPreflightPreparedMs")
        if let intent=startupTapIntent,let measurementID=startupTapAttempt {
            let surfaceState=currentNativeSurfaceAdmissionState()
            StartupTapMeasurementLedger.shared.evidence(intent,attempt:measurementID,values:["macSurfaceStateAtPrepared":surfaceState.rawValue])
        }
        submitPreparedNativeIfReady()
        guard nativeGeneration==attempt,nativeSession.preparedPayload(for:attempt) != nil else { return }
        // Do not keep a ready relay/listener or audio lease indefinitely for a
        // detached/zero-size view. Expiry returns to waiting, not a codec failure.
        surfaceWaitTask=Task { @MainActor [weak self] in
            do { try await Task.sleep(for:.seconds(3)) } catch { return }
            guard let self,!Task.isCancelled,self.generation==mediaID,self.nativeGeneration==attempt,
                  let disposition=self.nativeSession.surfaceTimeoutDisposition(for:attempt,requiresExactPreparationFence:{
                      self.preNativeRetainedRound != nil || $0.committedCompatiblePlan != nil
                  }) else{return}
            self.surfaceWaitTask=nil
            // An exact retained video or committed hedge/recheck can expire
            // during an unbounded detached interval. Do not drop its fence and
            // start the same signed manifest on a future attachment.
            if disposition == .terminal {
                self.stopRelay(next:.terminal);self.loadingPlayback=false
                self.playbackIssue=DASHAudioRecovery.exhausted;return
            }
            self.stopRelay(next:disposition)
            self.startNativeIfReady()
        }
    }
    private func submitPreparedNativeIfReady(){
        guard audioRecoveryRefreshTask==nil,nativeSession.canStart,let attempt=nativeGeneration,
              earlyAdmissionSurfaceOwner != generation || attachedSurfaceOwner==generation,
              let view=nativeSurface,view.window != nil else { return }
        let rect=view.convertToBacking(view.bounds)
        guard MacMPVMetalHostView.pixelSize(width:rect.width,height:rect.height) != nil,
              let prepared=nativeSession.preparedPayload(for:attempt) else { return }
        guard generation==prepared.mediaID,nativeGeneration==prepared.attempt else {prepared.lease?.dispose();return}
        guard activePlan.map(catalog.isCurrentSelection) ?? true else {
            prepared.lease?.dispose()
            stopRelay(next:.terminal);loadingPlayback=false
            playbackIssue=CatalogError.changedScope.localizedDescription;return
        }
        if let retained=preNativeRetainedRound,!validatesPreNativeRetention(retained,relay:prepared.relay,localURL:prepared.url){
            prepared.lease?.dispose()
            if prepared.committedCompatiblePlan != nil {
                stopRelay(next:.terminal);loadingPlayback=false;playbackIssue=DASHAudioRecovery.exhausted
            }else{restartInvalidPreNativeRetention(mediaID:prepared.mediaID,attempt:prepared.attempt)}
            return
        }
        surfaceWaitTask?.cancel();surfaceWaitTask=nil
        if let committed=prepared.committedCompatiblePlan {
            // Actual surface admission is the LAST non-suspending check before
            // native enqueue. The same media/attempt/plan and exact signed
            // declaration must still authorize this one held positive proof.
            guard let plan=activePlan else{
                stopRelay(next:.terminal);loadingPlayback=false;playbackIssue=DASHAudioRecovery.exhausted;return
            }
            let ownerMatches=prepared.attempt==attempt
                && matchesCommittedCompatiblePlan(committed,relay:prepared.relay,mediaID:prepared.mediaID,attempt:attempt)
            let declaration=plan.variant.audioStream.map{Set([URL(string:$0.baseURL)].compactMap{$0}+$0.backupPlayURLs)} ?? []
            let candidates=[prepared.audio,prepared.deferredPrimary].compactMap{$0}+(prepared.fallback ?? [])
            let declared = !candidates.isEmpty && candidates.allSatisfy{ candidate in
                declaration.contains(candidate) && plan.audioCandidates.contains(candidate)
                    && BiliDeclaredMediaPolicy.acceptsRelay(candidate)
                    && plan.networkSelection.permitsDeclaredMediaURL(candidate)
                    && !SharedDeclaredPlaybackNetworkSelection.isBiliMCDNURL(candidate)
            } && prepared.audioReceipt?.admittedURLs==Set(plan.audioCandidates)
                && prepared.audioReceipt?.isValid==true
                && (prepared.compatiblePreparedProof.map{prepared.audio==$0.url} ?? true)
            let decision=MacCompatibleHedgePreparedAdmission.decide(ownerMatches:ownerMatches,
                manifestReusable:plan.manualManifest.map{PlayURLMediaExpiration.isReusable(expirationDate:$0.expiresAt)}==true,
                declared:declared,proofFresh:prepared.compatiblePreparedProof?.isFresh)
            switch decision {
            case .submit:break
            case .discard:
                stopRelay(next:.terminal);loadingPlayback=false;playbackIssue=DASHAudioRecovery.exhausted;return
            case .recheck:
                guard let old=nativeSession.reprepare(for:attempt) else{return}
                old.lease?.dispose();cancelExperimentalAudioProof()
                referencePreparation=nil
                MacPlaybackDiagLogger.write(["event":"audioCompatibleHedgeExpiredAtSubmit","mediaGeneration":prepared.mediaID.uuidString,
                    "nativeAttemptID":attempt.uuidString])
                // No native submitted, no new video relay, no new speculative
                // budget. Replace the stale positive result with exactly one
                // ordinary same-spec precheck on the still-owned committed plan.
                let mediaID=prepared.mediaID,round=preNativeAudioRound
                audioPrecheckTask?.cancel()
                audioPrecheckTask=Task.detached(priority:.userInitiated){
                    await MacAudioPrecheckAdapter.run(plan,mediaID:mediaID,attempt:attempt,audioRound:round)
                }
                launchNative(url:old.url,relay:old.relay,mediaID:mediaID,attempt:attempt,recheckedCompatiblePlan:committed)
                return
            }
        }
        guard prepared.openRawAuthorization?() ?? true else{
            prepared.lease?.dispose();stopRelay(next:.terminal);loadingPlayback=false
            playbackIssue=CatalogError.changedScope.localizedDescription;return
        }
        if let reference=referencePreparation,reference.attempt==attempt {
            let ownerOK = generation==prepared.mediaID && activePlan.map({
                catalog.isCurrentSelection($0) && MacEarlyAudioRefreshOwnership.matchesPreparedPlan(reference.plan,$0,compatibility:reference.plan.usesAudioCompatibilityFallback)
            })==true
            if prepared.awaitingOverlappedAudio {
                guard reference.takeVideoOnlyForAudioOverlap(video:prepared.url,ownerCurrent:ownerOK,actualRelay:prepared.relay) else{
                    prepared.lease?.dispose();stopRelay(next:.terminal);loadingPlayback=false
                    playbackIssue=CatalogError.changedScope.localizedDescription;return
                }
            } else {
                guard reference.takeNative(video:prepared.url,firstAudio:prepared.audio,fallback:prepared.fallback,
                    deferred:prepared.deferredPrimary,ownerCurrent:ownerOK,actualRelay:prepared.relay) else{
                    prepared.lease?.dispose();stopRelay(next:.terminal);loadingPlayback=false
                    playbackIssue=CatalogError.changedScope.localizedDescription;return
                }
                referencePreparation=nil
            }
        }
        guard let launch=nativeSession.take(for:attempt,surfaceReady:true) else{return}
        preNativeRetainedRound=nil
        let (experimental,lateTake) = launch.awaitingOverlappedAudio
            ? (nil, nil)
            : finishExperimentalAudioProofBeforeNativeLaunch(launch)
        launchNativeEngine(url:launch.url,relay:launch.relay,view:view,mediaID:launch.mediaID,attempt:launch.attempt,
            audio:launch.audio,fallback:launch.fallback,deferredInitialPrimary:launch.deferredPrimary,backupProbeLease:launch.lease,audioReceipt:launch.audioReceipt,
            experimentalAudio:experimental,absoluteAudioDeadline:launch.absoluteAudioDeadline,rawRebuildAuthorization:launch.rawRebuildAuthorization,
            experimentalAudioLateTake:lateTake,openRawAuthorization:launch.openRawAuthorization,
            awaitingOverlappedAudio:launch.awaitingOverlappedAudio)
    }
    /// Actual sole unresolved MCDN command is now in flight. Reserve the one
    /// existing same-spec recovery request. Only a verified fresh candidate
    /// may request a native abort; commit awaits the owned negative ACK or the
    /// original startup policy's genuine exhaustion.
    private func beginEarlyAudioRefreshIfEligible(receipt:SharedAudioAttemptReceipt?,audioURL:URL?,mediaID:UUID,attempt:UUID){
        guard generation==mediaID,nativeGeneration==attempt,earlyAudioFreshTask==nil,audioRecoveryRefreshAttempts==0,
              referenceRecovery?.declaredRefreshUsed != true,let receipt,let audioURL,receipt.unconfirmedProbeURLs==[audioURL],let plan=activePlan,
              let stream=plan.variant.audioStream,receipt.qualifiesEarlySameSpecRefresh(stream:stream),
              let movie=current,!movie.isPGC,let cid=currentCID,catalog.isCurrentSelection(plan),plan.networkSelection.isAutomatic,
              NetworkPathSnapshot.shared.networkUnavailable != true,
              let token=earlyAudioRefreshOwner.reserve(attempt:attempt) else{return}
        let cdn=audioRecoveryCDNConfiguration ?? plan.networkSelection
        let originalURLs=receipt.admittedURLs
        let isCurrent:@MainActor @Sendable ()->Bool = {[weak self] in
            guard let self,self.generation==mediaID,self.earlyAudioRefreshOwner.owns(token),
                  self.current?.bvid==movie.bvid,self.currentCID==cid,
                  self.activePlan?.variant==plan.variant,self.catalog.isCurrentSelection(plan),cdn.permits(.current()) else{return false}
            return true
        }
        MacPlaybackDiagLogger.write(["event":"earlyAudioRefreshRequested","bvid":movie.bvid,"cid":cid,"nativeAttemptID":attempt.uuidString,
            "mediaGeneration":mediaID.uuidString,"reason":"twoDeniedRedirectsSoleUnconfirmedMCDN","oldExactCount":originalURLs.count])
        earlyAudioFreshTask=Task{@MainActor [weak self] in
            guard let self,isCurrent() else{throw CatalogError.changedScope}
            let started=CACurrentMediaTime()
            let result=try await self.catalog.earlySameSpecAudioRecovery(movie:movie,cid:cid,original:plan,receipt:receipt,cdnConfiguration:cdn,ownerIsCurrent:isCurrent)
            try Task.checkCancellation();guard isCurrent() else{throw CatalogError.changedScope}
            MacPlaybackDiagLogger.write(["event":"earlyAudioRefreshCompleted","bvid":movie.bvid,"cid":cid,"nativeAttemptID":attempt.uuidString,
                "elapsedMs":(CACurrentMediaTime()-started)*1000,"freshExactCount":result.exactAudioURLs.count,
                "overlapCount":result.exactAudioURLs.intersection(originalURLs).count,"newExactCount":result.exactAudioURLs.subtracting(originalURLs).count])
            // The metadata request completes independently. The old path can
            // still consume it immediately if native failure arrives first.
            // Transfer owns the metadata, not another native preparation task.
            guard self.earlyAudioRefreshOwner.canStartOrConsume(attempt:attempt),
                  self.nativeSession.submittedAttempt==attempt,self.audioRecoveryRefreshAttempts==0,
                  self.audioReadyNativeAttempt != attempt,self.earlyAudioVerificationTask==nil else{return result}
            self.earlyAudioVerificationTask=Task{@MainActor [weak self] in
                guard let self,isCurrent(),self.nativeGeneration==attempt,
                      let next=try? await self.catalog.freshAudioRecoveryPlan(movie:movie,cid:cid,original:plan,
                        excludedAudioURLs:receipt.exactFailedURLs,cdnConfiguration:cdn,entryIntent:.recovery,
                        audioHasConfirmedExhaustion:false,prefetched:result),
                      !next.usesAudioCompatibilityFallback else{return}
                guard !Task.isCancelled,isCurrent(),self.nativeGeneration==attempt else{return}
                let checked=await MacAudioPrecheckAdapter.run(next,mediaID:mediaID,attempt:attempt,audioRound:2)
                guard !Task.isCancelled,isCurrent(),self.nativeGeneration==attempt,
                      self.audioRecoveryRefreshAttempts==0,self.audioReadyNativeAttempt != attempt else{
                    checked.outcome.backupProbeLease?.dispose();return
                }
                self.earlyAudioPrechecked=(.fresh(token),next,checked)
                guard let fresh=checked.verifiedPrimary,
                      MacEarlyAudioRefreshOwnership.maySupersede(verified:fresh,previous:originalURLs,admitted:next.audioCandidates),
                      self.catalog.isCurrentSelection(next),
                      next.manualManifest.map({PlayURLMediaExpiration.isReusable(expirationDate:$0.expiresAt)})==true
                else{return}
                MacPlaybackDiagLogger.write(["event":"earlyAudioVerifiedCandidate","bvid":movie.bvid,"cid":cid,
                    "nativeAttemptID":attempt.uuidString,"mediaGeneration":mediaID.uuidString,
                    "probeElapsedMs":checked.outcome.elapsedMs,"sameSpec":true])
                self.native.supersedePendingAudio(expected:attempt,oldURL:audioURL,
                    authorization:{plan.scope.isCurrent() && plan.networkSelection == .current() && plan.streamSource == .stored()
                        && next.manualManifest.map{PlayURLMediaExpiration.isReusable(expirationDate:$0.expiresAt)}==true})
            }
            return result
        }
    }
    private func beginCompatibilityPrecheckIfEligible(receipt:SharedAudioAttemptReceipt?,audioURL:URL?,mediaID:UUID,attempt:UUID){
        guard generation==mediaID,nativeSession.submittedAttempt==attempt,!ready,!editingSeek,
              audioReadyNativeAttempt != attempt,earlyAudioVerificationTask==nil,earlyAudioPrechecked==nil,
              let receipt,let plan=activePlan,!plan.usesAudioCompatibilityFallback,
              receipt.admittedURLs==Set(plan.audioCandidates),
              MacAudioCompatibilityRecoveryBudget.allowsPreparation(firstExhausted:audioRefreshHadGenuineExhaustion,
                freshAttempts:audioRecoveryRefreshAttempts,compatibilityAttempts:audioRecoveryCompatibilityAttempts,
                spent:compatibilityPrecheckSpent,receipt:receipt,stream:plan.variant.audioStream,pendingURL:audioURL),
              let movie=current,let cid=currentCID,catalog.isCurrentSelection(plan),plan.networkSelection.isAutomatic,
              NetworkPathSnapshot.shared.networkUnavailable != true else{return}
        let cdn=audioRecoveryCDNConfiguration ?? plan.networkSelection
        guard cdn.permits(.current()),
              let compatible=catalog.compatibilityAudioRecoveryPlan(movie:movie,cid:cid,original:plan,
                excludedAudioURLs:audioRecoveryFailedURLs,cdnConfiguration:cdn),
              compatible.usesAudioCompatibilityFallback,
              Set(compatible.audioCandidates).isDisjoint(with:receipt.admittedURLs)
        else{return}
        guard MacAudioCompatibilityRecoveryBudget.reservePrecheck(&compatibilityPrecheckSpent) else{return}
        earlyAudioVerificationTask=Task{@MainActor [weak self] in
            guard !Task.isCancelled,self?.generation==mediaID,self?.nativeSession.submittedAttempt==attempt,
                  self?.catalog.isCurrentSelection(plan)==true else{return}
            let checked=await MacAudioPrecheckAdapter.run(compatible,mediaID:mediaID,attempt:attempt,audioRound:2)
            guard let self,!Task.isCancelled,self.generation==mediaID,self.nativeSession.submittedAttempt==attempt,
                  !self.ready,!self.editingSeek,self.audioReadyNativeAttempt != attempt,
                  self.audioRecoveryRefreshAttempts==1,self.audioRecoveryCompatibilityAttempts==0,
                  self.current?.bvid==movie.bvid,self.currentCID==cid,self.activePlan?.variant==plan.variant,
                  self.catalog.isCurrentSelection(plan),self.catalog.isCurrentSelection(compatible),
                  cdn.permits(.current()),NetworkPathSnapshot.shared.networkUnavailable != true,
                  compatible.manualManifest.map({PlayURLMediaExpiration.isReusable(expirationDate:$0.expiresAt)})==true
            else{checked.outcome.backupProbeLease?.dispose();return}
            let verified=checked.verifiedPrimary.map(compatible.audioCandidates.contains)==true
            MacPlaybackDiagLogger.write(["event":"audioCompatibilityPrepared","mediaGeneration":mediaID.uuidString,
                "nativeAttemptID":attempt.uuidString,"verified":verified,"elapsedMs":checked.outcome.elapsedMs])
            // This is a prefix result only. Do not change activePlan, native
            // audio, deadlines, failure receipts or compatibility budget.
            guard verified else{checked.outcome.backupProbeLease?.dispose();return}
            self.earlyAudioPrechecked=(.compatibility(attempt),compatible,checked)
        }
    }
    private func canRetainAudioRecoveryVideo(from plan:MacDeclaredPlaybackPlan,to next:MacDeclaredPlaybackPlan,attempt:UUID,token:UUID?)->Bool {
        MacRetainedAudioCompatibilityPolicy.mayKeepNativeVideo(old:plan,next:next,currentDeclaredURL:pendingNativeURL,
            tokenPresent:token != nil,ownerCurrent:nativeSession.submittedAttempt==attempt &&
                catalog.isCurrentSelection(plan) && catalog.isCurrentSelection(next))
    }
    /// Same-media, same signed video, actual pre-native audio exhaustion.
    /// Keep the listener and *native preparation* identity, not a player or
    /// audio probe. Fresh PlayURL and native-submitted routes remain unchanged.
    private func preNativeAudioRoundOwner(mediaID:UUID,attempt:UUID,relay:MPVStableVideoRangeRelay)->SharedAudioRecoveryVideoRetention.Owner {
        .init(mediaOwnerID:mediaID.uuidString,attempt:.desktop(attempt),relayScope:relay.scope,seekEpoch:0,
            resumeTime:nativeResumeTime,paused:nativeResumePaused)
    }
    private func preNativeVideoRetentionReceipt(from old:MacDeclaredPlaybackPlan,to next:MacDeclaredPlaybackPlan,
            mediaID:UUID,attempt:UUID,source:String,receipt:SharedAudioAttemptReceipt,retainedToken:UUID?)->SharedAudioRecoveryVideoRetention.Receipt? {
        #if DEBUG
        let retentionEnabled = UserDefaults.standard.bool(forKey:"experimentalPreNativeVideoRelayRetention")
        #else
        let retentionEnabled = true
        #endif
        guard retentionEnabled,source=="precheck",
              retainedToken==nil,!editingSeek,!manualSwitchPending,!ready,generation==mediaID,
              nativeSession.ownsPreparation(attempt),
              catalog.isCurrentSelection(old),catalog.isCurrentSelection(next),old.scope.isCurrent(),
              let oldRound=MacPreNativeVideoRetentionPolicy.audioRound(old,bvid:current?.bvid,cid:currentCID),
              let nextRound=MacPreNativeVideoRetentionPolicy.audioRound(next,bvid:current?.bvid,cid:currentCID),
              let relay=nativeRelay
        else{return nil}
        let owner=preNativeAudioRoundOwner(mediaID:mediaID,attempt:attempt,relay:relay)
        guard SharedAudioRecoveryVideoRetention.mayRetain(previous:oldRound,next:nextRound,exhausted:receipt,
            owner:owner,currentRound:preNativeAudioRound,ownerCurrent:true) else{return nil}
        // This existing method is the actual live 206/unsubmitted proof and
        // retires any unclaimed parked startup handoff. Never synthesize URL.
        let verified=relay.preNativeRetainedPlaybackURL(networkGeneration:old.scope.networkGeneration)
        return SharedAudioRecoveryVideoRetention.issue(previous:oldRound,next:nextRound,exhausted:receipt,
            owner:owner,currentRound:preNativeAudioRound,ownerCurrent:true,verifiedRelayURL:verified)
    }

    private func validatesPreNativeRetention(_ retained:SharedAudioRecoveryVideoRetention.Receipt,
        relay:MPVStableVideoRangeRelay?,localURL:URL,expectedRound:Int?=nil)->Bool {
        guard let relay,let plan=activePlan,nativeRelay===relay,let attempt=nativeGeneration,
              !editingSeek,!manualSwitchPending,!ready,plan.scope.isCurrent(),catalog.isCurrentSelection(plan),
              let round=MacPreNativeVideoRetentionPolicy.audioRound(plan,bvid:current?.bvid,cid:currentCID),
              retained.localPlaybackURL==localURL else{return false}
        let owner=preNativeAudioRoundOwner(mediaID:generation,attempt:attempt,relay:relay)
        // Check the immutable receipt BEFORE probing the actual live state;
        // a stale receipt cannot discard this new owner's parked handoff.
        guard retained.owner==owner,retained.round==round,
              retained.roundNumber==(expectedRound ?? preNativeAudioRound),
              round.video.reusable() else{return false}
        let verified=relay.preNativeRetainedPlaybackURL(networkGeneration:plan.scope.networkGeneration)
        return retained.permits(owner:owner,round:round,roundNumber:expectedRound ?? preNativeAudioRound,
            verifiedRelayURL:verified,ownerCurrent:true)
    }

    private func restartInvalidPreNativeRetention(mediaID:UUID,attempt:UUID){
        guard generation==mediaID,nativeGeneration==attempt else{return}
        if let plan=activePlan,catalog.isCurrentSelection(plan),
           MacPreNativeVideoRetentionPolicy.reusableManifest(plan,bvid:current?.bvid,cid:currentCID){
            stopRelay();startNativeIfReady()
        }else{
            stopRelay(next:.terminal);loadingPlayback=false;playbackIssue=CatalogError.changedScope.localizedDescription
        }
    }

    private func launchNextPreNativeAudioRound(plan:MacDeclaredPlaybackPlan,relay:MPVStableVideoRangeRelay,
        retained:SharedAudioRecoveryVideoRetention.Receipt,mediaID:UUID,attempt:UUID,preparedCompatibility:MacAudioPrecheckResult?=nil){
        guard generation==mediaID,nativeSession.ownsPreparation(attempt) else{return}
        let localURL=retained.localPlaybackURL
        guard validatesPreNativeRetention(retained,relay:relay,localURL:localURL,expectedRound:preNativeAudioRound+1) else{
            restartInvalidPreNativeRetention(mediaID:mediaID,attempt:attempt);return
        }
        preNativeRetainedRound=retained
        if let current=referencePreparation {
            let owner=preNativeAudioRoundOwner(mediaID:mediaID,attempt:attempt,relay:relay)
            guard let successor=current.retainedNextRound(plan:plan,receipt:retained,owner:owner,ownerCurrent:true)
            else{restartInvalidPreNativeRetention(mediaID:mediaID,attempt:attempt);return}
            referencePreparation=successor
        }
        // The old C3 audio-track proof cannot authorize the next track, even
        // though it retains the exact same video relay and native attempt.
        cancelExperimentalAudioProof()
        // Old precheck has completed, and caller disposed its failed lease.
        // The previous task is executing this callback; clearing it cannot
        // cancel this new independently-owned audio round.
        audioPrecheckTask=nil;audioLaunchTask=nil;relayStartTask=nil
        disposeActiveBackupProbeLease()
        preNativeAudioRound+=1
        let round=preNativeAudioRound
        if let preparedCompatibility {
            audioPrecheckTask=Task{preparedCompatibility}
        }else if let reference=referencePreparation {
            audioPrecheckTask=reference.beginAudio(round:round)
        }else{
            audioPrecheckTask=Task.detached(priority:.userInitiated){
                await MacAudioPrecheckAdapter.run(plan,mediaID:mediaID,attempt:attempt,audioRound:round)
            }
        }
        MacPlaybackDiagLogger.write(["event":"preNativeVideoRelayRetained","bvid":current?.bvid ?? "local",
            "mediaGeneration":mediaID.uuidString,"nativeAttemptID":attempt.uuidString,"audioRound":round])
        launchNative(url:localURL,relay:relay,mediaID:mediaID,attempt:attempt)
    }

    /// Native Mac adapter: the shared recovery transaction makes every
    /// stream, compatibility and retained-listener decision. This method only
    /// owns the WindowState transition, native surface and displayed controls.
    private func beginReferencePreNativeAudioRecovery(_ reference:SharedReferenceDASHRecoveryOwner,
        plan:MacDeclaredPlaybackPlan,mediaID:UUID,attempt:UUID,source:String,receipt:SharedAudioAttemptReceipt)->Bool {
        guard audioRecoveryRefreshTask==nil,generation==mediaID,nativeSession.ownsPreparation(attempt),
              let current,let cid=currentCID,current.bvid==reference.movie.bvid,cid==reference.cid else{return false}
        let relay=nativeRelay,videoHost=relay?.currentVerifiedTransferHost ?? relay?.currentVerifiedAnchorHostForAudioPreference
        let owner=relay.map{preNativeAudioRoundOwner(mediaID:mediaID,attempt:attempt,relay:$0)}
        guard let ticket=reference.reserve(plan:plan,receipt:receipt,source:source,preferredVideoHost:videoHost,
            ownerCurrent:catalog.isCurrentSelection(plan),editingSeek:editingSeek || manualSwitchPending) else{return false}
        let retainedCandidate:Bool
        switch ticket.action {case .compatible:retainedCandidate=true;default:retainedCandidate=false}
        let loadID:UInt64?
        if retainedCandidate {loadID=nil}
        else {
            guard let newLoad=playURLLoadCoordinator.begin(entryIntent:.recovery) else{
                reference.retire();return false
            }
            loadID=newLoad
        }
        let round=preNativeAudioRound,priorRate=speed,priorVolume=volume
        cancelEarlyAudioRefresh()
        audioRecoveryCDNConfiguration=ticket.cdn
        // Fresh signature and distinct lane never inherit the old video
        // listener. For compatible same video, keep it until exact receipt.
        if !retainedCandidate {pendingNativeURL=nil;stopRelay()}
        ready=false;loadingPlayback=true;playbackIssue=nil
        nativeStage=retainedCandidate ? "同规格音轨不可用，尝试兼容音轨":"音频线路失败，刷新同画质播放地址"
        let ownerCurrent:@MainActor @Sendable()->Bool={[weak self,weak reference] in
            guard let self,let reference,self.referenceRecovery===reference,self.generation==mediaID,
                  self.current?.bvid==reference.movie.bvid,self.currentCID==cid,
                  self.activePlan?.variant==plan.variant,!self.editingSeek,!self.manualSwitchPending,
                  self.catalog.isCurrentSelection(plan) else{return false}
            if let loadID{return self.playURLLoadCoordinator.owns(loadID,entryIntent:.recovery)}
            return self.nativeSession.ownsPreparation(attempt)
        }
        audioRecoveryRefreshTask=Task{@MainActor [weak self,weak reference] in
            guard let self,let reference else{return}
            do{
                let resolved=try await reference.resolve(ticket,relay:retainedCandidate ? relay:nil,
                    nativeOwner:retainedCandidate ? owner:nil,currentRound:round,ownerCurrent:ownerCurrent)
                guard ownerCurrent(),!Task.isCancelled,let url=resolved.plan.videoCandidates.first else{return}
                self.audioRecoveryRefreshTask=nil
                // Existing legacy/native callback counters read this same
                // consumed state; no second recovery budget is reserved here.
                self.audioRecoveryRefreshAttempts=reference.refreshAttempts
                self.audioRecoveryCompatibilityHistory=reference.compatibilityHistory
                self.audioRecoveryFailedURLs=reference.failedURLs
                self.audioRefreshHadGenuineExhaustion=reference.refreshHadGenuineExhaustion
                self.manualRestoreControls=(rate:priorRate,volume:priorVolume)
                if resolved.retainedVideo==nil && retainedCandidate{self.pendingNativeURL=nil;self.stopRelay()}
                self.activePlan=resolved.plan;self.pendingNativeURL=url;self.selectedRoute = .selected(url:url)
                MacPlaybackDiagLogger.write(["event":"referenceAudioRecoveryCommitted","backend":"macReferenceShared",
                    "bvid":reference.movie.bvid,"cid":cid,"mediaGeneration":mediaID.uuidString,
                    "previousNativeAttemptID":attempt.uuidString,"action":resolved.action,
                    "refreshAttempts":reference.refreshAttempts,"compatibilityAttempts":reference.compatibilityHistory.attempts,
                    "retainedVideo":resolved.retainedVideo != nil])
                if let retained=resolved.retainedVideo,let relay,self.nativeRelay===relay {
                    self.launchNextPreNativeAudioRound(plan:resolved.plan,relay:relay,retained:retained,mediaID:mediaID,attempt:attempt)
                }else{self.startNativeIfReady()}
            }catch{
                guard ownerCurrent(),!Task.isCancelled else{return}
                self.audioRecoveryRefreshTask=nil;reference.retire()
                self.recordTerminalStartupFailure("referenceAudioRecoveryFailed");self.ready=false;self.loadingPlayback=false
                self.playbackIssue=DASHAudioRecovery.exhausted;self.pendingNativeURL=nil;self.stopRelay(next:.terminal)
            }
        }
        return true
    }

    /// Native-submitted exhaustion stays in the same logical recovery owner.
    /// The platform adapter only transfers an existing early request or native
    /// audio-retention token; it never reserves another PlayURL policy budget.
    private func beginReferenceNativeAudioRecovery(_ reference:SharedReferenceDASHRecoveryOwner,
        plan:MacDeclaredPlaybackPlan,mediaID:UUID,attempt:UUID,source:String,receipt:SharedAudioAttemptReceipt,
        retainedToken:UUID?)->Bool {
        guard audioRecoveryRefreshTask==nil,generation==mediaID,nativeSession.submittedAttempt==attempt,
              current?.bvid==reference.movie.bvid,currentCID==reference.cid else{return false}
        let preferredHost=nativeRelay?.currentVerifiedTransferHost ?? nativeRelay?.currentVerifiedAnchorHostForAudioPreference
        guard let ticket=reference.reserve(plan:plan,receipt:receipt,source:source,preferredVideoHost:preferredHost,
              ownerCurrent:catalog.isCurrentSelection(plan),editingSeek:editingSeek || manualSwitchPending,
              allowFresh:earlyAudioRefreshOwner.canStartOrConsume(attempt:attempt)) else{return false}
        let compatible:Bool
        let earlyToken:UUID?
        switch ticket.action {
        case .compatible:compatible=true;earlyToken=nil
        case .refresh:compatible=false;earlyToken=earlyAudioRefreshOwner.transfer(attempt:attempt)
        case .alternate:compatible=false;earlyToken=nil
        }
        let earlyTask=earlyToken != nil ? earlyAudioFreshTask:nil
        if earlyToken != nil{earlyAudioFreshTask=nil}
        let loadID:UInt64?
        if compatible{loadID=nil}
        else{
            guard let nextLoad=playURLLoadCoordinator.begin(entryIntent:.recovery) else{reference.retire();earlyTask?.cancel();return false}
            loadID=nextLoad
        }
        let priorRate=speed,priorVolume=volume
        cancelEarlyAudioRefresh()
        audioRecoveryCDNConfiguration=ticket.cdn
        if !compatible {
            if retainedToken != nil{native.stop()}
            pendingNativeURL=nil;stopRelay()
        }
        ready=false;loadingPlayback=true;playbackIssue=nil
        nativeStage=compatible ? "同规格独立音轨恢复":"共享取流恢复"
        let ownerCurrent:@MainActor @Sendable()->Bool={[weak self,weak reference] in
            guard let self,let reference,self.referenceRecovery===reference,self.generation==mediaID,
                  self.current?.bvid==reference.movie.bvid,self.currentCID==reference.cid,
                  self.activePlan?.variant==plan.variant,!self.editingSeek,!self.manualSwitchPending,
                  self.catalog.isCurrentSelection(plan) else{return false}
            if let loadID{return self.playURLLoadCoordinator.owns(loadID,entryIntent:.recovery)}
            return self.nativeSession.submittedAttempt==attempt
        }
        audioRecoveryRefreshTask=Task{@MainActor [weak self,weak reference] in
            guard let self,let reference else{earlyTask?.cancel();return}
            defer{earlyTask?.cancel();if let earlyToken{self.earlyAudioRefreshOwner.finish(earlyToken)}}
            do{
                let prefetched:MacEarlyAudioFreshResult?
                if let earlyToken {
                    guard let earlyTask,self.earlyAudioRefreshOwner.owns(earlyToken),ownerCurrent() else{throw CatalogError.changedScope}
                    prefetched=try await withTaskCancellationHandler{try await earlyTask.value}onCancel:{earlyTask.cancel()}
                    guard ownerCurrent(),self.earlyAudioRefreshOwner.owns(earlyToken) else{throw CatalogError.changedScope}
                }else{prefetched=nil}
                let resolved=try await reference.resolve(ticket,relay:nil,nativeOwner:nil,currentRound:2,
                    prefetched:prefetched,ownerCurrent:ownerCurrent)
                guard ownerCurrent(),!Task.isCancelled,let url=resolved.plan.videoCandidates.first else{throw CatalogError.changedScope}
                self.audioRecoveryRefreshTask=nil
                self.audioRecoveryRefreshAttempts=reference.refreshAttempts
                self.audioRecoveryCompatibilityHistory=reference.compatibilityHistory
                self.audioRecoveryFailedURLs=reference.failedURLs;self.audioRefreshHadGenuineExhaustion=reference.refreshHadGenuineExhaustion
                let keep=compatible && self.canRetainAudioRecoveryVideo(from:plan,to:resolved.plan,attempt:attempt,token:retainedToken)
                if compatible && !keep {if retainedToken != nil{self.native.stop()};self.pendingNativeURL=nil;self.stopRelay()}
                self.activePlan=resolved.plan;self.pendingNativeURL=url;self.selectedRoute = .selected(url:url)
                self.manualRestoreControls=(rate:priorRate,volume:priorVolume)
                MacPlaybackDiagLogger.write(["event":"referenceNativeAudioRecoveryCommitted","backend":"macReferenceShared",
                    "mediaGeneration":mediaID.uuidString,"previousNativeAttemptID":attempt.uuidString,"action":resolved.action,
                    "retainedVideo":keep,"refreshAttempts":reference.refreshAttempts,"compatibilityAttempts":reference.compatibilityHistory.attempts])
                if keep,let retainedToken {
                    self.startRetainedAudioRecovery(plan:resolved.plan,mediaID:mediaID,attempt:attempt,token:retainedToken,rebuildURL:url)
                }else{self.startNativeIfReady()}
            }catch{
                guard self.referenceRecovery===reference,self.generation==mediaID,!Task.isCancelled else{return}
                self.audioRecoveryRefreshTask=nil;reference.retire()
                if retainedToken != nil{self.native.stop()}
                self.recordTerminalStartupFailure("referenceNativeAudioRecoveryFailed")
                self.ready=false;self.loadingPlayback=false;self.pendingNativeURL=nil;self.playbackIssue=DASHAudioRecovery.exhausted
                self.stopRelay(next:.terminal)
            }
        }
        return true
    }

    private func deferReferenceTerminalReconnect(_ reference:SharedReferenceDASHRecoveryOwner,plan:MacDeclaredPlaybackPlan,
        reason:HLSBridgeFailureReason,mediaID:UUID,attempt:UUID)->Bool {
        guard referenceRecovery===reference,generation==mediaID,nativeSession.submittedAttempt==attempt,
              audioRecoveryRefreshTask==nil,earlyAudioFreshTask==nil,!editingSeek,!manualSwitchPending,
              !earlyAudioRefreshOwner.hasReservedExactRequest else{return false}
        let saved=position.isFinite && position>=0 ? position:nativeResumeTime
        guard let ticket=reference.deferTerminalReconnect(plan:plan,reason:reason,position:saved,
            wantsPlayback:!playbackPaused,ownerCurrent:true,actualNativeTerminal:true) else{return false}
        deferredReferenceReconnect = .init(ticket:ticket,reference:reference,mediaID:mediaID,terminalAttempt:attempt)
        invalidateStartupTap("referenceReconnectDeferred")
        cancelPlaybackCompletion();invalidateCloudResume()
        pendingNativeURL=nil;native.stop();stopRelay(next:.terminal)
        ready=false;loadingPlayback=false;playbackIssue="网络断开，等待恢复";nativeStage="等待网络恢复"
        MacPlaybackDiagLogger.write(["event":"referenceReconnectDeferred","backend":"macReferenceShared",
            "mediaGeneration":mediaID.uuidString,"nativeAttemptID":attempt.uuidString,"failureCategory":reason.category.rawValue])
        return true
    }
    private func cancelDeferredReferenceReconnect() {
        guard let pending=deferredReferenceReconnect else{return}
        pending.reference.cancelDeferredReconnect(pending.ticket.id);deferredReferenceReconnect=nil
        audioRecoveryRefreshTask?.cancel();audioRecoveryRefreshTask=nil
    }
    @discardableResult private func resumeDeferredReferenceReconnect(explicitUserRetry:Bool=false)->Bool {
        guard var pending=deferredReferenceReconnect else{return false}
        let reference=pending.reference
        guard referenceRecovery===reference,generation==pending.mediaID,current?.bvid==reference.movie.bvid,currentCID==reference.cid,
              let active=activePlan,MacEarlyAudioRefreshOwnership.matchesPlanIdentity(active,pending.ticket.plan,
                compatibility:pending.ticket.plan.usesAudioCompatibilityFallback),!manualSwitchPending,
              reference.ownsReconnectPresentation(plan:pending.ticket.plan,ownerCurrent:true) else{
            cancelDeferredReferenceReconnect();return false
        }
        if editingSeek{pending.requiresExplicitRetry=true;deferredReferenceReconnect=pending;return true}
        if explicitUserRetry,audioRecoveryRefreshTask==nil {
            guard let updated=reference.retargetDeferredReconnect(pending.ticket,position:pending.ticket.position,
                wantsPlayback:true,ownerCurrent:true) else{return false}
            pending.ticket=updated;pending.requiresExplicitRetry=false;deferredReferenceReconnect=pending;playbackPaused=false
        }
        guard !pending.requiresExplicitRetry,audioRecoveryRefreshTask==nil,NetworkPathSnapshot.shared.networkUnavailable==false else{return true}
        let ticket=pending.ticket,exact=pending
        let current:@MainActor @Sendable ()->Bool={[weak self,weak reference] in
            guard let self,let reference,let parked=self.deferredReferenceReconnect,parked.reference===reference,
                  parked.ticket.id==ticket.id,self.referenceRecovery===reference,self.generation==exact.mediaID,
                  self.current?.bvid==reference.movie.bvid,self.currentCID==reference.cid,
                  self.nativeGeneration==nil,!self.editingSeek,!self.manualSwitchPending,!parked.requiresExplicitRetry,
                  self.activePlan.map({MacEarlyAudioRefreshOwnership.matchesPlanIdentity($0,ticket.plan,compatibility:ticket.plan.usesAudioCompatibilityFallback)})==true,
                  reference.ownsReconnectPresentation(plan:ticket.plan,ownerCurrent:true) else{return false}
            return true
        }
        guard reference.takeDeferredReconnect(ticket,ownerCurrent:current()) else{return true}
        guard let loadID=playURLLoadCoordinator.begin(entryIntent:.recovery) else{cancelDeferredReferenceReconnect();return false}
        loadingPlayback=true;playbackIssue=nil;nativeStage="恢复网络播放"
        audioRecoveryRefreshTask=Task{@MainActor [weak self,weak reference] in
            defer{reference?.cancelDeferredReconnect(ticket.id)}
            guard let self,let reference else{return}
            defer{if self.deferredReferenceReconnect?.ticket.id==ticket.id {
                self.deferredReferenceReconnect=nil;self.audioRecoveryRefreshTask=nil
            }}
            let ownsLoad:@MainActor @Sendable ()->Bool={current() && self.playURLLoadCoordinator.owns(loadID,entryIntent:.recovery)}
            do {
                let result=try await reference.resolveDeferredReconnect(ticket,ownerCurrent:ownsLoad)
                guard ownsLoad(),!Task.isCancelled,let url=result.plan.videoCandidates.first,
                      reference.consumeReconnectResult(ticket,plan:result.plan,ownerCurrent:true) else{throw CatalogError.changedScope}
                self.deferredReferenceReconnect=nil;self.audioRecoveryRefreshTask=nil
                self.nativeResumeTime=ticket.position;self.nativeResumePaused = !ticket.wantsPlayback
                self.playbackPaused = !ticket.wantsPlayback
                self.manualRestoreControls=(rate:self.speed,volume:self.volume)
                self.activePlan=result.plan;self.pendingNativeURL=url;self.selectedRoute = .selected(url:url)
                // Old network route health/continuity leases cannot carry over.
                self.compatibleAudioReceipt=nil;self.audioRecoveryCDNConfiguration=nil
                self.confirmedUnplayableVideoURLs.removeAll();self.nativeSession.reset(to:.idle)
                MacPlaybackDiagLogger.write(["event":"referenceReconnectCommitted","backend":"macReferenceShared",
                    "mediaGeneration":exact.mediaID.uuidString,"previousNativeAttemptID":exact.terminalAttempt.uuidString])
                self.startNativeIfReady()
            }catch{
                guard ownsLoad(),!Task.isCancelled else{return}
                self.referenceReconnectReopenPosition=ticket.position
                self.ready=false;self.loadingPlayback=false;self.playbackIssue=error.localizedDescription
                self.nativeStage="网络恢复失败";self.stopRelay(next:.terminal)
            }
        }
        return true
    }
    /// Actual submitted MPV terminal, after the shared route retry has failed.
    /// Spend the common declaration-refresh slot, not an invented audio receipt.
    private func beginReferenceDeclaredNativeRefresh(_ reference:SharedReferenceDASHRecoveryOwner,plan:MacDeclaredPlaybackPlan,
        reason:HLSBridgeFailureReason,mediaID:UUID,attempt:UUID)->Bool {
        guard generation==mediaID,nativeSession.submittedAttempt==attempt,audioRecoveryRefreshTask==nil,
              !editingSeek,!manualSwitchPending,earlyAudioFreshTask==nil,
              let ticket=reference.reserveDeclaredRefresh(plan:plan,trigger:.terminal(reason),
                  ownerCurrent:catalog.isCurrentSelection(plan),actualNativeTerminal:true,
                  allowFresh:!earlyAudioRefreshOwner.hasReservedExactRequest) else{return false}
        guard let loadID=playURLLoadCoordinator.begin(entryIntent:.recovery) else{reference.retire();return false}
        let previousPosition=position
        pendingNativeURL=nil;native.stop();stopRelay()
        ready=false;loadingPlayback=true;playbackIssue=nil;nativeStage="刷新同规格播放地址"
        let current:@MainActor @Sendable()->Bool={[weak self,weak reference] in
            guard let self,let reference,self.referenceRecovery===reference,self.generation==mediaID,
                  self.current?.bvid==reference.movie.bvid,self.currentCID==reference.cid,self.activePlan?.variant==plan.variant,
                  self.playURLLoadCoordinator.owns(loadID,entryIntent:.recovery),!self.editingSeek,!self.manualSwitchPending,
                  self.catalog.isCurrentSelection(plan) else{return false}
            return true
        }
        audioRecoveryRefreshTask=Task{@MainActor [weak self,weak reference] in
            guard let self,let reference else{return}
            do{
                let result=try await reference.resolveDeclaredRefresh(ticket,ownerCurrent:current)
                guard current(),!Task.isCancelled,let url=result.plan.videoCandidates.first else{throw CatalogError.changedScope}
                self.audioRecoveryRefreshTask=nil
                self.nativeResumeTime=self.position.isFinite && self.position>=0 ? self.position:previousPosition
                self.nativeResumePaused=self.playbackPaused
                self.manualRestoreControls=(rate:self.speed,volume:self.volume)
                self.activePlan=result.plan;self.pendingNativeURL=url;self.selectedRoute = .selected(url:url)
                MacPlaybackDiagLogger.write(["event":"referenceDeclaredRefreshCommitted","backend":"macReferenceShared",
                    "bvid":reference.movie.bvid,"cid":reference.cid,"mediaGeneration":mediaID.uuidString,
                    "previousNativeAttemptID":attempt.uuidString,"failureCategory":reason.category.rawValue])
                self.startNativeIfReady()
            }catch{
                guard self.referenceRecovery===reference,self.generation==mediaID,!Task.isCancelled else{return}
                self.audioRecoveryRefreshTask=nil;reference.retire();self.recordTerminalStartupFailure("referenceDeclaredRefreshFailed")
                self.ready=false;self.loadingPlayback=false;self.pendingNativeURL=nil;self.playbackIssue=error.localizedDescription
                self.stopRelay(next:.terminal)
            }
        }
        return true
    }

    private func handleExternalAudioExhaustion(plan:MacDeclaredPlaybackPlan,mediaID:UUID,attempt:UUID,source:String,receipt:SharedAudioAttemptReceipt,
        retainedToken:UUID?=nil,hedgePreparation:MacCompatibleHedgePreparation?=nil){
        guard generation==mediaID,nativeGeneration==attempt else{return}
        if let reference=referenceRecovery,reference.mediaID==mediaID,
           nativeSession.ownsPreparation(attempt),retainedToken==nil {
            if beginReferencePreNativeAudioRecovery(reference,plan:plan,mediaID:mediaID,attempt:attempt,source:source,receipt:receipt){return}
            // A mere rejected early observation never stops a healthy owned
            // video. The ordinary exact join remains the sole consumer.
            if source=="earlyConfirmed302"{return}
            reference.retire();recordTerminalStartupFailure("referenceAudioExhausted")
            ready=false;loadingPlayback=false;nativeStage="独立音频不可用";playbackIssue=DASHAudioRecovery.exhausted
            pendingNativeURL=nil;stopRelay(next:.terminal);return
        }

        if let reference=referenceRecovery,reference.mediaID==mediaID,nativeSession.submittedAttempt==attempt {
            if audioRecoveryRefreshTask != nil{return}
            if beginReferenceNativeAudioRecovery(reference,plan:plan,mediaID:mediaID,attempt:attempt,source:source,receipt:receipt,retainedToken:retainedToken){return}
            reference.retire();if retainedToken != nil{native.stop()}
            recordTerminalStartupFailure("referenceNativeAudioExhausted")
            ready=false;loadingPlayback=false;nativeStage="独立音频不可用";playbackIssue=DASHAudioRecovery.exhausted
            pendingNativeURL=nil;stopRelay(next:.terminal);return
        }
        guard catalog.isCurrentSelection(plan) else{
            if retainedToken != nil{native.stop()}
            invalidateStartupTap("audioReceiptScopeChanged");ready=false;loadingPlayback=false;playbackIssue=CatalogError.changedScope.localizedDescription
            pendingNativeURL=nil;stopRelay(next:.terminal);return
        }
        let hasCurrentReceipt=receipt.isValid && receipt.matchesDeclaredStream(plan.variant.audioStream)
        // A seek-invalidated or mismatched receipt cannot transfer an early
        // request from the old native owner. The one spent request stays spent.
        if !hasCurrentReceipt {cancelEarlyAudioRefresh()}
        let hasConfirmedExhaustion=hasCurrentReceipt && receipt.authorizesCompatibleAudio(for:plan.variant.audioStream)
        // A hard timeout with no owned terminal receipt still has the existing
        // bounded same-spec refresh, but cannot authorize an audio downgrade.
        let failedURLs=hasCurrentReceipt ? receipt.exactFailedURLs : []
        let secondProbeOnlyExhaustion=hasCurrentReceipt && receipt.authorizesSecondCompatibleAudio(for:plan.variant.audioStream)
        let verifiedVideoHost=nativeRelay?.currentVerifiedTransferHost ?? nativeRelay?.currentVerifiedAnchorHostForAudioPreference
        let movie=current,cid=currentCID
        let exact=MacRenditionKey(plan.variant)
        let cdnConfiguration=audioRecoveryCDNConfiguration ?? plan.networkSelection
        audioRecoveryFailedURLs.formUnion(MacAudioRefreshFailureEvidence.eligibleFailures(failedURLs,declared:plan.audioCandidates))
        let eligible=earlyAudioRefreshOwner.canStartOrConsume(attempt:attempt) && MacAudioRefreshRecoveryBudget.allows(attempts:audioRecoveryRefreshAttempts,
            isLoading:audioRecoveryRefreshTask != nil,current:catalog.isCurrentSelection(plan),
            automatic:cdnConfiguration.permits(.current()),networkUnavailable:NetworkPathSnapshot.shared.networkUnavailable == true,
            hasExactRepresentation:exact != nil && movie != nil && cid != nil && plan.manualManifest != nil)
        let decision=MacMPVRecoveryPolicy.recoveryDecision(
            message:DASHAudioRecovery.exhausted,reason:MacMPVRecoveryPolicy.externalAudioExhaustedReason(),
            failedVariantID:plan.variant.id,selectedVariantID:activePlan?.variant.id,hasFallbackVariant:false,
            playURLIsLoading:audioRecoveryRefreshTask != nil,recoveryAttemptCount:audioRecoveryRefreshAttempts,
            maxRecoveryReloadAttempts:1,isPlaybackInvalidatedForNavigation:false,hasPendingNavigationInterruption:false,
            canRequestBoundedPlayURLRefresh:eligible,coordinator:&recoveryCoordinator)
        guard decision.shouldHandleFailure else{if retainedToken != nil{native.stop()};return}
        let compatible:MacDeclaredPlaybackPlan? = {
            guard decision.action == .exhausted,hasConfirmedExhaustion,audioRecoveryRefreshTask==nil,let movie,let cid,
                (!plan.usesAudioCompatibilityFallback || plan.audioContinuitySettings != nil || secondProbeOnlyExhaustion),MacAudioCompatibilityRecoveryBudget.allows(
                    freshAttempts:audioRecoveryRefreshAttempts,compatibilityAttempts:audioRecoveryCompatibilityAttempts,
                    current:catalog.isCurrentSelection(plan),automatic:cdnConfiguration.permits(.current()),
                    networkUnavailable:NetworkPathSnapshot.shared.networkUnavailable == true,
                    runnable:plan.audioCandidates,attemptedFailures:audioRecoveryFailedURLs,knownFailed:plan.knownFailedAudioCandidates,
                    secondProbeOnlyExhaustion:secondProbeOnlyExhaustion),
                let failed=plan.variant.audioStream,audioRecoveryCompatibilityHistory.mayConsider(failed:failed,receipt:receipt)
            else{return nil}
            return catalog.compatibilityAudioRecoveryPlan(movie:movie,cid:cid,original:plan,
                excludedAudioURLs:audioRecoveryFailedURLs.union(audioRecoveryCompatibilityHistory.failedURLs),cdnConfiguration:cdnConfiguration,
                excludedSpecs:audioRecoveryCompatibilityHistory.visitedSpecs,allowSecond:audioRecoveryCompatibilityAttempts==1,
                preferredAudioVideoHost:verifiedVideoHost,reportEligibility:{message in
                    MacPlaybackDiagLogger.write(["event":"audioSpecEligibility","bvid":movie.bvid,"cid":cid,
                        "nativeAttemptID":attempt.uuidString,"summary":message])
                })
        }()
        MacPlaybackDiagLogger.write(["event":"audioExhausted","bvid":movie?.bvid ?? "local",
            "nativeAttemptID":attempt.uuidString,"mediaGeneration":mediaID.uuidString,
            "videoHost":selectedRoute?.displayText ?? "unknown","audioSwitchCount":audioSwitchCount,
            "failureSource":source,"exactFailedCount":failedURLs.intersection(plan.audioCandidates).count,"declaredCandidateCount":plan.audioCandidates.count,
            "failedCandidateIndices":plan.audioCandidates.enumerated().compactMap{failedURLs.contains($0.element) ? $0.offset:nil},
            "chainExcludedExactCount":audioRecoveryFailedURLs.count,"receiptConfirmedExhaustion":hasConfirmedExhaustion,
            "receiptCurrent":hasCurrentReceipt,"nativeRetiredCount":receipt.nativeRetiredFailures.count,
            "compatibleAttempts":audioRecoveryCompatibilityAttempts,"allDeniedBeforeNative":secondProbeOnlyExhaustion,
            "decision":decision.action == .reloadPlayURL ? "refreshExactRendition":(compatible != nil ? "compatibleAudio":"terminal")])
        if let compatible,let url=pendingNativeURL.flatMap({compatible.videoCandidates.contains($0) ? $0:nil}) ?? compatible.videoCandidates.first,
            let movie,let cid,cdnConfiguration.permits(.current()),catalog.isCurrentSelection(compatible),
            let failed=plan.variant.audioStream,let replacement=compatible.variant.audioStream,
            audioRecoveryCompatibilityHistory.commit(failed:failed,replacement:replacement,receipt:receipt) {
            let priorRate=speed,priorVolume=volume
            let canReuse=canRetainAudioRecoveryVideo(from:plan,to:compatible,attempt:attempt,token:retainedToken)
            let retainedPreNativeRound=preNativeVideoRetentionReceipt(from:plan,to:compatible,mediaID:mediaID,attempt:attempt,source:source,receipt:receipt,retainedToken:retainedToken)
            var preparedCompatibility:MacAudioPrecheckResult?
            if !canReuse,source=="precheck",!editingSeek,let prepared=hedgePreparation,
               prepared.mediaID==mediaID,prepared.attempt==attempt,
               MacEarlyAudioRefreshOwnership.matchesPreparedPlan(prepared.plan,compatible,compatibility:true),
               catalog.isCurrentSelection(prepared.plan),let verified=prepared.makeResult(){
                preparedCompatibility=verified
                MacPlaybackDiagLogger.write(["event":"audioCompatibleHedgeConsumed","mediaGeneration":mediaID.uuidString,
                    "previousNativeAttemptID":attempt.uuidString,"probeElapsedMs":prepared.proof.elapsedMs])
            }
            if canReuse,!editingSeek,let prepared=earlyAudioPrechecked,prepared.owner == .compatibility(attempt),
               MacEarlyAudioRefreshOwnership.matchesPreparedPlan(prepared.plan,compatible,compatibility:true){
                preparedCompatibility=prepared.result;earlyAudioPrechecked=nil
            }
            cancelEarlyAudioRefresh()
            if !canReuse,retainedPreNativeRound==nil {if retainedToken != nil{native.stop()};pendingNativeURL=nil;stopRelay()}
            ready=false;loadingPlayback=true;playbackIssue=nil
            nativeStage="同规格音轨不可用，尝试兼容音轨"
            activePlan=compatible;pendingNativeURL=url;selectedRoute = .selected(url:url)
            audioRecoveryCDNConfiguration=cdnConfiguration;manualRestoreControls=(rate:priorRate,volume:priorVolume)
            MacPlaybackDiagLogger.write(["event":"audioCompatibilityCommitted","bvid":movie.bvid,"cid":cid,
                "mediaGeneration":mediaID.uuidString,"previousNativeAttemptID":attempt.uuidString,
                "fromAudioStreamID":plan.variant.audioStream?.id ?? -1,"toAudioStreamID":compatible.variant.audioStream?.id ?? -1,
                "toCodec":compatible.variant.audioStream?.codecs ?? "unknown","toBitrate":compatible.variant.audioStream?.bandwidth ?? 0,
                "reason":audioRecoveryCompatibilityAttempts==2 ? "secondDistinctProbeExhausted":"freshExactExhausted","sameVideoRendition":MacRenditionKey(compatible.variant)==exact,
                "retainedVideoCandidate":canReuse || retainedPreNativeRound != nil])
            if let retainedPreNativeRound,let relay=nativeRelay {
                launchNextPreNativeAudioRound(plan:compatible,relay:relay,retained:retainedPreNativeRound,mediaID:mediaID,attempt:attempt,
                    preparedCompatibility:preparedCompatibility)
            }else if canReuse,let retainedToken {
                startRetainedAudioRecovery(plan:compatible,mediaID:mediaID,attempt:attempt,token:retainedToken,rebuildURL:url,prepared:preparedCompatibility)
            }else{
                // Existing same-attempt precheck result handoff. No new socket,
                // compatibility manager or C3 token/byte proof is synthesized.
                if let preparedCompatibility{audioPrecheckTask=Task{preparedCompatibility}}
                startNativeIfReady()
            }
            return
        }
        if decision.action == .reloadPlayURL, let movie,let cid,exact != nil,
           let loadID=playURLLoadCoordinator.begin(entryIntent:.recovery) {
            // Reserve the single budget synchronously, before any suspension.
            audioRefreshHadGenuineExhaustion=hasConfirmedExhaustion
            if let stream=plan.variant.audioStream,receipt.admittedURLs==Set(plan.audioCandidates){
                audioRecoveryCompatibilityHistory.noteInitialRefreshExhaustion(failed:stream,receipt:receipt,
                    origin:plan.manualManifest?.data.audioRecoveryLaneOrigin)
            }
            audioRecoveryRefreshAttempts += 1
            if source=="earlyConfirmed302" {
                // An intentionally changed ordering, counted separately from
                // ordinary joins. No extra request beyond this existing budget.
                MacPlaybackDiagLogger.write(["event":"earlyTerminalAudioFirst","bvid":movie.bvid,"cid":cid,
                    "mediaGeneration":mediaID.uuidString,"nativeAttemptID":attempt.uuidString,
                    "refreshBudgetReserved":1,"confirmed302Count":receipt.confirmedRedirectFailures.count,
                    "videoAnchorAlreadyVerified":nativeRelay?.currentVerifiedAnchorHostForAudioPreference != nil])
            }
            let earlyToken=earlyAudioRefreshOwner.transfer(attempt:attempt)
            let earlyTask=earlyToken != nil ? earlyAudioFreshTask:nil
            var transferredPrecheck:MacAudioPrecheckResult?
            var transferredPlan:MacDeclaredPlaybackPlan?
            if let earlyToken{
                earlyAudioFreshTask=nil
                if let prepared=earlyAudioPrechecked,prepared.owner == .fresh(earlyToken){
                    transferredPrecheck=prepared.result;transferredPlan=prepared.plan;earlyAudioPrechecked=nil
                }
            }
            audioRecoveryCDNConfiguration=cdnConfiguration
            let excluded=audioRecoveryFailedURLs
            let priorRate=speed,priorVolume=volume
            if retainedToken != nil{native.stop()}
            pendingNativeURL=nil
            stopRelay();ready=false;loadingPlayback=true;playbackIssue=nil
            nativeStage="音频线路失败，刷新同画质播放地址"
            let refreshStart=CACurrentMediaTime()
            MacPlaybackDiagLogger.write(["event":"audioRefreshRequested","bvid":movie.bvid,"cid":cid,"attempt":audioRecoveryRefreshAttempts,
                "previousNativeAttemptID":attempt.uuidString,"mediaGeneration":mediaID.uuidString,"excludedExactCount":excluded.count])
            audioRecoveryRefreshTask=Task{@MainActor [weak self] in
                var reusedPrecheck=false
                defer{
                    earlyTask?.cancel()
                    if let earlyToken{self?.earlyAudioRefreshOwner.finish(earlyToken)}
                    if !reusedPrecheck{transferredPrecheck?.outcome.backupProbeLease?.dispose()}
                }
                guard let self else{return}
                do{
                    guard self.generation==mediaID,self.playURLLoadCoordinator.owns(loadID,entryIntent:.recovery) else{return}
                    let prefetched:MacEarlyAudioFreshResult?
                    if let earlyToken {
                        // A transferred attempt has already spent its one request;
                        // failure/missing task must never launch another PlayURL.
                        guard let earlyTask,self.earlyAudioRefreshOwner.owns(earlyToken) else{throw CatalogError.changedScope}
                        prefetched=try await withTaskCancellationHandler{try await earlyTask.value}onCancel:{earlyTask.cancel()}
                        try Task.checkCancellation();guard self.earlyAudioRefreshOwner.owns(earlyToken),self.generation==mediaID else{throw CatalogError.changedScope}
                        MacPlaybackDiagLogger.write(["event":"earlyAudioRefreshConsumed","bvid":movie.bvid,"cid":cid,"nativeAttemptID":attempt.uuidString,
                            "failedExactOverlapCount":prefetched?.exactAudioURLs.intersection(excluded).count ?? 0])
                    }else{prefetched=nil}
                    var next=try await self.catalog.freshAudioRecoveryPlan(movie:movie,cid:cid,original:plan,
                        excludedAudioURLs:excluded,cdnConfiguration:cdnConfiguration,entryIntent:.recovery,audioHasConfirmedExhaustion:hasConfirmedExhaustion,prefetched:prefetched,
                        preferredAudioVideoHost:verifiedVideoHost)
                    if source=="earlyConfirmed302",verifiedVideoHost==nil,next.redirectTrapContext==nil,
                       let priorTrap=plan.redirectTrapContext,let freshData=next.manualManifest?.data {
                        var carried=MacRedirectTrapContext(data:freshData,codec:priorTrap.codec,
                            isCellularNetwork:priorTrap.isCellularNetwork,probeEvidence:priorTrap.probeEvidence)
                        carried.consumedAlternates=priorTrap.consumedAlternates
                        next.redirectTrapContext=carried
                    }
                    if let earlyToken{self.earlyAudioRefreshOwner.finish(earlyToken)}
                    try Task.checkCancellation()
                    guard self.generation==mediaID,self.playURLLoadCoordinator.owns(loadID,entryIntent:.recovery),
                          self.current?.bvid==movie.bvid,self.currentCID==cid,
                          self.catalog.isCurrentSelection(next),cdnConfiguration.permits(.current()),self.activePlan?.variant.id==plan.variant.id,
                          let url=next.videoCandidates.first else{throw CatalogError.changedScope}
                    self.audioRecoveryRefreshTask=nil;self.audioRecoveryCDNConfiguration=cdnConfiguration
                    if next.usesAudioCompatibilityFallback,let old=plan.variant.audioStream,
                       let replacement=next.variant.audioStream,!MPVAudioCompatibilityPolicy.sameSpec(old,replacement) {
                        guard self.audioRecoveryCompatibilityHistory.commit(failed:old,replacement:replacement,receipt:receipt)
                        else{throw CatalogError.unsupported}
                        MacPlaybackDiagLogger.write(["event":"audioCompatibilityCommitted","bvid":movie.bvid,"cid":cid,
                            "mediaGeneration":mediaID.uuidString,"previousNativeAttemptID":attempt.uuidString,
                            "fromAudioStreamID":plan.variant.audioStream?.id ?? -1,"toAudioStreamID":next.variant.audioStream?.id ?? -1,
                            "toCodec":next.variant.audioStream?.codecs ?? "unknown","toBitrate":next.variant.audioStream?.bandwidth ?? 0,
                            "reason":"freshExactUnavailable","sameVideoRendition":MacRenditionKey(next.variant)==exact])
                    }
                    self.activePlan=next;self.pendingNativeURL=url;self.selectedRoute = .selected(url:url)
                    // Only reuse a probe for the exact newly committed route set;
                    // this does not attach an old video to a fresh signed plan.
                    if let prepared=transferredPlan,let checked=transferredPrecheck,
                       MacEarlyAudioRefreshOwnership.matchesPreparedPlan(prepared,next) {
                        self.audioPrecheckTask=Task{checked}
                        self.activeBackupProbeLease=checked.outcome.backupProbeLease
                        reusedPrecheck=true
                    }
                    self.manualRestoreControls=(rate:priorRate,volume:priorVolume)
                    MacPlaybackDiagLogger.write(["event":"audioRefreshCommitted","bvid":movie.bvid,"cid":cid,"attempt":self.audioRecoveryRefreshAttempts,
                        "previousNativeAttemptID":attempt.uuidString,"mediaGeneration":mediaID.uuidString,
                        "elapsedMs":(CACurrentMediaTime()-refreshStart)*1000,"remainingAudioCandidateCount":next.audioCandidates.count,
                        "compatibilityPlan":next.usesAudioCompatibilityFallback,"precheckTransferred":reusedPrecheck,
                        "precheckTransferStatus":reusedPrecheck ? "transferred" : (earlyToken==nil ? "noReservation":(transferredPrecheck==nil ? "notReadyAtTransfer":"planChanged"))])
                    self.startNativeIfReady()
                }catch{
                    guard !Task.isCancelled,self.generation==mediaID,self.playURLLoadCoordinator.owns(loadID,entryIntent:.recovery),
                          self.current?.bvid==movie.bvid,self.currentCID==cid else{return}
                    self.audioRecoveryRefreshTask=nil;self.nativeSession.reset(to:.terminal);self.recordTerminalStartupFailure("audioRefreshFailed")
                    self.ready=false;self.loadingPlayback=false;self.nativeStage="独立音频不可用";self.playbackIssue=DASHAudioRecovery.exhausted
                    MacPlaybackDiagLogger.write(["event":"audioRefreshFailed","bvid":movie.bvid,"cid":cid,"attempt":self.audioRecoveryRefreshAttempts,
                        "previousNativeAttemptID":attempt.uuidString,"mediaGeneration":mediaID.uuidString,
                        "elapsedMs":(CACurrentMediaTime()-refreshStart)*1000,
                        "reason":(!cdnConfiguration.permits(.current()) || !self.catalog.isCurrentSelection(plan)) ? "scopeChanged":"requestOrExactRenditionUnavailable"])
                }
            }
            return
        }
        if decision.action == .exhausted,secondProbeOnlyExhaustion,audioRefreshHadGenuineExhaustion,
           audioRecoveryRefreshAttempts==1,audioRecoveryRefreshTask==nil,!editingSeek,
           let movie,!movie.isPGC,let cid,let failed=plan.variant.audioStream,
           let manifest=plan.manualManifest,manifest.bvid==movie.bvid,manifest.cid==cid,
           receipt.admittedURLs==Set(plan.audioCandidates),
           let originScope=MPVExhaustedAudioLaneRecovery.OriginScope(bvid:movie.bvid,cid:cid,
               accountMID:plan.accountMID,credentialVersion:plan.credentialVersion,networkGeneration:plan.scope.networkGeneration,
               configured:plan.streamSource,authenticated:catalog.snapshot().isLoggedIn),
           let reservation=audioRecoveryCompatibilityHistory.reserveAlternateLane(failed:failed,receipt:receipt,originScope:originScope,
               freshOrigin:manifest.data.audioRecoveryLaneOrigin,advertised:manifest.data.dash?.audio ?? [],
               excludeBiliMCDN:plan.networkSelection.excludeBiliMCDN),
           let loadID=playURLLoadCoordinator.begin(entryIntent:.recovery) {
            if retainedToken != nil{native.stop()}
            let priorRate=speed,priorVolume=volume
            pendingNativeURL=nil;stopRelay();ready=false;loadingPlayback=true;playbackIssue=nil
            nativeStage="已穷尽音频线路，尝试一次其他官方取流接口"
            MacPlaybackDiagLogger.write(["event":"audioAlternateLaneRequested","bvid":movie.bvid,"cid":cid,
                "mediaGeneration":mediaID.uuidString,"lane":reservation.lane.rawValue,
                "excludedExactCount":reservation.failedURLs.count])
            audioRecoveryRefreshTask=Task{@MainActor [weak self] in
                guard let self else{return}
                let ownerIsCurrent:@MainActor @Sendable ()->Bool={[weak self] in
                    guard let self else{return false}
                    return self.generation==mediaID && self.playURLLoadCoordinator.owns(loadID,entryIntent:.recovery)
                        && self.current?.bvid==movie.bvid && self.currentCID==cid && self.activePlan?.variant==plan.variant
                        && !self.editingSeek && self.catalog.isCurrentSelection(plan) && cdnConfiguration.permits(.current())
                }
                do {
                    let next=try await self.catalog.alternateExhaustedAudioPlan(movie:movie,cid:cid,original:plan,
                        reservation:reservation,cdnConfiguration:cdnConfiguration,
                        preferredAudioVideoHost:verifiedVideoHost,ownerIsCurrent:ownerIsCurrent)
                    try Task.checkCancellation()
                    guard ownerIsCurrent(),let url=next.videoCandidates.first else{throw CatalogError.changedScope}
                    self.audioRecoveryRefreshTask=nil;self.audioRecoveryCDNConfiguration=cdnConfiguration
                    self.activePlan=next;self.pendingNativeURL=url;self.selectedRoute = .selected(url:url)
                    self.manualRestoreControls=(rate:priorRate,volume:priorVolume)
                    MacPlaybackDiagLogger.write(["event":"audioAlternateLaneCommitted","bvid":movie.bvid,"cid":cid,
                        "lane":reservation.lane.rawValue,"eligibleAudioCount":next.audioCandidates.count,
                        "audioStreamID":next.variant.audioStream?.id ?? -1])
                    self.startNativeIfReady()
                }catch{
                    guard self.generation==mediaID,self.playURLLoadCoordinator.owns(loadID,entryIntent:.recovery),
                          self.current?.bvid==movie.bvid,self.currentCID==cid else{return}
                    self.audioRecoveryRefreshTask=nil
                    guard !Task.isCancelled else{return}
                    self.recordTerminalStartupFailure("audioAlternateLaneFailed")
                    self.ready=false;self.loadingPlayback=false;self.nativeStage="独立音频不可用"
                    self.playbackIssue=DASHAudioRecovery.exhausted;self.stopRelay(next:.terminal)
                    MacPlaybackDiagLogger.write(["event":"audioAlternateLaneFailed","bvid":movie.bvid,"cid":cid,
                        "lane":reservation.lane.rawValue,"reason":"requestOrExactRenditionUnavailable"])
                }
            }
            return
        }
        if retainedToken != nil{native.stop()}
        recordTerminalStartupFailure("audioExhausted");ready=false;loadingPlayback=false;nativeStage="独立音频不可用"
        playbackIssue=DASHAudioRecovery.exhausted;pendingNativeURL=nil;stopRelay(next:.terminal)
    }

    /// Reuse only the fresh plan's already loaded exact video. The existing
    /// bounded audio precheck is still required; failed/expired holds rebuild once.
    private func startRetainedAudioRecovery(plan:MacDeclaredPlaybackPlan,mediaID:UUID,attempt:UUID,token:UUID,rebuildURL:URL,
        prepared:MacAudioPrecheckResult?=nil){
        // Round is local to nativeAttemptID; a full native restart begins at one.
        let audioRound=2
        let taskID=UUID()
        retainedAudioRecoveryTaskID=taskID
        audioRecoveryRefreshTask=Task{@MainActor [weak self] in
            guard let self else{prepared?.outcome.backupProbeLease?.dispose();return}
            let result:MacAudioPrecheckResult
            if let prepared{result=prepared}
            else{result=await MacAudioPrecheckAdapter.run(plan,mediaID:mediaID,attempt:attempt,audioRound:audioRound)}
            // Clearing only our task releases the start gate even if a new surface
            // captured the native attempt while the probe was suspended.
            guard self.retainedAudioRecoveryTaskID==taskID else{
                result.outcome.backupProbeLease?.dispose();return
            }
            self.retainedAudioRecoveryTaskID=nil;self.audioRecoveryRefreshTask=nil
            guard !Task.isCancelled,self.generation==mediaID,self.activePlan?.variant==plan.variant else{
                result.outcome.backupProbeLease?.dispose();return
            }
            let completion=self.nativeSession.retainedAudioCompletion(expected:attempt)
            guard completion != .discard else{result.outcome.backupProbeLease?.dispose();return}
            guard self.catalog.isCurrentSelection(plan) else{
                result.outcome.backupProbeLease?.dispose();self.native.stop();self.stopRelay(next:.terminal)
                self.invalidateStartupTap("audioRetainedScopeChanged");self.loadingPlayback=false;self.ready=false
                self.playbackIssue=CatalogError.changedScope.localizedDescription;return
            }
            if completion == .restart {
                result.outcome.backupProbeLease?.dispose()
                self.pendingNativeURL=rebuildURL;self.selectedRoute = .selected(url:rebuildURL)
                // If the surface is still capturing, canStart is false; its
                // existing snapshot completion will invoke this same start gate.
                self.startNativeIfReady();return
            }
            let receipt=SharedAudioAttemptReceipt(admitted:plan.audioCandidates,scopedExcluded:plan.knownFailedAudioCandidates,
                confirmed:result.outcome.confirmedFailedURLs,redirects:result.outcome.confirmedRedirectFailures,
                unconfirmed:result.outcome.unconfirmedProbeURLs,diagnosticProbePlan:result.outcome.diagnosticProbePlan)
            self.audioRecoveryFailedURLs.formUnion(receipt.exactFailedURLs)
            self.audioPrecheckMilliseconds=result.outcome.elapsedMs
            var retainedFields=result.candidates.payload
            retainedFields.merge(["event":"audioRetainedPrecheck","audioRound":audioRound,"bvid":self.current?.bvid ?? "local","nativeAttemptID":attempt.uuidString,
                "elapsedMs":result.outcome.elapsedMs,"confirmedFailedCount":receipt.exactFailedURLs.count,"candidateCount":receipt.admittedURLs.count,
                "audioStreamID":plan.variant.audioStream?.id ?? -1,"allConfirmedUnavailable":result.outcome.allConfirmedUnavailable,
                "precheckTransferred":prepared != nil]){_,new in new}
            MacPlaybackDiagLogger.write(retainedFields)
            let primary=(result.outcome.deferredInitialPrimary ?? result.outcome.audioFiles.first).flatMap(URL.init(string:))
            let ordered=([primary].compactMap{$0}+(result.outcome.fallbackAudio ?? []).compactMap(URL.init(string:))).removingDuplicates()
            if result.outcome.allConfirmedUnavailable || ordered.isEmpty {
                result.outcome.backupProbeLease?.dispose()
                self.native.stop()
                self.handleExternalAudioExhaustion(plan:plan,mediaID:mediaID,attempt:attempt,source:"retainedPrecheck",receipt:receipt)
                return
            }
            self.native.reattachRetainedCompatibility(token:token,generation:attempt,ordered:ordered,declaredAudio:plan.audioCandidates,
                receipt:receipt,lease:result.outcome.backupProbeLease,outerBudget:plan.variant.dynamicRange.isHDR ? 17:6.7,
                authorization:{plan.scope.isCurrent() && plan.networkSelection == .current() && plan.streamSource == .stored()}){[weak self] started in
                Task{@MainActor [weak self] in
                    guard let self,self.generation==mediaID,self.nativeGeneration==attempt,self.activePlan?.variant==plan.variant else{return}
                    guard self.catalog.isCurrentSelection(plan) else{
                        self.native.stop();self.stopRelay(next:.terminal);self.invalidateStartupTap("audioRetainedScopeChanged")
                        self.ready=false;self.loadingPlayback=false;self.playbackIssue=CatalogError.changedScope.localizedDescription;return
                    }
                    MacPlaybackDiagLogger.write(["event":"audioRetainedReattach","bvid":self.current?.bvid ?? "local","nativeAttemptID":attempt.uuidString,
                        "mediaGeneration":mediaID.uuidString,"started":started,"audioCandidateCount":ordered.count,"precheckMs":result.outcome.elapsedMs])
                    if started {self.manualRestoreControls=nil}
                    else {
                        self.native.stop();self.stopRelay();self.pendingNativeURL=rebuildURL
                        self.selectedRoute = .selected(url:rebuildURL);self.startNativeIfReady()
                    }
                }
            }
        }
    }
    private func allowsRetainedAudioRecovery(_ plan:MacDeclaredPlaybackPlan)->Bool {
        MacRetainedAudioCompatibilityPolicy.allowsRecoveryRound(refreshAttempts:audioRecoveryRefreshAttempts,
            compatibilityAttempts:audioRecoveryCompatibilityAttempts,automatic:plan.networkSelection.isAutomatic,
            usesCompatibility:plan.usesAudioCompatibilityFallback)
    }
    private func experimentalAudioUnavailable(){
        invalidateStartupTap("experimentalAudioUnavailable")
        ready=false;loadingPlayback=false
        nativeStage=MPVAudioStartupPrecheck.productionReadyAudioHandoffEnabled ? "音频线路不可用":"实验音频线路不可用"
        playbackIssue=MPVAudioStartupPrecheck.productionReadyAudioHandoffEnabled ? "音频线路不可用，请重试":"实验音频线路不可用，请重试"
        stopRelay(next:.terminal)
    }

    /// Callback arrives only AFTER MacMPVBackend synchronously destroyed the
    /// exact local native handle. Reuse this media owner's actual video Relay,
    /// exact declared raw audio and remaining original deadline, not PlayURL
    /// refresh/precheck or generic failure recovery. New native UUID fences
    /// stale events from the destroyed handle.
    private func rebuildRetiredExperimentalAudio(_ restart:MacMPVBackend.ExperimentalRawRestart,
        prior:MacDeclaredPlaybackPlan?,url:URL,relay:MPVStableVideoRangeRelay?,mediaID:UUID,
        oldAttempt:UUID,fallback:[URL]?){
        guard generation==mediaID,nativeGeneration==oldAttempt,experimentalAudioSpentMediaID==mediaID,
              let prior,let plan=activePlan,prior.variant==plan.variant,prior.scope==plan.scope,
              prior.accountMID==plan.accountMID,prior.credentialVersion==plan.credentialVersion,
              prior.networkSelection==plan.networkSelection,prior.streamSource==plan.streamSource,
              prior.manualManifest?.bvid==plan.manualManifest?.bvid,prior.manualManifest?.cid==plan.manualManifest?.cid,
              prior.manualManifest?.expiresAt==plan.manualManifest?.expiresAt,
              prior.videoCandidates==plan.videoCandidates,prior.audioCandidates==plan.audioCandidates,
              let manifest=plan.manualManifest,PlayURLMediaExpiration.isReusable(expirationDate:manifest.expiresAt),
              catalog.isCurrentSelection(plan),plan.audioCandidates.contains(restart.raw),
              restart.receipt.isValid,restart.receipt.decodedURL==nil,restart.receipt.nativeSubmittedURLs.isEmpty,
              restart.receipt.matchesDeclaredStream(plan.variant.audioStream),
              let relay,nativeRelay===relay,
              MacReadyAudioHandoffPolicy.permitsVideoForAudioRelayRetirement(videoURL:url,relay:relay,approvedCandidates:plan.videoCandidates),
              DispatchTime.now()<restart.deadline,
              let view=nativeSurface,view.window != nil,
              MacMPVMetalHostView.pixelSize(width:view.convertToBacking(view.bounds).width,
                height:view.convertToBacking(view.bounds).height) != nil
        else{restart.lease?.dispose();experimentalAudioUnavailable();return}
        let keepVideoRelay=relay.authorizesLocalPlaybackURL(url)
        let rebuildRelay:MPVStableVideoRangeRelay?
        if keepVideoRelay {
            rebuildRelay=relay
        } else {
            // Video was already .direct; the audio-only loopback listener is no longer needed for raw audio rebuild.
            relay.stop()
            if self.nativeRelay === relay { self.nativeRelay = nil }
            rebuildRelay=nil
        }
        let accountStore=catalog.account,deadline=restart.deadline
        let authorization:@Sendable ()->Bool={
            guard DispatchTime.now()<deadline,plan.scope.isCurrent(),plan.networkSelection == .current(),
                  plan.streamSource == .stored(),PlayURLMediaExpiration.isReusable(expirationDate:manifest.expiresAt) else{return false}
            if keepVideoRelay {
                guard relay.authorizesLocalPlaybackURL(url) else{return false}
            } else {
                guard !url.isFileURL,plan.videoCandidates.contains(url),plan.networkSelection.permitsDeclaredMediaURL(url) else{return false}
            }
            let auth=accountStore.requestAccountScope(for:.playback,multiAccountEnabled:true,guestModeEnabled:false).credential
            return auth.accountMID==plan.accountMID && auth.version==plan.credentialVersion
        }
        catalog.cancelLiveCDNProbe(source:oldAttempt)
        cancelEarlyAudioRefresh()
        audioPrecheckTask=nil;audioLaunchTask=nil
        let next=UUID()
        guard nativeSession.prepareReplacementAfterRetirement(.init(url:url,relay:rebuildRelay,mediaID:mediaID,attempt:next,
            audio:nil,fallback:fallback,deferredPrimary:restart.raw,lease:restart.lease,audioReceipt:restart.receipt,
            absoluteAudioDeadline:deadline,rawRebuildAuthorization:authorization,
            openRawAuthorization:restart.openRawAuthorization),old:oldAttempt,new:next) else {
            restart.lease?.dispose();experimentalAudioUnavailable();return
        }
        activeBackupProbeLease=restart.lease
        ready=false;loadingPlayback=true
        nativeStage=MPVAudioStartupPrecheck.productionReadyAudioHandoffEnabled ? "正在恢复音频线路":"实验音频已退役，恢复直连"
        if let tap=startupTapIntent {
            startupTapAttempt=StartupTapMeasurementLedger.shared.beginAttempt(tap,bvid:current?.bvid ?? "")
            startupStage("prepareMs")
        }
        let rebuildAt=DispatchTime.now()
        MacPlaybackDiagLogger.write(["event":"experimentalAudioRawRebuild","bvid":current?.bvid ?? "local",
            "mediaGeneration":mediaID.uuidString,"previousNativeAttemptID":oldAttempt.uuidString,"nativeAttemptID":next.uuidString,
            "remainingMs":deadline>rebuildAt ? Double(deadline.uptimeNanoseconds-rebuildAt.uptimeNanoseconds)/1e6:0])
        submitPreparedNativeIfReady()
    }

    private func launchNativeEngine(url:URL,relay:MPVStableVideoRangeRelay?,view:MacMPVMetalHostView,mediaID:UUID,attempt:UUID,audio:URL?,fallback:[URL]?,deferredInitialPrimary:URL?,backupProbeLease:MPVAudioStartupPrecheck.BackupProbeLease?,audioReceipt:SharedAudioAttemptReceipt?,
        experimentalAudio:MacMPVBackend.ExperimentalAudioAttachment?=nil,absoluteAudioDeadline:DispatchTime?=nil,
        rawRebuildAuthorization:(@Sendable ()->Bool)?=nil,experimentalAudioLateTake:MacMPVBackend.ExperimentalAudioLateTake?=nil,
        openRawAuthorization:(@Sendable ()->Bool)?=nil,awaitingOverlappedAudio:Bool=false){
        guard validateAudioRecoveryCDN() else{backupProbeLease?.dispose();experimentalAudio?.discard();experimentalAudioLateTake?.discard();return}
        let launchPlan=activePlan
        audioReadyNativeAttempt=nil
        mpvSubmitClock=CACurrentMediaTime();audioReadyMilliseconds=nil;audioReadySinceSubmitMilliseconds=nil;fileLoadedMilliseconds=nil;view.metalLayer.clear();controlsPending=false
        startupStage("loadSubmittedMs")
        startupStage("macSurfaceReadyMs")
        selectedAudioHost=(deferredInitialPrimary ?? audio)?.host
        selectedAudioSpecification=nil;compatibleAudioReceipt=nil
        view.configureDynamicRange(isHDR: activePlan?.variant.dynamicRange.isHDR == true)
        view.synchronizeSurface()
        let drawableSize = view.window == nil ? nil : view.metalLayer.drawableSize
        if !referenceHistory.validateInitialBeforeNativeSubmit(catalog:catalog){nativeResumeTime=0}
        // Snapshot what this load will actually submit after validating the history lease.
        if let tap=startupTapIntent, let measurement=startupTapAttempt, let cid=currentCID {
            StartupTapMeasurementLedger.shared.recordPosition(nativeResumeTime, for:tap, owner:startupMeasurementOwner, cid:cid, attempt:measurement)
        }
        // Keep the verified bytes=0- video startup handoff on resume opens so
        // MPV gets instant moov/sidx framing; discard only on pause/seek/inactive.
        if nativeResumePaused || editingSeek || !NSApp.isActive || view.window?.isKeyWindow != true {
            relay?.discardVideoStartupHandoff()
        }
        if MPVAudioStartupPrecheck.strictReadyAudioHandoffEnabled,
           let late=experimentalAudioLateTake,!late.authorization() {
            late.discard();backupProbeLease?.dispose();experimentalAudioUnavailable();return
        }
        let admittedLateTake:MacMPVBackend.ExperimentalAudioLateTake? = {
            guard let late=experimentalAudioLateTake else{return nil}
            let surfaceVisible = NSApp.isActive && view.window?.isKeyWindow == true && view.window?.isVisible == true &&
                view.window?.occlusionState.contains(.visible) == true && !view.isHiddenOrHasHiddenAncestor &&
                view.alphaValue > 0.01
            if MPVAudioStartupPrecheck.strictReadyAudioHandoffEnabled,
               !MacDesktopResumeTransportPolicy.allowsAdmittingLateOpenAudioTake(
                   hasConfirmedReadyColdProof: launchPlan?.confirmedReadyStartupProof != nil,
                   resumeTime: nativeResumeTime,
                   resumePaused: nativeResumePaused,
                   editingSeek: editingSeek,
                   gesturePreviewActive: gesturePreviewSeconds != nil,
                   surfaceVisible: surfaceVisible,
                   localAdmissionAllowed: late.localAdmission?() != false) {
                launchPlan?.confirmedReadyStartupProof?.retirePreparation(ownerID:mediaID,attempt:.desktop(attempt))
                pendingReadyAudioAdmission?.retire();pendingReadyAudioAdmission=nil
                late.discard();return nil
            }
            return late
        }()
        let timingObserver:MacMPVBackend.StartupTimingObserver?
        if let intent=startupTapIntent,let measurementID=startupTapAttempt{
            timingObserver={nativeID,timing in
                Task{@MainActor in
                    let fields=timing.fields(tapAt:intent.at)
                    // The dedicated attempt event survives terminal failure or a
                    // successor, but only the active measurement may merge it.
                    var event=fields
                    event["event"]="startupNativeTimingV1";event["clockBasis"]=intent.measurementOnly ? "admissionMonotonic":"tapMonotonic"
                    event["bvid"]=intent.bvid;event["tapID"]=intent.id.uuidString
                    event["attemptID"]=measurementID.uuidString;event["nativeAttemptID"]=nativeID.uuidString
                    MacPlaybackDiagLogger.write(event.reduce(into:[String:Any]()){$0[$1.key]=$1.value})
                    StartupTapMeasurementLedger.shared.evidence(intent,attempt:measurementID,values:fields)
                }
            }
        }else{timingObserver=nil}
        // immutable identifiers, never read the subsequently active window.
        let evidenceBVID=current?.bvid ?? "local",evidenceTapID=startupTapIntent?.id.uuidString ?? "-"
        let evidenceTapAttempt=startupTapAttempt?.uuidString ?? "-"
        let audioEvidenceScope=launchPlan?.scope
        let audioObserver:MacMPVBackend.AudioEvidenceObserver={nativeID,evidence in
            var fields=evidence.payload
            if let terminal=evidence.terminalEvidence {
                if let scope=audioEvidenceScope,scope.isCurrent(),nativeID==attempt,
                   terminal["networkEpoch"]==String(scope.networkGeneration) {
                    for (key,value) in terminal{fields[key]=value}
                } else {
                    fields["audioTerminalCorrelation"]="unavailable"
                    fields["nativeTransportEvidence"]="unobserved"
                }
            }
            fields.merge(["event":"nativeAudioEvidenceV1","bvid":evidenceBVID,"tapID":evidenceTapID,"tapAttemptID":evidenceTapAttempt,
                "mediaGeneration":mediaID.uuidString,"nativeAttemptID":nativeID.uuidString]){_,new in new}
            MacPlaybackDiagLogger.write(fields)
        }
        let directVideoEvidenceEligible = relay==nil && (activePlan.map { plan in
            plan.networkSelection.isAutomatic && SameRepresentationRouteCandidateSelector.declaresExactVideoURL(
                url,stream:plan.variant.videoStream)
        } ?? false)
        let launchRouteKind: String? = launchPlan.map { plan in
            MacDirectSingleDURLMilestones.routeKind(
                hasRelay: relay != nil,
                isProgressiveFastStart: plan.variant.isProgressiveFastStart,
                isLocalFile: url.isFileURL
            )
        }
        let isDirectSingleDURL = launchRouteKind == MacDirectSingleDURLMilestones.directSingleDURLRouteKind
        let launchTapIntent = startupTapIntent
        let launchTapAttempt = startupTapAttempt
        if let intent=launchTapIntent,let measurementID=launchTapAttempt,let plan=launchPlan,let routeKind=launchRouteKind {
            var fields=[
                "nativeRouteKind":routeKind,"nativeSubmittedQuality":String(plan.variant.quality),
                "nativeSubmittedCodecFamily":plan.variant.videoStream?.videoCodecFamily.storageToken ?? "unknown",
                "nativeSubmittedHost":relay != nil ? "ownedLoopback" : MPVStableVideoRangeRelay.strictCDNHostLabel(for:url.host),
                "nativeSelectedDeclaredHost":MPVStableVideoRangeRelay.strictCDNHostLabel(for:selectedRoute?.host),
                "nativeFinalOriginEvidence":relay != nil ? "relayUnobservedAtSubmit" : "directRedirectUnobserved",
                "nativeExpectsExternalAudio":plan.expectsExternalAudio ? "1":"0",
                "localAudioVerifiedObserved":"false"
            ]
            if relay==nil,let index=plan.videoCandidates.firstIndex(where:{$0.absoluteString==url.absoluteString}){
                fields["nativeDeclaredCandidateIndex"]=String(index)
            }
            if MacRawDrawableObservation.experimentEnabled {
                // A raw sidecar may be delivered after the qualified terminal
                // row. Publish the immutable submit owner on that row before
                // launching native playback; the offline collector joins
                // both events by exact owner/epoch, never BVID or arrival time.
                fields["mediaGeneration"]=mediaID.uuidString
                fields["nativeAttemptID"]=attempt.uuidString
                fields["networkGeneration"]=String(plan.scope.networkGeneration)
            }
            StartupTapMeasurementLedger.shared.evidence(intent,attempt:measurementID,values:fields)
        }
        let rawObserver: (@Sendable(MacRawDrawableObservation.Sample)->Void)?
        if MacRawDrawableObservation.experimentEnabled,
           let intent=startupTapIntent,let measurementID=startupTapAttempt,
           let measuredPlan=activePlan,let bvid=current?.bvid,let cid=currentCID,
           let rawWindow=view.window,NSApp.isActive,rawWindow.isVisible,
           rawWindow.occlusionState.contains(.visible),!view.isHiddenOrHasHiddenAncestor,view.alphaValue>0.01,
           MacDesktopResumeTransportPolicy.allowsZeroStartColdObservation(
               resumeTime:nativeResumeTime,resumePaused:nativeResumePaused,
               editingSeek:editingSeek,gesturePreviewActive:gesturePreviewSeconds != nil),
           intent.matches(bvid:bvid,cid:cid,now:CACurrentMediaTime()),catalog.isCurrentSelection(measuredPlan) {
            rawObserver={ [weak self,weak view,weak rawWindow] sample in
                Task { @MainActor [weak self,weak view,weak rawWindow] in
                    guard let self,let view,let rawWindow,self.generation==mediaID,
                          self.nativeGeneration==sample.ticket.id,sample.ticket.id==attempt,
                          self.startupTapIntent?.id==intent.id,
                          self.startupTapAttempt==measurementID || self.startupMediaSnapshotEligibleNativeID==attempt,
                          self.current?.bvid==bvid,self.currentCID==cid,
                          self.activePlan?.variant==measuredPlan.variant,self.catalog.isCurrentSelection(measuredPlan),
                          self.nativeSurface===view,view.window===rawWindow,
                          NSApp.isActive,rawWindow.isVisible,rawWindow.occlusionState.contains(.visible),
                          !view.isHiddenOrHasHiddenAncestor,view.alphaValue>0.01,
                          !self.playbackPaused,!self.editingSeek,self.gesturePreviewSeconds==nil,
                          sample.presentedAt>=intent.at else{return}
                    let ledger=StartupTapMeasurementLedger.shared
                    let key=sample.kind == .firstAfterNativeLoadfile ? "rawFirstDrawableMs":"rawAfterReadyDrawableMs"
                    ledger.stage(intent,attempt:measurementID,name:key,at:sample.presentedAt)
                    ledger.stage(intent,attempt:measurementID,name:"nativeRawDrawableArmedMs",at:sample.ticket.armedAt)
                    if let readyAt=sample.readyAt{ledger.stage(intent,attempt:measurementID,name:"nativeReadyGateMs",at:readyAt)}
                    func offset(_ at:Double)->String {String(format:"%.1f",(at-intent.at)*1000)}
                    var fields:[String:Any]=[
                        "event":"startupRawDrawableV1","clockBasis":intent.measurementOnly ? "admissionMonotonic":"tapMonotonic","rawKind":sample.kind.rawValue,
                        "bvid":bvid,"cid":cid,"tapID":intent.id.uuidString,"attemptID":measurementID.uuidString,
                        "mediaGeneration":mediaID.uuidString,"nativeAttemptID":attempt.uuidString,
                        "networkGeneration":String(measuredPlan.scope.networkGeneration),
                        "rawDrawableMs":offset(sample.presentedAt),"rawDrawableCheckoutMs":offset(sample.checkoutAt),
                        "rawDrawableObservedMs":offset(sample.observedAt),"rawDrawableArmedMs":offset(sample.ticket.armedAt),
                        "rawDrawableMainDeliveryMs":offset(CACurrentMediaTime()),
                        "rawDrawableObservationDelayMs":String(format:"%.1f",max(0,(sample.observedAt-sample.presentedAt)*1000)),
                        "loadingOverlayAtObservation":self.loadingPlayback && !self.ready ? 1:0,
                        "surfaceOwnerVerified":1,"presentationEvidence":MacRawDrawableObservation.Sample.presentationEvidence,
                        "visiblePixels":"unknown","exactVideoPTS":"unknown","audible":"unverified"
                    ]
                    if let readyAt=sample.readyAt{fields["nativeReadyGateMs"]=offset(readyAt)}
                    MacPlaybackDiagLogger.write(fields)
                }
            }
        }else{rawObserver=nil}
        startupStage("macNativeEnqueueMs")
        let nativeEnqueueAt=CACurrentMediaTime()
        if preflightJoinTelemetry?.attempt == attempt {
            preflightJoinTelemetry?.nativeEnqueueAt = nativeEnqueueAt
        }
        let capturedPreflightJoin = (preflightJoinTelemetry?.attempt == attempt) ? preflightJoinTelemetry : nil
        if let intent=startupTapIntent,let measurementID=startupTapAttempt,let capturedPreflightJoin {
            StartupTapMeasurementLedger.shared.evidence(intent,attempt:measurementID,
                values:capturedPreflightJoin.evidenceFields(tapAt:intent.at))
        }
        let postVerifyObserver: MacMPVBackend.AudioPostVerifyObserver? = {
            let capturedIntent = startupTapIntent
            let capturedMeasurement = startupTapAttempt
            let capturedBVID = evidenceBVID
            let capturedTapID = evidenceTapID
            let capturedTapAttempt = evidenceTapAttempt
            return { nativeID, timing in
                var fields = timing.diagPayload(tapAt: capturedIntent?.at)
                fields["event"] = "audioPostVerifyTimingV1"
                fields["clockBasis"] = capturedIntent?.measurementOnly == true ? "admissionMonotonic":"tapMonotonic"
                fields["bvid"] = capturedBVID
                fields["tapID"] = capturedTapID
                fields["tapAttemptID"] = capturedTapAttempt
                fields["mediaGeneration"] = mediaID.uuidString
                fields["nativeAttemptID"] = nativeID.uuidString
                MacPlaybackDiagLogger.write(fields)
                if let capturedIntent, let capturedMeasurement {
                    let evidence = timing.evidenceFields(tapAt: capturedIntent.at)
                    Task { @MainActor in
                        StartupTapMeasurementLedger.shared.evidence(capturedIntent, attempt: capturedMeasurement, values: evidence)
                    }
                }
            }
        }()
        if let relay,nativeRelay===relay,let plan=launchPlan,let intent=startupTapIntent,!intent.measurementOnly,let measurementID=startupTapAttempt,
           StartupTapMeasurementLedger.shared.active(intent,attempt:measurementID),
           MacDesktopResumeTransportPolicy.allowsZeroStartColdObservation(
               resumeTime:nativeResumeTime,resumePaused:nativeResumePaused,editingSeek:editingSeek) {
            relay.admitNativeBodyHealthSample(sessionID:attempt.uuidString,planScope:plan.scope,playbackURL:url)
        }
        let qualifiedObserver: (@Sendable (UUID, Double, Double, Double) -> Void)?
        if let intent = startupTapIntent, let measurementID = startupTapAttempt {
            qualifiedObserver = { [weak self, weak view] observedID, armedAt, presentedAt, observedAt in
                Task { @MainActor [weak self, weak view] in
                    guard let self, let view, self.generation == mediaID, self.nativeGeneration == observedID,
                          self.startupTapAttempt == measurementID, self.nativeSurface === view,
                          NSApp.isActive, let window = view.window, window.isVisible, window.occlusionState.contains(.visible),
                          !view.isHiddenOrHasHiddenAncestor, view.alphaValue > 0.01,
                          !self.playbackPaused, !self.editingSeek, self.gesturePreviewSeconds == nil else { return }
                    let wasActive = StartupTapMeasurementLedger.shared.active(intent, attempt: measurementID)
                    StartupTapMeasurementLedger.shared.stage(intent, attempt: measurementID, name: "videoAdvanceMs", at: armedAt)
                    StartupTapMeasurementLedger.shared.complete(intent, attempt: measurementID,
                        presentedAt: presentedAt, armedAt: armedAt, observedAt: observedAt)
                    if wasActive, !StartupTapMeasurementLedger.shared.active(intent, attempt: measurementID) {
                        self.startupMediaSnapshotEligibleNativeID = observedID
                    }
                    self.startupTapAttempt = nil
                }
            }
        } else { qualifiedObserver = nil }
        let lateCallbackAuthorization=admittedLateTake?.authorization
        native.start(url:url,audioURL:audio,fallbackAudio:fallback,deferredInitialPrimary:deferredInitialPrimary,backupProbeLease:backupProbeLease,declaredAudio:activePlan?.audioCandidates ?? [],audioAttemptReceipt:audioReceipt,
                    allowsRetainedCompatibility:activePlan.map(allowsRetainedAudioRecovery) ?? false,
                    directVideoEvidenceEligible:directVideoEvidenceEligible,
                    resumeTime:nativeResumeTime,paused:nativeResumePaused,restoreControls:manualRestoreControls,forceHardwareDecode:activePlan?.requiresHardwareDecode ?? true,relay:relay,layer:view.metalLayer,
                    drawableSize:drawableSize,generation:attempt,observeStartupVideo:startupTapAttempt != nil,
                    onStartupTiming:timingObserver,onAudioEvidence:audioObserver,onRawDrawable:rawObserver,
                    onQualifiedDrawable:qualifiedObserver,
                    experimentalAudio:experimentalAudio,absoluteAudioDeadline:absoluteAudioDeadline,
                    rawRebuildAuthorization:rawRebuildAuthorization,restoreMute:nativeResumeMuted,
                    experimentalAudioLateTake:admittedLateTake,openRawAuthorization:openRawAuthorization,
                    isDirectSingleDURL:isDirectSingleDURL,awaitingOverlappedAudio:awaitingOverlappedAudio,
                    onAudioPostVerify:postVerifyObserver){[weak self] resultID,status in
            Task { @MainActor [weak self] in
                guard let self,self.generation==mediaID,self.nativeGeneration==resultID else{
                    if case .experimentalAudioRetired(let restart)=status{restart.lease?.dispose()}
                    return
                }
                if case .experimentalPlaybackRetired(let retirement)=status {
                    // The native queue already destroyed the exact accepted
                    // token's handle. A network epoch change may invalidate
                    // its old plan, but must not change the user's account or
                    // subject. Reuse ordinary recovery once at the requested
                    // seek position; no new user tap, no repeat experiment.
                    let auth=self.catalog.snapshot()
                    guard let prior=launchPlan,let plan=self.activePlan,let movie=self.current,
                          let cid=self.currentCID,retirement.owner.mediaBVID==movie.bvid,
                          retirement.owner.cid==cid,retirement.owner.attempt == .desktop(resultID),
                          let relay,self.nativeRelay===relay,
                          relay.scope.sessionID==retirement.owner.relayScope.sessionID,
                          relay.scope.accountScope==retirement.owner.relayScope.accountScope,
                          retirement.owner.selectedAudio==prior.variant.audioStream,
                          retirement.owner.relayScope.representationID==MPVStableVideoRangeRelay.experimentalAudioRepresentationID(retirement.owner.selectedAudio),
                          prior.variant==plan.variant,prior.accountMID==plan.accountMID,
                          prior.credentialVersion==plan.credentialVersion,
                          auth.accountMID==prior.accountMID,auth.version==prior.credentialVersion,
                          retirement.target.isFinite,retirement.target>=0 else{
                        self.stopRelay(next:.terminal);self.ready=false;self.loadingPlayback=false
                        self.playbackIssue=CatalogError.changedScope.localizedDescription;return
                    }
                    MacPlaybackDiagLogger.write(["event":"experimentalAudioAcceptedSeekRecovery",
                        "bvid":movie.bvid,"cid":cid,"nativeAttemptID":resultID.uuidString])
                    let rate=self.speed,fullscreen=self.isPlayerFullscreen
                    self.open(movie,preferredCID:cid,preservingPlayerFullscreen:fullscreen,entryIntent:.recovery,
                        playbackIntentOverride:!retirement.paused,rateOverride:rate,
                        experimentalRecoveryResume:(seconds:retirement.target,muted:retirement.muted))
                    return
                }
                if let plan=self.activePlan,!self.catalog.isCurrent(plan){
                    if case .experimentalAudioRetired(let restart)=status{restart.lease?.dispose()}
                    self.close();return
                }
                // Queue authorization is checked before publishing each
                // late raw event. MainActor delivery is asynchronous; repeat
                // the exact same owner check before startup recovery, health
                // or readiness side effects. Never fence ordinary post-ready
                // playback with an expired startup proof.
                if let lateCallbackAuthorization {
                    let requiresOwner:Bool
                    switch status {
                    case .audioReady,.audioTrying,.audioFailed,.audioExhausted,.advancing:
                        requiresOwner = true
                    case .failed:
                        requiresOwner = !self.ready
                    default:
                        requiresOwner = false
                    }
                    if requiresOwner,!lateCallbackAuthorization(){
                        // A queued startup callback must neither publish stale
                        // health nor retire an already accepted healthy stream.
                        if !self.ready {self.experimentalAudioUnavailable()}
                        return
                    }
                }
                switch status {
                case .experimentalPlaybackRetired:return
                case .experimentalAudioRetired(let restart):
                    self.rebuildRetiredExperimentalAudio(restart,prior:launchPlan,url:url,relay:relay,mediaID:mediaID,
                        oldAttempt:resultID,fallback:fallback)
                case .experimentalAudioUnavailable:
                    self.experimentalAudioUnavailable()
                case .loaded(let milestones):
                    self.startupStage("fileLoadedMs")
                    let matchesLaunchPlanRoute = self.activePlan?.variant == launchPlan?.variant
                    let expectedDURLRoute = matchesLaunchPlanRoute ? (launchRouteKind ?? "none") : "none"
                    if resultID == attempt,
                       let intent = launchTapIntent, let id = launchTapAttempt,
                       self.startupTapIntent?.id == intent.id,
                       self.startupTapAttempt == id,
                       let milestones {
                        StartupTapMeasurementLedger.shared.evidence(
                            intent,
                            attempt: id,
                            values: milestones.fields(
                                tapAt: intent.at,
                                expectedAttemptID: resultID,
                                expectedRouteKind: expectedDURLRoute
                            )
                        )
                    }
                    if isDirectSingleDURL,
                       matchesLaunchPlanRoute,
                       resultID == attempt,
                       launchTapAttempt == nil
                           || self.startupTapAttempt == launchTapAttempt
                           || self.startupMediaSnapshotEligibleNativeID == attempt,
                       let durlMilestones = milestones?.directSingleDURLMilestones,
                       durlMilestones.matches(attemptID: resultID, expectedRouteKind: expectedDURLRoute) {
                        var durlPayload = durlMilestones.diagPayload(tapAt: launchTapIntent?.at)
                        durlPayload["event"] = "directSingleDURLMilestonesV1"
                        durlPayload["clockBasis"] = "tapMonotonic"
                        durlPayload["bvid"] = evidenceBVID
                        durlPayload["tapID"] = evidenceTapID
                        durlPayload["tapAttemptID"] = evidenceTapAttempt
                        durlPayload["mediaGeneration"] = mediaID.uuidString
                        durlPayload["nativeAttemptID"] = resultID.uuidString
                        MacPlaybackDiagLogger.write(durlPayload)
                    }
                    self.nativeStage="媒体已打开，等待播放"
                    if let submitted=self.mpvSubmitClock{self.fileLoadedMilliseconds=(CACurrentMediaTime()-submitted)*1000}
                case .restart(let milestones):
                    self.startupStage("restartMarkerMs")
                    let matchesLaunchPlanRoute = self.activePlan?.variant == launchPlan?.variant
                    let expectedDURLRoute = matchesLaunchPlanRoute ? (launchRouteKind ?? "none") : "none"
                    if resultID == attempt,
                       let intent = launchTapIntent, let id = launchTapAttempt,
                       self.startupTapIntent?.id == intent.id,
                       self.startupTapAttempt == id,
                       let milestones {
                        StartupTapMeasurementLedger.shared.evidence(
                            intent,
                            attempt: id,
                            values: milestones.fields(
                                tapAt: intent.at,
                                expectedAttemptID: resultID,
                                expectedRouteKind: expectedDURLRoute
                            )
                        )
                    }
                    if let submitted=self.mpvSubmitClock{self.rawRestartMilliseconds=(CACurrentMediaTime()-submitted)*1000}
                case .advancing(let readyAt):
                    if let intent=self.startupTapIntent,let id=self.startupTapAttempt {
                        StartupTapMeasurementLedger.shared.stage(intent,attempt:id,name:"nativeReadyGateMs",at:readyAt)
                    }
                    self.manualRestoreControls=nil
                    if !self.ready {self.recordHistory()}
                    self.ready=true;self.loadingPlayback=false;self.nativeStage="MPV"
                    if self.playbackPaused || self.drawableMilliseconds != nil { self.loadSupplementalIfNeeded() }
                    if self.restartMilliseconds==nil,let submitted=self.mpvSubmitClock{
                        self.restartMilliseconds=(CACurrentMediaTime()-submitted)*1000
                        // A marker is separate from actual presentation. First callback after
                        // playback restart is conservative and is never attributed to an old generation.
                        view.metalLayer.arm(id:resultID){[weak self] observedID,presentedAt in
                            Task{@MainActor [weak self] in
                                guard let self,self.generation==mediaID,self.nativeGeneration==observedID,
                                      let opened=self.mediaOpenClock,presentedAt>=opened else{return}
                                self.drawableMilliseconds=(presentedAt-opened)*1000
                                self.loadSupplementalIfNeeded()
                                if let plan=self.activePlan,let movie=self.current,let cid=self.currentCID,
                                   NSApp.isActive,view.window?.isVisible==true,
                                   view.window?.occlusionState.contains(.visible)==true,!self.playbackPaused {
                                    self.catalog.refreshLiveCDNProbeAfterPresentation(plan:plan,source:observedID,bvid:movie.bvid,cid:cid)
                                }
                                if let trace=self.manualRenditionTrace, presentedAt>=trace.start {
                                    self.manualRenditionTrace=nil
                                    MacPlaybackDiagLogger.write(["event":"manualRenditionDrawable","id":trace.id.uuidString,
                                        "scope":"first observed CAMetal drawable after restart (not PTS-verified)","to":trace.to.testIdentifier,
                                        "tapToDrawableMs":(presentedAt-trace.start)*1000,"cid":self.currentCID ?? 0])
                                }
                            }
                        }
                    }
                case .qualifiedVideoAdvancing(let nativeAdvancedAt):
                    if let intent=self.startupTapIntent,let id=self.startupTapAttempt {
                        StartupTapMeasurementLedger.shared.stage(intent,attempt:id,name:"nativeVideoAdvanceGateMs",at:nativeAdvancedAt)
                    }
                    guard let intent=self.startupTapIntent,let measurementID=self.startupTapAttempt,
                        StartupTapMeasurementLedger.shared.active(intent,attempt:measurementID),
                        NSApp.isActive,let window=view.window,window.isVisible,window.occlusionState.contains(.visible),
                        !view.isHiddenOrHasHiddenAncestor,view.alphaValue>0.01,!self.playbackPaused,!self.editingSeek,self.gesturePreviewSeconds==nil else{return}
                    StartupTapMeasurementLedger.shared.stage(intent, attempt: measurementID, name: "videoAdvanceMs", at: nativeAdvancedAt)
                    if qualifiedObserver == nil {
                        let armedAt=CACurrentMediaTime()
                        view.metalLayer.armQualified(id:resultID,at:armedAt){[weak self,weak view] observedID,presentedAt,observedAt in
                            Task{@MainActor [weak self,weak view] in
                                guard let self,let view,self.generation==mediaID,self.nativeGeneration==observedID,
                                    self.startupTapAttempt==measurementID,self.nativeSurface===view,
                                    NSApp.isActive,let window=view.window,window.isVisible,window.occlusionState.contains(.visible),
                                    !view.isHiddenOrHasHiddenAncestor,view.alphaValue>0.01,
                                    !self.playbackPaused,!self.editingSeek,self.gesturePreviewSeconds==nil else{return}
                                let wasActive=StartupTapMeasurementLedger.shared.active(intent,attempt:measurementID)
                                StartupTapMeasurementLedger.shared.complete(intent,attempt:measurementID,
                                    presentedAt:presentedAt,armedAt:armedAt,observedAt:observedAt)
                                if wasActive,!StartupTapMeasurementLedger.shared.active(intent,attempt:measurementID) {
                                    self.startupMediaSnapshotEligibleNativeID=observedID
                                }
                                self.startupTapAttempt=nil
                            }
                        }
                    }
                case .ended:
                    self.invalidateStartupTap("endedBeforeQualifiedDrawable")
                    self.playbackPaused=true;self.nativeResumePaused=true;self.loadingPlayback=false;self.nativeStage="播放结束"
                    self.handlePlaybackCompletion(mediaID:mediaID,attempt:resultID)
                case .closed:
                    self.cancelPlaybackCompletion()
                    self.invalidateStartupTap("nativeClosedBeforeQualifiedDrawable")
                    self.ready=false;self.loadingPlayback=false;self.nativeStage="播放结束";self.stopRelay(next:.terminal)
                case .audioTrying(let host,let audioURL):
                    guard self.audioReadyNativeAttempt != resultID else{return}
                    self.selectedAudioHost=host;self.audioSwitchCount+=1;self.nativeStage="切换独立音频"
                    self.beginEarlyAudioRefreshIfEligible(receipt:audioReceipt,audioURL:audioURL,mediaID:mediaID,attempt:resultID)
                    self.beginCompatibilityPrecheckIfEligible(receipt:audioReceipt,audioURL:audioURL,mediaID:mediaID,attempt:resultID)
                case .audioReady(let host, let audioURL, let localAudioVerified):
                    self.audioReadyNativeAttempt=resultID
                    self.cancelEarlyAudioRefresh();self.earlyAudioRefreshOwner.settleReady()
                    self.disposeActiveBackupProbeLease()
                    self.startupStage("audioReadyMs")
                    if let intent=self.startupTapIntent,let measurement=self.startupTapAttempt {
                        StartupTapMeasurementLedger.shared.evidence(
                            intent,
                            attempt:measurement,
                            values:["localAudioVerifiedObserved":localAudioVerified ? "true":"false"])
                    }
                    self.selectedAudioHost=host
                    if let audioURL,let plan=self.activePlan,plan.audioCandidates.contains(audioURL),let stream=plan.variant.audioStream {
                        self.selectedAudioSpecification=MacObservedAudioSpec(stream:stream,compatibility:plan.usesAudioCompatibilityFallback)
                        if let movie=self.current,let cid=self.currentCID {
                            self.compatibleAudioReceipt=MacAudioContinuityReceipt(plan:plan,url:audioURL,mediaID:mediaID,nativeAttempt:resultID,bvid:movie.bvid,cid:cid)
                        }
                    }
                    // Keep legacy media-open clock for existing diagnostics consumers.
                    // New attempt metric uses MainActor delivery time, like FILE_LOADED.
                    let deliveredAt=CACurrentMediaTime()
                    if let opened=self.mediaOpenClock{self.audioReadyMilliseconds=(deliveredAt-opened)*1000}
                    if let submitted=self.mpvSubmitClock{
                        let elapsed=(deliveredAt-submitted)*1000
                        self.audioReadySinceSubmitMilliseconds=elapsed
                        let isAudioCompatFallback=self.selectedAudioSpecification?.compatibility ?? false
                        var fields:[String:Any]=["event":"audioReady","bvid":self.current?.bvid ?? "local",
                            "nativeAttemptID":resultID.uuidString,"mediaGeneration":mediaID.uuidString,
                            "audioHost":MPVStableVideoRangeRelay.strictCDNHostLabel(for:host),
                            "localAudioVerifiedObserved":localAudioVerified,
                            "audioCompatibilityFallback":isAudioCompatFallback,
                            "audioReadySinceSubmitMs":elapsed,"clockBasis":"mainActorDeliverySinceMPVSubmit",
                            "evidence":"decodedInputGate","audible":"unverified",
                            "refreshAttemptCount":self.audioRecoveryRefreshAttempts,
                            "manualRendition":self.manualRenditionTrace != nil]
                        if let spec=self.selectedAudioSpecification {
                            fields["audioStreamID"]=spec.streamID ?? -1
                            fields["audioCodec"]=spec.codec ?? "unknown"
                            fields["audioBitrate"]=spec.bitrate ?? 0
                        }
                        if let trace=self.manualRenditionTrace{fields["manualRenditionID"]=trace.id.uuidString}
                        if let loaded=self.fileLoadedMilliseconds,elapsed>=loaded{fields["fileLoadedToAudioReadyMs"]=elapsed-loaded}
                        MacPlaybackDiagLogger.write(fields)
                    }
                    if let plan=self.activePlan,plan.scope.isCurrent(),!plan.scope.isUnknown{MPVExternalAudioHostAvoidance.shared.clear(host:host,scope:plan.scope)}
                case .audioFailed(let host,let reason):
                    MacPlaybackDiagLogger.write(["event":"audioFailed","bvid":self.current?.bvid ?? "local","nativeAttemptID":resultID.uuidString,
                        "mediaGeneration":mediaID.uuidString,"audioHost":MPVStableVideoRangeRelay.strictCDNHostLabel(for:host),"reason":reason])
                    if let plan=self.activePlan,plan.scope.isCurrent(),!plan.scope.isUnknown{MPVExternalAudioHostAvoidance.shared.markAvoided(host:host,scope:plan.scope,reason:reason)}
                case .audioExhausted(let receipt,let retainedToken):
                    guard let exhaustedPlan=self.activePlan else{return}
                    // Immutable shared exact receipt, not out-of-order failure callbacks.
                    self.handleExternalAudioExhaustion(plan:exhaustedPlan,mediaID:mediaID,attempt:resultID,source:"native",receipt:receipt,retainedToken:retainedToken)
                case .failed(let code,let reason):
                    if let reference=self.referenceRecovery,reference.mediaID==mediaID,let plan=self.activePlan {
                        if self.deferReferenceTerminalReconnect(reference,plan:plan,reason:reason,mediaID:mediaID,attempt:resultID){return}
                        if let retry=reference.reserveVideoRetry(plan:plan,reason:reason,currentAttempt:.desktop(resultID),
                            actualDeclaredURL:relay==nil ? url:self.pendingNativeURL,actualDirect:relay==nil,
                            existingExcluded:self.confirmedUnplayableVideoURLs,hasPresented:self.ready,
                            ownerCurrent:self.nativeSession.submittedAttempt==resultID && !self.editingSeek && !self.manualSwitchPending),
                           let alternate=retry.plan.videoCandidates.first {
                            self.recoveryAttemptCount=reference.videoRecoveryAttempts
                            self.stopRelay();self.activePlan=retry.plan;self.pendingNativeURL=alternate;self.selectedRoute = .selected(url:alternate)
                            self.nativeStage="共享同画质线路恢复"
                            MacPlaybackDiagLogger.write(["event":retry.action,"backend":"macReferenceShared","bvid":reference.movie.bvid,"nativeAttemptID":resultID.uuidString])
                            self.startNativeIfReady();return
                        }
                        if self.beginReferenceDeclaredNativeRefresh(reference,plan:plan,reason:reason,mediaID:mediaID,attempt:resultID){return}
                        reference.retire();self.recordTerminalStartupFailure("referenceNativeVideoFailure")
                        self.ready=false;self.loadingPlayback=false;self.pendingNativeURL=nil
                        self.playbackIssue="MPV 打开失败（代码 \(code)）";self.stopRelay(next:.terminal);return
                    }
                    let activeVariantID=self.activePlan?.variant.id ?? "local"
                    let decision=MacMPVRecoveryPolicy.recoveryDecision(
                        message:reason.playbackMessage,
                        reason:reason,
                        failedVariantID:activeVariantID,
                        selectedVariantID:activeVariantID,
                        hasFallbackVariant:false,
                        playURLIsLoading:false,
                        recoveryAttemptCount:self.recoveryAttemptCount,
                        maxRecoveryReloadAttempts:self.maxRecoveryReloadAttempts,
                        isPlaybackInvalidatedForNavigation:false,
                        hasPendingNavigationInterruption:false,
                        canRequestBoundedPlayURLRefresh:false,
                        coordinator:&self.recoveryCoordinator)
                    let provenDirectURL:URL? = reason.directVideoOpenReceipt.flatMap { receipt in
                        guard receipt.attempt == .desktop(resultID),relay==nil,
                              receipt.exactURL.absoluteString==url.absoluteString else{return nil}
                        return receipt.exactURL
                    }
                    if let plan=self.activePlan,
                       let movie=self.current,
                       let cid=self.currentCID,
                       let failedURL=provenDirectURL ?? self.pendingNativeURL,
                       decision.shouldMarkFailedVariant,
                       self.catalog.isCurrentSelection(plan)
                    {
                        let accountScope=(plan.accountMID.map(String.init) ?? "guest")+"|"+String(plan.credentialVersion)
                        let retryKey=SameRepresentationRouteRetryBudget.Key(
                            videoID:movie.bvid,cid:cid,accountScope:accountScope,networkGeneration:plan.scope.networkGeneration)
                        let allowsRetry=VideoDetailPlaybackRecoveryCoordinator.allowsSameRepresentationRouteRetry(
                            reason:reason,
                            hasAttemptedBefore:self.routeRetryBudget.hasSpent(for:retryKey),
                            usesAutomaticCDNSelection:plan.networkSelection.isAutomatic,
                            isVideoMode:true,
                            isOffline:false,
                            isLiveStream:false,
                            isMPVEngine:true,
                            hasPresentedPlayback:self.ready)
                        if allowsRetry{
                            let memoryKey=MPVChainFailedVideoURLMemory.Key.make(
                                bvid:movie.bvid,cid:cid,videoStream:plan.variant.videoStream,
                                accountScope:accountScope,networkGeneration:plan.scope.networkGeneration)
                            self.chainFailedVideoURLMemory.validate(against:memoryKey)
                            self.chainFailedVideoURLMemory.record([failedURL],for:memoryKey)
                            let excluded=self.confirmedUnplayableVideoURLs.union(self.chainFailedVideoURLMemory.urls(for:memoryKey))
                            let alternate=MacMPVRecoveryPolicy.selectSameRepresentationAlternate(
                                for:plan.variant,
                                confirmedFailedDirectURL:provenDirectURL,
                                usesAutomaticCDNSelection:plan.networkSelection.isAutomatic,
                                excludedURLs:excluded,
                                excludeBiliMCDN:plan.networkSelection.excludeBiliMCDN,
                                healthSummary:{host in PlaybackCDNRouteHealthStore.shared.summary(host:host,scope:plan.scope)})
                            if self.recoveryAttemptCount < self.maxRecoveryReloadAttempts,
                               let alternateURL=alternate?.videoURL,BiliDeclaredMediaPolicy.acceptsRelay(alternateURL){
                                self.routeRetryBudget.markSpent(for:retryKey)
                                self.recoveryAttemptCount += 1
                                self.stopRelay()
                                self.pendingNativeURL=alternateURL
                                self.selectedRoute = .selected(url:alternateURL)
                                self.nativeStage="切换同画质线路"
                                MacPlaybackDiagLogger.write(["event":"sameRepRouteRetry","bvid":movie.bvid,"code":Int(code),"reason":reason.category.rawValue,"videoOnlyProof":provenDirectURL != nil,"videoHost":self.selectedRoute?.displayText ?? "unknown"])
                                self.startNativeIfReady()
                                return
                            }
                            if !self.ready,
                               plan.networkSelection.isAutomatic,
                               self.recoveryAttemptCount < self.maxRecoveryReloadAttempts
                            {
                                if let provenDirectURL { self.confirmedUnplayableVideoURLs.insert(provenDirectURL) }
                                let codecExcluded = excluded.union([failedURL])
                                if let replacement = plan.sameQualityCleanRedirectAlternative(excludingFailedURLs: codecExcluded),
                                   self.catalog.isCurrentSelection(replacement),
                                   let alternateURL = replacement.videoCandidates.first,
                                   BiliDeclaredMediaPolicy.acceptsRelay(alternateURL)
                                {
                                    self.recoveryAttemptCount += 1
                                    self.stopRelay()
                                    self.nativeSession.reset(to: .idle)
                                    self.activePlan = replacement
                                    self.pendingNativeURL = alternateURL
                                    self.selectedRoute = .selected(url: alternateURL)
                                    self.nativeStage = "同清晰度切换编码"
                                    MacPlaybackDiagLogger.write(["event":"mpvSameQualityCodecFallback","bvid":movie.bvid,"code":Int(code),"reason":reason.category.rawValue,
                                        "fromCodec":plan.variant.codec ?? "unknown","toCodec":replacement.variant.codec ?? "unknown",
                                        "videoHost":MPVStableVideoRangeRelay.strictCDNHostLabel(for: alternateURL.host)])
                                    self.startNativeIfReady()
                                    return
                                }
                            }
                        }
                    }
                    self.recordTerminalStartupFailure("engineFailure: \(reason.category.rawValue) (\(code))")
                    MacPlaybackDiagLogger.write(["event":"mpvFailed","bvid":self.current?.bvid ?? "local","code":Int(code),"reason":reason.category.rawValue,"videoHost":self.selectedRoute?.displayText ?? "unknown"])
                    self.ready=false;self.loadingPlayback=false;self.playbackIssue="MPV 打开失败（代码 \(code)）";self.stopRelay(next:.terminal)
                }
            }
        }
        // The single native command has been enqueued before automatic sidecars.
        if let capturedPreflightJoin {
            var joinPayload = capturedPreflightJoin.diagPayload(tapAt: startupTapIntent?.at)
            joinPayload["event"] = "preflightJoinTimingV1"
            joinPayload["clockBasis"] = "tapMonotonic"
            joinPayload["bvid"] = evidenceBVID
            joinPayload["tapID"] = evidenceTapID
            joinPayload["tapAttemptID"] = evidenceTapAttempt
            joinPayload["mediaGeneration"] = mediaID.uuidString
            joinPayload["nativeAttemptID"] = attempt.uuidString
            MacPlaybackDiagLogger.write(joinPayload)
        }
        releaseStartupSidecars(mediaID:mediaID,reason:"nativeEnqueued")
    }

#endif
    let catalog = DesktopCatalog.shared
    private var startupHoverTask:Task<Void,Never>?
    private var startupHoverID:String?
    private var visiblePreloadTask:Task<Void,Never>?
    private var visiblePreloadSelection=StableVisiblePreloadSelection<DesktopCatalog.StartupWarmKey>()
    private var stableVisiblePreloadBudget=StableVisiblePreloadBudget()
    private var feedScrollSettleTask:Task<Void,Never>?
    private var visiblePreloadScheduleTask:Task<Void,Never>?
    private var needsVisiblePreloadReschedule=false
    private static let visiblePreloadCoalesceNanoseconds:UInt64=100_000_000
    private(set) var visibleFeedGeneration=UUID()
    private var visibleFeedMovies:[String:Movie]=[:]
    private var visibleFeedCandidates:[String:MacFeedPreloadCandidate]=[:]
    private var feedScrollState:MacFeedPreloadScrollState = .settled
    #if DEBUG
    private var viewportDiagnosticBudget=MacViewportStartupDiagnosticBudget()
    private func noteViewportStartupDecision(_ decision:MacViewportStartupDecision,generation owner:UUID,
        movie:Movie?=nil,bvid:String?=nil,candidate:MacFeedPreloadCandidate?=nil,ticket:UUID?=nil,rank:Int?=nil,
        extra:[String:Any]=[:],now:Double=CACurrentMediaTime()){
        let target=movie?.bvid ?? bvid
        guard viewportDiagnosticBudget.shouldEmit(generation:owner,currentGeneration:visibleFeedGeneration,
            decision:decision,bvid:target,ticket:ticket) else{return}
        let lane:String=switch section{case .recommend:"home";case .popular:"popular";case .dynamic:"dynamic";default:"other"}
        var fields:[String:Any]=["event":"preloadViewportDecisionV1","decision":decision.rawValue,
            "feedGeneration":owner.uuidString,"source":"viewport","feedLane":lane]
        if let target{fields["bvid"]=target}
        if let movie{fields["hasDeclaredCID"]=(movie.startupCID ?? 0)>0}
        if let candidate {
            if candidate.visibleRatio.isFinite{fields["visibleRatio"]=candidate.visibleRatio}
            let dwell=(now-candidate.firstVisibleAt)*1000
            if dwell.isFinite,dwell>=0{fields["continuousDwellMs"]=dwell}
        }
        if let ticket{fields["ticketID"]=ticket.uuidString}
        if let rank{fields["eligibleRank"]=rank}
        if decision == .environmentBlocked {
            fields.merge(catalog.viewportStartupEnvironmentObservation()){left,_ in left}
            fields["observedPlaybackBandwidthConstrained"]=playbackDiagnostics.pausedForCache
        }
        for (key,value) in extra{fields[key]=value}
        MacPlaybackDiagLogger.write(fields)
    }
    #endif
    func prepareCardStartup(_ movie:Movie,intent:PlaybackEntryIntent){
        // During current-source startup the active playback owns resources.
        guard intent.isSpeculative,NSApp.isActive,!loadingPlayback,current?.bvid != movie.bvid,
            !movie.isPGC,DesktopCatalog.watchPage(movie) != nil else{return}
        if !intent.isPressed,startupHoverID==movie.bvid{return}
        startupHoverTask?.cancel();startupHoverTask=nil;startupHoverID=nil
        cancelVisibleTop1Preload()
        if intent.isPressed{
            // A press is an admission edge, not persistent viewport state.
            catalog.prewarmStartup(movie,intent:intent,
                activePlaybackBandwidthConstrained:loadingPlayback || playbackDiagnostics.pausedForCache,
                isFocusedOtherPlayback:current != nil && !playbackPaused,source:"press")
            return
        }
        startupHoverID=movie.bvid
        let owner=visibleFeedGeneration,identity=catalog.startupSpeculationIdentity(movie)
        startupHoverTask=Task(priority:intent.priority){[weak self] in
            do{try await Task.sleep(nanoseconds:StableVisiblePreloadBudget.dwellNanoseconds)}catch{return}
            guard let self,!Task.isCancelled,NSApp.isActive,self.visibleFeedGeneration==owner,
                self.startupHoverID==movie.bvid,!self.loadingPlayback,self.current?.bvid != movie.bvid,
                self.catalog.startupSpeculationIdentity(movie)==identity else{return}
            self.catalog.prewarmStartup(movie,intent:intent,
                activePlaybackBandwidthConstrained:self.loadingPlayback || self.playbackDiagnostics.pausedForCache,
                isFocusedOtherPlayback:self.current != nil && !self.playbackPaused,source:"hover")
        }
    }
    func endCardStartupHover(_ movie:Movie){
        guard startupHoverID==movie.bvid else{return}
        startupHoverTask?.cancel();startupHoverTask=nil;startupHoverID=nil
        catalog.cancelPendingStartupWarmup(for:movie.bvid,preservingPressed:true)
        scheduleVisibleTop1Preload()
    }
    private var lastFeedScrollOffsetSample:(offsetY:Double,time:CFTimeInterval)?
    func updateVisibleFeedCard(_ movie:Movie,frame:CGRect,viewportHeight:CGFloat,generation:UUID){
        guard generation==visibleFeedGeneration,current==nil,fileTitle==nil,viewportHeight > 1, frame.height > 1 else{return}
        let visibleTop=max(0,min(viewportHeight,frame.minY))
        let visibleBottom=max(0,min(viewportHeight,frame.maxY))
        let visibleHeight=max(0,visibleBottom-visibleTop)
        let ratio=Double(visibleHeight/frame.height)
        if ratio <= 0.01 {
            removeVisibleFeedCard(bvid:movie.bvid,generation:generation)
            return
        }
        let halfViewport=Double(viewportHeight)/2.0
        let signedOffset=max(-1.0,min(1.0,(Double(frame.midY)-halfViewport)/max(1.0,halfViewport)))
        updateVisibleFeedCard(movie,visibleRatio:ratio,centerDistanceNormalized:abs(signedOffset),signedCenterOffsetNormalized:signedOffset)
    }
    func updateVisibleFeedCard(_ movie:Movie,visibleRatio:Double,centerDistanceNormalized:Double,signedCenterOffsetNormalized:Double){
        guard section == .recommend || section == .popular || section == .dynamic else{return}
        guard !loadingPlayback,current?.bvid != movie.bvid,!movie.isPGC,
            DesktopCatalog.watchPage(movie) != nil else{return}
        let now=CACurrentMediaTime()
        let previous=visibleFeedCandidates[movie.bvid]
        let wasContinuouslyVisible=previous.map{$0.visibleRatio >= MacFeedPreloadRanker.minimumVisibleRatio} == true
        let firstVisibleAt=wasContinuouslyVisible && visibleRatio >= MacFeedPreloadRanker.minimumVisibleRatio ? (previous?.firstVisibleAt ?? now):now
        visibleFeedMovies[movie.bvid]=movie
        visibleFeedCandidates[movie.bvid]=MacFeedPreloadCandidate(
            bvid:movie.bvid,
            visibleRatio:visibleRatio,
            centerDistanceNormalized:centerDistanceNormalized,
            signedCenterOffsetNormalized:signedCenterOffsetNormalized,
            firstVisibleAt:firstVisibleAt)
        requestVisibleTop1PreloadSchedule()
    }
    func removeVisibleFeedCard(bvid:String,generation:UUID){
        guard generation==visibleFeedGeneration else{return}
        visibleFeedCandidates.removeValue(forKey:bvid)
        visibleFeedMovies.removeValue(forKey:bvid)
        catalog.cancelPendingStartupWarmup(for:bvid,preservingPressed:true)
        requestVisibleTop1PreloadSchedule()
    }
    private func requestVisibleTop1PreloadSchedule(){
        needsVisiblePreloadReschedule=true
        let now=CACurrentMediaTime()
        if (now-feedScrollState.lastChangedAt)<=0.25,
           abs(feedScrollState.velocityPointsPerSecond)>MacFeedPreloadRanker.maximumScrollVelocityPointsPerSecond {
            return
        }
        guard visiblePreloadScheduleTask==nil else{return}
        let owner=visibleFeedGeneration
        visiblePreloadScheduleTask=Task(priority:.utility){@MainActor [weak self] in
            do{try await Task.sleep(nanoseconds:Self.visiblePreloadCoalesceNanoseconds)}catch{return}
            guard let self,!Task.isCancelled else{return}
            self.visiblePreloadScheduleTask=nil
            guard self.visibleFeedGeneration==owner,self.needsVisiblePreloadReschedule else{return}
            self.needsVisiblePreloadReschedule=false
            self.scheduleVisibleTop1Preload()
        }
    }
    func noteFeedScrollOffset(_ offsetY:Double,generation:UUID){
        guard generation==visibleFeedGeneration,current==nil,fileTitle==nil else{return}
        let now=CACurrentMediaTime()
        if let prev=lastFeedScrollOffsetSample {
            let dt=now - prev.time
            if dt >= 0.012 {
                let velocity=(offsetY - prev.offsetY) / dt
                lastFeedScrollOffsetSample=(offsetY,now)
                noteFeedScrollVelocity(velocity)
            }
        } else {
            lastFeedScrollOffsetSample=(offsetY,now)
        }
    }
    func noteFeedScrollVelocity(_ velocityPointsPerSecond:Double){
        feedScrollState=MacFeedPreloadScrollState(velocityPointsPerSecond:velocityPointsPerSecond,lastChangedAt:CACurrentMediaTime())
        feedScrollSettleTask?.cancel()
        let owner=visibleFeedGeneration
        // The last geometry event can still carry high velocity. Explicitly revisit after silence.
        feedScrollSettleTask=Task(priority:.utility){[weak self] in
            do{try await Task.sleep(nanoseconds:250_000_000)}catch{return}
            guard let self,!Task.isCancelled,self.visibleFeedGeneration==owner else{return}
            self.feedScrollState = .settled
            self.feedScrollSettleTask=nil
            self.visiblePreloadScheduleTask?.cancel()
            self.visiblePreloadScheduleTask=nil
            self.needsVisiblePreloadReschedule=false
            self.scheduleVisibleTop1Preload()
        }
        if abs(velocityPointsPerSecond) > MacFeedPreloadRanker.maximumScrollVelocityPointsPerSecond {
            visiblePreloadScheduleTask?.cancel()
            visiblePreloadScheduleTask=nil
            needsVisiblePreloadReschedule=false
            cancelVisibleTop1Preload()
            startupHoverTask?.cancel();startupHoverTask=nil;startupHoverID=nil
            catalog.cancelPendingStartupWarmup(preservingPressed:true)
        } else {
            requestVisibleTop1PreloadSchedule()
        }
    }
    private func scheduleVisibleTop1Preload(){
        guard NSApp.isActive,current==nil,fileTitle==nil,!loadingPlayback,startupHoverID==nil,
            catalog.allowsOrdinaryStartupSpeculation(activePlaybackBandwidthConstrained:playbackDiagnostics.pausedForCache,
                isFocusedOtherPlayback:false) else{
            #if DEBUG
            let reason:MacViewportStartupDecision = !NSApp.isActive ? .appInactive:
                (current != nil || fileTitle != nil || loadingPlayback) ? .detailOpenOrLoading:
                startupHoverID != nil ? .hoverOwns:.environmentBlocked
            noteViewportStartupDecision(reason,generation:visibleFeedGeneration)
            #endif
            cancelVisibleTop1Preload();return
        }
        let now=CACurrentMediaTime()
        let scroll=(now-feedScrollState.lastChangedAt)>0.25 ? MacFeedPreloadScrollState.settled : feedScrollState
        let candidates=Array(visibleFeedCandidates.values)
        let eligibleDwell=MacStartupMetadataExperiment.enabled(MacStartupMetadataExperiment.viewportKey)
        if let waiting=visiblePreloadSelection.awaitingCompletion{
            if let live=visibleFeedMovies[waiting.key.bvid],
               let candidate=visibleFeedCandidates[live.bvid],candidate.visibleRatio>=MacFeedPreloadRanker.minimumVisibleRatio,
               catalog.startupSpeculationIdentity(live)==waiting.key{return}
            cancelVisibleTop1Preload()
            catalog.cancelPendingStartupWarmup(for:waiting.key.bvid,preservingPressed:true)
        }
        let ranked:[String]
        if eligibleDwell {
            let coverage=catalog.visibleStartupCoverage()
            let visible=Set(candidates.filter{$0.visibleRatio>=MacFeedPreloadRanker.minimumVisibleRatio}.map(\.bvid))
            // Do not drain the whole grid/evict two useful predictions merely
            // because completion invokes this scheduler again. An opened item
            // leaves the prediction lane; other visible candidates then qualify.
            guard coverage.predictions.intersection(visible).count<StartupReadyRetentionClass.predictionCapacity
            else{
                #if DEBUG
                noteViewportStartupDecision(.readyCoverageFull,generation:visibleFeedGeneration)
                #endif
                cancelVisibleTop1Preload();return
            }
            ranked=MacFeedPreloadRanker.eligibleTopTwo(candidates:candidates,scrollState:scroll,now:now){
                !coverage.ready.contains($0) && stableVisiblePreloadBudget.canRecord($0,now:now) && visibleFeedMovies[$0] != nil
            }
        }else{
            guard let first=MacFeedPreloadRanker.selectTop1(candidates:candidates,scrollState:scroll,minimumDwellSeconds:0,now:now)
            else{
                #if DEBUG
                noteViewportStartupDecision(abs(scroll.velocityPointsPerSecond)>MacFeedPreloadRanker.maximumScrollVelocityPointsPerSecond
                    ? .fastScroll:.noVisibleCandidate,generation:visibleFeedGeneration)
                #endif
                cancelVisibleTop1Preload();return
            }
            let second=MacFeedPreloadRanker.selectTop1(candidates:candidates.filter{$0.bvid != first.bvid},scrollState:scroll,minimumDwellSeconds:0,now:now)
            ranked=StableVisiblePreloadWindow.topTwo([first.bvid]+[second?.bvid].compactMap{$0})
        }
        guard let bvid=ranked.first(where:{stableVisiblePreloadBudget.canRecord($0)}),let movie=visibleFeedMovies[bvid],
              let initialCandidate=visibleFeedCandidates[bvid] else{
            #if DEBUG
            let reason:MacViewportStartupDecision = abs(scroll.velocityPointsPerSecond)>MacFeedPreloadRanker.maximumScrollVelocityPointsPerSecond
                ? .fastScroll : candidates.contains(where:{$0.visibleRatio>=MacFeedPreloadRanker.minimumVisibleRatio})
                ? .readyOrBudgetBlocked:.noVisibleCandidate
            noteViewportStartupDecision(reason,generation:visibleFeedGeneration)
            #endif
            cancelVisibleTop1Preload();return
        }
        let delay=eligibleDwell ? MacFeedPreloadRanker.remainingDwellNanoseconds(firstVisibleAt:initialCandidate.firstVisibleAt,now:now)
            : StableVisiblePreloadBudget.dwellNanoseconds
        let identity=catalog.startupSpeculationIdentity(movie),owner=visibleFeedGeneration
        #if DEBUG
        let priorTicket=visiblePreloadSelection.active
        #endif
        guard let ticket=visiblePreloadSelection.select(identity) else{return}
        #if DEBUG
        if let priorTicket {
            noteViewportStartupDecision(.replaced,generation:owner,movie:visibleFeedMovies[priorTicket.key.bvid],bvid:priorTicket.key.bvid,
                candidate:visibleFeedCandidates[priorTicket.key.bvid],ticket:priorTicket.id)
        }
        noteViewportStartupDecision(.dwellScheduled,generation:owner,movie:movie,candidate:initialCandidate,
            ticket:ticket.id,rank:ranked.firstIndex(of:bvid).map{$0+1},extra:["remainingDwellMs":Double(delay)/1_000_000],now:now)
        #endif
        visiblePreloadTask?.cancel()
        visiblePreloadTask=Task(priority:.utility){[weak self] in
            if delay>0 {do{try await Task.sleep(nanoseconds:delay)}catch{return}}
            guard let self,!Task.isCancelled else{return}
            var advance=false
            defer{
                if self.visibleFeedGeneration==owner,self.visiblePreloadSelection.finish(ticket){
                    self.visiblePreloadTask=nil
                    if advance,!Task.isCancelled{self.scheduleVisibleTop1Preload()}
                }
            }
            let now=CACurrentMediaTime()
            guard NSApp.isActive,self.visibleFeedGeneration==owner,self.visiblePreloadSelection.owns(ticket),
                self.current==nil,self.fileTitle==nil,!self.loadingPlayback,self.startupHoverID==nil,
                let candidate=self.visibleFeedCandidates[movie.bvid],candidate.visibleRatio>=MacFeedPreloadRanker.minimumVisibleRatio,
                now-candidate.firstVisibleAt>=Double(StableVisiblePreloadBudget.dwellNanoseconds)/1_000_000_000,
                (now-self.feedScrollState.lastChangedAt)>0.25 || abs(self.feedScrollState.velocityPointsPerSecond)<=MacFeedPreloadRanker.maximumScrollVelocityPointsPerSecond,
                let liveMovie=self.visibleFeedMovies[movie.bvid],self.catalog.startupSpeculationIdentity(liveMovie)==identity,
                self.catalog.allowsOrdinaryStartupSpeculation(activePlaybackBandwidthConstrained:self.playbackDiagnostics.pausedForCache,
                    isFocusedOtherPlayback:false),self.stableVisiblePreloadBudget.canRecord(movie.bvid) else{
                #if DEBUG
                if self.visiblePreloadSelection.owns(ticket){
                    self.noteViewportStartupDecision(.eligibilityLost,generation:owner,movie:movie,
                        candidate:self.visibleFeedCandidates[movie.bvid],ticket:ticket.id,now:now)
                }
                #endif
                return
            }
            #if DEBUG
            self.noteViewportStartupDecision(.dwellElapsed,generation:owner,movie:liveMovie,candidate:candidate,ticket:ticket.id,now:now)
            #endif
            if eligibleDwell,self.catalog.visibleStartupCoverage().ready.contains(liveMovie.bvid){
                #if DEBUG
                self.noteViewportStartupDecision(.coalescedReady,generation:owner,movie:liveMovie,candidate:candidate,ticket:ticket.id,now:now)
                #endif
                advance=true;return
            }
            let outcome=self.catalog.prewarmStartup(liveMovie,intent:.visibleCandidate,
                activePlaybackBandwidthConstrained:self.playbackDiagnostics.pausedForCache,isFocusedOtherPlayback:false,source:"viewport",sequential:true)
            self.stableVisiblePreloadBudget.recordAdmission(outcome,for:movie.bvid)
            #if DEBUG
            let decision:MacViewportStartupDecision = switch outcome {
            case .admitted:.admitted
            case .joined:.joined
            case .ready:.coalescedReady
            case .declined:.declined
            }
            self.noteViewportStartupDecision(decision,generation:owner,movie:liveMovie,candidate:candidate,ticket:ticket.id)
            #endif
            if outcome == .declined {advance=true;return}
            guard self.visiblePreloadSelection.markAwaitingCompletion(ticket) else{return}
            let completed=await self.catalog.awaitVisibleStartupReady(liveMovie,identity:identity)
            guard !Task.isCancelled,self.visibleFeedGeneration==owner,self.visiblePreloadSelection.owns(ticket),
                  self.catalog.startupSpeculationIdentity(liveMovie)==identity else{return}
            self.stableVisiblePreloadBudget.recordCompletion(for:movie.bvid,completed:completed)
            #if DEBUG
            self.noteViewportStartupDecision(completed ? .ready:.notReady,generation:owner,movie:liveMovie,
                candidate:self.visibleFeedCandidates[movie.bvid],ticket:ticket.id)
            #endif
            // A terminal miss cools down this BVID and advances to the next eligible Top-2.
            advance=true
        }
    }
    private func cancelVisibleTop1Preload(){
        // Account for cancellation while the exact viewport ticket is still owned.
        // A late completion cannot refresh the cooldown of a replacement ticket.
        if let ticket=visiblePreloadSelection.awaitingCompletion,visiblePreloadSelection.owns(ticket){
            stableVisiblePreloadBudget.recordCompletion(for:ticket.key.bvid,completed:false)
        }
        #if DEBUG
        if let ticket=visiblePreloadSelection.active {
            noteViewportStartupDecision(.cancelled,generation:visibleFeedGeneration,movie:visibleFeedMovies[ticket.key.bvid],bvid:ticket.key.bvid,
                candidate:visibleFeedCandidates[ticket.key.bvid],ticket:ticket.id)
        }
        #endif
        visiblePreloadTask?.cancel();visiblePreloadTask=nil;visiblePreloadSelection.clear()
    }
    private func retireViewportStartup(){
        visiblePreloadScheduleTask?.cancel();visiblePreloadScheduleTask=nil
        needsVisiblePreloadReschedule=false
        cancelVisibleTop1Preload()
        visibleFeedGeneration=UUID()
        startupHoverTask?.cancel();startupHoverTask=nil;startupHoverID=nil
        feedScrollSettleTask?.cancel();feedScrollSettleTask=nil
        visibleFeedCandidates.removeAll();visibleFeedMovies.removeAll()
        lastFeedScrollOffsetSample=nil;feedScrollState = .settled
        // Closing a detail only retires the viewport, not the feed admission budget.
    }
    private func clearCardStartup(){
        retireViewportStartup()
        stableVisiblePreloadBudget.invalidate(resetsBudget:true)
        catalog.cancelPendingStartupWarmup()
    }

    private var activePlan:MacDeclaredPlaybackPlan?
    private var listGeneration=UUID()
    private var closeCompletion:Task<CFTimeInterval?,Never>?
    private var closeDrainReceipt:MacCloseDrainReceipt?
    private var loadTask: Task<Void,Never>?
    // The same logical PlayURL owner used by the mobile detail loader. Native
    // generation/session ownership still fences renderer and window callbacks.
    private var playURLLoadCoordinator = PlayURLLoadCoordinator()
    private var requestedPlaybackCID: Int?
    private var observation: NSKeyValueObservation?
    private(set) var generation = UUID() { didSet { seekUndo.reset() } }
    var seekUndoScope: PlayerSeekUndoScope? {
        guard ready, current != nil, duration > 0 else { return nil }
        return .desktop(attempt: playbackInputActivationID, network: NetworkPathSnapshot.shared.networkGeneration)
    }
    private let localHistory = MacLocalHistory(catalog: DesktopCatalog.shared)
    private var historyWriteOwner: SharedPlaybackHistoryWriteOwner?
    private let historyProgressLane = SharedPlaybackHistoryProgressLane()
    private var finalizingHistoryPlaybackID: UUID? {catalog.referenceHistoryFinalization.mediaID}
#if canImport(Libmpv)
    private let referenceHistory = SharedReferenceHistoryCoordinator()
#endif
    private var accountScopes:[BiliAccountPurpose:BiliAccountCredentialSnapshot]=[:]
    init(){
        CiliDesktopAppDelegate.register(self)
        accountScopes=Dictionary(uniqueKeysWithValues:BiliAccountPurpose.allCases.map{($0,catalog.snapshot($0))})
        Task { @MainActor [weak self] in
            self?.reloadHistory()
        }
#if canImport(Libmpv)
        reconnectConnectivityObserver=NotificationCenter.default.publisher(for:.biliPlaybackConnectivityDidChange)
            .receive(on:RunLoop.main).sink{[weak self] _ in Task{@MainActor in
                guard NetworkPathSnapshot.shared.networkUnavailable==false else{return}
                _=self?.resumeDeferredReferenceReconnect()
            }}
#endif
        #if DEBUG
        if MacDynamicRailFixture.enabled { section = .dynamic }
        #endif
    }
    deinit {
        searchResolveTask?.cancel()
        supplementalTask?.cancel()
        subtitleTask?.cancel()
        commentTask?.cancel()
        relatedTask?.cancel()
        startupSidecarDeadlineTask?.cancel()
        startupHoverTask?.cancel()
        visiblePreloadTask?.cancel()
        visiblePreloadScheduleTask?.cancel()
        feedScrollSettleTask?.cancel()
        closeCompletion?.cancel()
        loadTask?.cancel()
#if canImport(Libmpv)
        reconnectConnectivityObserver?.cancel()
        audioPrecheckTask?.cancel()
        experimentalAudioPrepareTask?.cancel()
        audioRecoveryRefreshTask?.cancel()
        earlyAudioFreshTask?.cancel()
        earlyAudioVerificationTask?.cancel()
        audioLaunchTask?.cancel()
        surfaceWaitTask?.cancel()
        relayStartTask?.cancel()
        relayStartOp?.cancel()
        overlappedAudioDeliveryTask?.cancel()
        playbackCompletionTask?.cancel()
        manualSwitchTask?.cancel()
#endif
    }
    func reloadHistory(){history=localHistory.entries}
    private func dynamicBrowseContext()->DynamicBrowseContext{
        DynamicBrowseContext(auth:catalog.snapshot(.dynamicFeed),hostMID:dynamicHostMID,
            blocksAds:UserDefaults.standard.object(forKey:CiliDynamicFilterStorage.ads) as? Bool ?? true,
            blocksGoods:UserDefaults.standard.object(forKey:CiliDynamicFilterStorage.goods) as? Bool ?? true,
            blocksCharging:UserDefaults.standard.bool(forKey:CiliDynamicFilterStorage.charging),
            keywords:CiliKeywordPreferencePolicy.dynamicKeywords())
    }
    private func clearDynamicFeedLane(){
        dynamicLoadedContext=nil;dynamicOffset=nil;dynamicAllItems=[];dynamicVisibleWindow.reset()
        dynamicVisitedCursors=[];dynamicServerHasMore=false;dynamicItems=[];canLoadMore=false
    }
    private func retainDynamicFeed(_ context:DynamicBrowseContext){
        guard section == .dynamic,dynamicBrowseContext()==context else{return}
        dynamicLoadedContext=context
        // Bound retained material as well as target count. An unusually deep
        // scroll keeps the active feed, but doesn't retain an unbounded second copy.
        guard dynamicAllItems.count<=400 else{retainedDynamicFeeds.invalidate(hostMID:context.hostMID);return}
        retainedDynamicFeeds.store(.init(allItems:dynamicAllItems,window:dynamicVisibleWindow,offset:dynamicOffset,
            visited:dynamicVisitedCursors,serverHasMore:dynamicServerHasMore),hostMID:context.hostMID,context:context)
    }
    @discardableResult private func restoreDynamicFeedIfPresent(_ context:DynamicBrowseContext)->Bool{
        guard section == .dynamic,dynamicBrowseContext()==context,
              let saved=retainedDynamicFeeds.restore(hostMID:context.hostMID,context:context) else{return false}
        clearCardStartup();listGeneration=UUID();loading=false;listIssue=nil
        dynamicAllItems=saved.allItems;dynamicVisibleWindow=saved.window;dynamicOffset=saved.offset
        dynamicVisitedCursors=saved.visited;dynamicServerHasMore=saved.serverHasMore
        dynamicItems=dynamicVisibleWindow.visible;canLoadMore=dynamicVisibleWindow.hasBacklog || dynamicServerHasMore
        dynamicLoadedContext=context
        return true
    }
    func requestFocusSearch() {
        focusSearchRequestID &+= 1
    }
    func hasValidBrowseCache(for target: Section) -> Bool {
        guard let entry = browseSectionCache[target] else { return false }
        let currentScope = catalog.snapshot(.main)
        guard entry.accountScope == currentScope else { return false }
        if target == .recommend {
            guard entry.recommendSource == activeRecommendSource,
                  HomeRecommendFeedSourcePreference.stored() == activeRecommendSource else { return false }
        }
        if target == .search {
            guard entry.submittedSearch == submittedSearch, !submittedSearch.isEmpty else { return false }
        }
        return !entry.listing.isEmpty || !entry.browseRawVideos.isEmpty
    }
    func saveCurrentBrowseCache() {
        guard section == .recommend || section == .popular || section == .search else { return }
        guard !listing.isEmpty || !browseRawVideos.isEmpty else { return }
        browseSectionCache[section] = BrowseSectionCacheEntry(
            listing: listing,
            browseRawVideos: browseRawVideos,
            page: page,
            canLoadMore: canLoadMore,
            recommendIndex: recommendIndex,
            recommendCursor: recommendCursor,
            recommendationActualSource: recommendationActualSource,
            recommendSnapshotVideos: recommendSnapshotVideos,
            recommendationSnapshotEligible: recommendationSnapshotEligible,
            submittedSearch: submittedSearch,
            accountScope: catalog.snapshot(.main),
            recommendSource: activeRecommendSource)
    }
    @discardableResult func restoreBrowseCacheIfValid(for target: Section) -> Bool {
        guard hasValidBrowseCache(for: target), let saved = browseSectionCache[target] else { return false }
        listing = saved.listing
        browseRawVideos = saved.browseRawVideos
        page = saved.page
        canLoadMore = saved.canLoadMore
        recommendIndex = saved.recommendIndex
        recommendCursor = saved.recommendCursor
        recommendationActualSource = saved.recommendationActualSource
        recommendSnapshotVideos = saved.recommendSnapshotVideos
        recommendationSnapshotEligible = saved.recommendationSnapshotEligible
        listIssue = nil
        loading = false
        return true
    }
    func invalidateBrowseCache(for sections: [Section]? = nil) {
        if let sections {
            for target in sections { browseSectionCache.removeValue(forKey: target) }
        } else {
            browseSectionCache.removeAll()
        }
    }
    /// SwiftUI remount/navigation or sidebar switching is not a refresh command.
    /// Only cold sections without valid retained cache, explicit refresh, or account/source changes hit the network.
    func loadBrowseForCurrentSelection() async{
        updateRecommendationSource(HomeRecommendFeedSourcePreference.stored())
        switch section {
        case .dynamic:
            let context=dynamicBrowseContext()
            if dynamicLoadedContext==context{return}
            if restoreDynamicFeedIfPresent(context){return}
            await refresh()
        case .favorites, .watchLater:
            return
        case .history:
            reloadHistory()
            return
        case .search:
            guard !submittedSearch.isEmpty else { return }
            if hasValidBrowseCache(for: .search), (!listing.isEmpty || !browseRawVideos.isEmpty) { return }
            if restoreBrowseCacheIfValid(for: .search) { return }
            await refresh()
        case .recommend, .popular:
            if hasValidBrowseCache(for: section), (!listing.isEmpty || !browseRawVideos.isEmpty) { return }
            if restoreBrowseCacheIfValid(for: section) { return }
            await refresh()
        }
    }
    private func filteredDynamicPage(_ feed: DynamicFeedData) -> [DynamicFeedItem] {
        DynamicFeedSharedPolicy.filtered((feed.items ?? []).filter(DynamicFeedSharedPolicy.isDisplayable),
            blocksAds: UserDefaults.standard.object(forKey: CiliDynamicFilterStorage.ads) as? Bool ?? true,
            blocksGoods: UserDefaults.standard.object(forKey: CiliDynamicFilterStorage.goods) as? Bool ?? true,
            blocksCharging: UserDefaults.standard.bool(forKey: CiliDynamicFilterStorage.charging),
            blockedKeywords: CiliKeywordPreferencePolicy.dynamicKeywords())
    }
    func updateRecommendationSource(_ source:HomeRecommendFeedSourcePreference){
        guard source != activeRecommendSource else{return}
        activeRecommendSource=source
        recommendIndex=0;recommendCursor=BiliAppRecommendCursor()
        recommendationActualSource=nil;recommendSnapshotVideos=[];recommendationSnapshotEligible=true
        invalidateBrowseCache(for: [.recommend])
        if section == .recommend{
            clearCardStartup();listGeneration=UUID();browseRawVideos=[];listing=[];loading=false;canLoadMore=false
        }
    }
    private func filteredBrowseVideos(_ videos:[VideoItem],section:Section)->[VideoItem]{
        let configuration=VideoRecommendationFilterConfiguration.stored()
        switch section {
        case .recommend:
            return VideoRecommendationFilter.filtered(
                HomeRecommendationFeedbackPolicy.filtered(videos,blockedMIDs:VideoRecommendationFilterStorage.blockedMIDs()),
                configuration:configuration,context:.feed)
        case .search:
            return VideoRecommendationFilter.filteredSearch(videos,blocksChargingVideos:configuration.blocksChargingVideos)
        default:return videos
        }
    }
    private func hasFreshVisibleBrowseVideo(_ videos:[VideoItem],section:Section,existing:Set<String>)->Bool{
        filteredBrowseVideos(videos,section:section).contains{!existing.contains($0.bvid)}
    }
    func reapplyContentFilters(){
        if section == .recommend || section == .search {
            let projected=filteredBrowseVideos(browseRawVideos,section:section).map(Movie.init)
            if projected.map(\.id) != listing.map(\.id){
                clearCardStartup()
                listing=projected
            }
        }
        if relatedFetched{applyRelatedFilter()}
    }
    func refresh(append:Bool=false) async {
        updateRecommendationSource(HomeRecommendFeedSourcePreference.stored())
        let section=self.section
        let dynamicContext=section == .dynamic ? dynamicBrowseContext():nil
        if append && (loading || !canLoadMore){return}
        if append,let context=dynamicContext,dynamicLoadedContext != context{return}
        if section == .dynamic && append && dynamicVisibleWindow.hasBacklog {
            _ = dynamicVisibleWindow.revealNext()
            dynamicItems = dynamicVisibleWindow.visible
            canLoadMore = dynamicVisibleWindow.hasBacklog || dynamicServerHasMore
            if let context=dynamicContext{retainDynamicFeed(context)}
            return
        }
        if !append{
            clearCardStartup()
            invalidateBrowseCache(for: [section])
            listGeneration=UUID();page=1;dynamicOffset=nil;canLoadMore=false
            if section == .recommend {
                // Explicit refresh/return starts a new server recommendation chain.
                recommendIndex=0;recommendCursor=BiliAppRecommendCursor()
            }
            if let context=dynamicContext{
                retainedDynamicFeeds.invalidate(hostMID:context.hostMID)
                clearDynamicFeedLane()
            }
        }
        let purpose:BiliAccountPurpose=section == .dynamic ? .dynamicFeed:.main
        let id=listGeneration,auth=catalog.snapshot(purpose),hostMID=dynamicHostMID;loading=true;listIssue=nil
        let query=submittedSearch
        var restoredRecommendation=false
        defer{if listGeneration==id{loading=false}}
        do{
            if section == .favorites || section == .watchLater { libraryRefreshTrigger &+= 1; return }
            if section == .history{reloadHistory();return}
            if section == .search && query.isEmpty {listing=[];browseRawVideos=[];return}
            let result:[Movie];var nextOffset:String?;var more=true
            var rawRecommendation:[VideoItem]?
            var rawBrowse:[VideoItem]?
            var nextPageIndex=page+1,nextRecommendIndex=recommendIndex+1
            let previousBVIDs=Set((append ? browseRawVideos:[]).map(\.bvid))
            let requestedSource=activeRecommendSource
            var nextCursor=recommendCursor
            var actualSource:HomeRecommendFeedSourcePreference?
            var allRecommendationPagesMatchSource=true
            let snapshotContext = section == .recommend ? catalog.recommendationSnapshotContext(expectedAuth:auth,expectedSource:requestedSource) : nil
            let recommendationOwnerIsCurrent:@MainActor @Sendable ()->Bool={ [weak self] in
                guard let self else{return false}
                return self.listGeneration==id && self.section == .recommend &&
                    self.activeRecommendSource==requestedSource &&
                    HomeRecommendFeedSourcePreference.stored()==requestedSource
            }
            switch section{
            case .recommend:
                let firstIndex=recommendIndex,firstCursor=nextCursor
                async let fetched=catalog.recommendedPage(index:firstIndex,cursor:firstCursor,
                    expectedAuth:auth,expectedSource:requestedSource,ownerIsCurrent:recommendationOwnerIsCurrent)
                let coldStart = !append && !attemptedRecommendationColdStart
                if !append{attemptedRecommendationColdStart=true}
                if let context=snapshotContext,coldStart,listing.isEmpty,browseRawVideos.isEmpty,
                    let restored=await HomeFeedSnapshotStorage.shared.loadForColdStart(context:context){
                    try Task.checkCancellation()
                    guard recommendationOwnerIsCurrent(),catalog.snapshot(purpose)==auth,
                        catalog.recommendationSnapshotContext(expectedSource:requestedSource)==context else{return}
                    let restoredVideos=restored.restore.videos.filter{DesktopCatalog.watchPage(Movie($0)) != nil}
                    browseRawVideos=restoredVideos
                    listing=filteredBrowseVideos(restoredVideos,section:.recommend).map(Movie.init)
                    recommendSnapshotVideos=restoredVideos;recommendationSnapshotEligible=true
                    restoredRecommendation = !listing.isEmpty
                    if restoredRecommendation{recommendationActualSource=requestedSource;canLoadMore=true}
                    if restored.isFromNextLaunchStandby,restoredRecommendation{
                        HomeFeedSnapshotStorage.shared.save(videos:restoredVideos,context:context,lastSeenMarkerIndex:nil)
                        HomeFeedSnapshotStorage.shared.clearNextLaunchStandby(context:context)
                    }
                }
                let firstPage=try await fetched
                nextCursor=firstPage.cursor;actualSource=firstPage.actualSource
                allRecommendationPagesMatchSource=firstPage.actualSource==requestedSource
                var videos=firstPage.videos
                more = !videos.isEmpty
                // Never treat a filtered/duplicate page as end-of-feed. The
                // same bounded empty-page budget as dynamics keeps API load finite.
                if !restoredRecommendation{
                    for _ in 1..<DynamicFeedSharedPolicy.maximumFilteredEmptyPageRequests{
                        guard more,!hasFreshVisibleBrowseVideo(videos,section:section,existing:previousBVIDs) else{break}
                        try Task.checkCancellation()
                        guard recommendationOwnerIsCurrent(),catalog.snapshot(purpose)==auth else{return}
                        do {
                            let fresh=try await catalog.recommendedPage(index:nextRecommendIndex,cursor:nextCursor,
                                expectedAuth:auth,expectedSource:requestedSource,ownerIsCurrent:recommendationOwnerIsCurrent)
                            nextCursor=fresh.cursor
                            if actualSource != fresh.actualSource{actualSource=nil}
                            allRecommendationPagesMatchSource = allRecommendationPagesMatchSource && fresh.actualSource==requestedSource
                            nextRecommendIndex+=1;more = !fresh.videos.isEmpty
                            videos += fresh.videos
                        }catch{
                            try Task.checkCancellation()
                            // Keep earlier fetched raw entries/cursor; a later
                            // page failure can be retried without replaying them.
                            break
                        }
                    }
                }
                var fetchedIDs=Set<String>()
                videos=videos.filter{fetchedIDs.insert($0.bvid).inserted}
                rawRecommendation=videos;rawBrowse=videos
                result=filteredBrowseVideos(videos,section:section).map(Movie.init)
            case .popular: result=try await catalog.popular(page:page,expectedAuth:auth)
            case .search:
                var videos=try await catalog.searchVideos(query,page:page,expectedAuth:auth)
                more = !videos.isEmpty
                for _ in 1..<DynamicFeedSharedPolicy.maximumFilteredEmptyPageRequests{
                    guard more,!hasFreshVisibleBrowseVideo(videos,section:section,existing:previousBVIDs) else{break}
                    try Task.checkCancellation()
                    guard listGeneration==id,self.section==section,catalog.snapshot(purpose)==auth,submittedSearch==query else{return}
                    do {
                        let fresh=try await catalog.searchVideos(query,page:nextPageIndex,expectedAuth:auth)
                        nextPageIndex+=1;more = !fresh.isEmpty
                        videos += fresh
                    }catch{
                        try Task.checkCancellation()
                        break
                    }
                }
                rawBrowse=videos;result=filteredBrowseVideos(videos,section:section).map(Movie.init)
            case .dynamic:
                #if DEBUG
                if MacDynamicRailFixture.enabled {
                    let feed = MacDynamicRailFixture.feedData(hostMID)
                    let eligible = filteredDynamicPage(feed)
                    dynamicAllItems = eligible
                    dynamicVisibleWindow.reset()
                    dynamicVisibleWindow.appendFetched(eligible)
                    _ = dynamicVisibleWindow.revealNext()
                    dynamicItems = dynamicVisibleWindow.visible
                    dynamicServerHasMore = false
                    canLoadMore = dynamicVisibleWindow.hasBacklog
                    if let context=dynamicContext{retainDynamicFeed(context)}
                    return
                }
                #endif
                // Advance past a page containing only filtered or duplicate posts exactly as on iPad.
                // Commit entries and cursor together, after the last validated response.
                let previous = append ? dynamicAllItems : []
                let previousIDs = Set(previous.map(\.id))
                var cursor = dynamicOffset, visited = dynamicVisitedCursors, more = false
                var accumulated = previous
                for _ in 0..<DynamicFeedSharedPolicy.maximumFilteredEmptyPageRequests {
                    let feed = try await catalog.dynamicFeed(hostMID: hostMID, offset: cursor, expectedAuth: auth)
                    try Task.checkCancellation()
                    guard listGeneration == id, self.section == section, catalog.snapshot(purpose) == auth,
                          dynamicHostMID == hostMID,let context=dynamicContext,
                          dynamicBrowseContext()==context else { return }
                    let filtered = filteredDynamicPage(feed)
                    accumulated = DynamicFeedSharedPolicy.uniqueAppendItems(filtered, to: accumulated)
                    let next = DynamicFeedSharedPolicy.advanceCursor(feed, visited: &visited)
                    cursor = next.cursor.isEmpty ? nil : next.cursor
                    more = next.hasMore
                    if accumulated.count > previous.count || !more { break }
                }
                let newlyAdded = accumulated.filter { !previousIDs.contains($0.id) }
                dynamicAllItems = accumulated
                if !append { dynamicVisibleWindow.reset() }
                dynamicVisibleWindow.appendFetched(newlyAdded)
                _ = dynamicVisibleWindow.revealNext()
                dynamicItems = dynamicVisibleWindow.visible
                dynamicVisitedCursors = visited
                dynamicOffset = cursor
                dynamicServerHasMore = more
                canLoadMore = dynamicVisibleWindow.hasBacklog || more
                if let context=dynamicContext{retainDynamicFeed(context)}
                return
            default:return
            }
            try Task.checkCancellation()
            guard listGeneration==id,self.section==section,catalog.snapshot(purpose)==auth,submittedSearch==query,section != .dynamic || dynamicHostMID==hostMID else{return}
            if section == .recommend{
                guard recommendationOwnerIsCurrent() else{return}
                recommendCursor=nextCursor
                if !restoredRecommendation {
                    recommendationActualSource = append && recommendationActualSource != actualSource ? nil:actualSource
                }
            }
            if let context=snapshotContext,let raw=rawRecommendation {
                guard catalog.recommendationSnapshotContext(expectedSource:requestedSource)==context else{return}
                if restoredRecommendation {
                    // Same shared standby semantics as the iOS cold-start path: do not
                    // replace a restored, readable first screen with a late network result.
                    if allRecommendationPagesMatchSource,!raw.isEmpty {
                        HomeFeedSnapshotStorage.shared.saveNextLaunchStandby(videos:raw,context:context)
                    }
                    recommendIndex=nextRecommendIndex
                    canLoadMore=more
                    saveCurrentBrowseCache()
                    return
                }
                // No later app page can make an earlier mixed-source chain safe to persist.
                recommendationSnapshotEligible=allRecommendationPagesMatchSource && (!append || recommendationSnapshotEligible)
                if !recommendationSnapshotEligible{recommendSnapshotVideos=[]}
                if recommendationSnapshotEligible,append{
                    var present=Set(recommendSnapshotVideos.map(\.bvid))
                    recommendSnapshotVideos=Array((recommendSnapshotVideos+raw.filter{present.insert($0.bvid).inserted}).prefix(HomeFeedSnapshotCache.maximumStoredVideos))
                }else if recommendationSnapshotEligible{
                    recommendSnapshotVideos=Array(raw.prefix(HomeFeedSnapshotCache.maximumStoredVideos))
                    HomeFeedSnapshotStorage.shared.clearNextLaunchStandby(context:context)
                }
                if recommendationSnapshotEligible,!recommendSnapshotVideos.isEmpty{
                    HomeFeedSnapshotStorage.shared.save(videos:recommendSnapshotVideos,context:context,lastSeenMarkerIndex:nil)
                }
            }
            if let rawBrowse {
                let previous=append ? browseRawVideos:[]
                var seen=Set(previous.map(\.bvid))
                browseRawVideos=previous+rawBrowse.filter{seen.insert($0.bvid).inserted}
                listing=filteredBrowseVideos(browseRawVideos,section:section).map(Movie.init)
                canLoadMore=more
            }else{
                var seen=Set(append ? listing.map(\.id):[])
                let unique=result.filter{seen.insert($0.id).inserted}
                listing=(append ? listing:[])+unique
                canLoadMore=more && (!unique.isEmpty || section == .dynamic)
            }
            page=nextPageIndex;dynamicOffset=nextOffset
            if section == .recommend{recommendIndex=nextRecommendIndex}
            saveCurrentBrowseCache()
        }catch{
            if !Task.isCancelled,listGeneration==id,self.section==section,catalog.snapshot(purpose)==auth,
               dynamicContext.map({dynamicBrowseContext()==$0}) ?? true{
                applyBrowseFailure(error.localizedDescription,restoredRecommendation:restoredRecommendation)
            }
        }
    }
    /// Keep a readable cold-start list and the first-page cursor after a failed
    /// background refresh. An explicit refresh/append failure still reports.
    func applyBrowseFailure(_ message:String,restoredRecommendation:Bool){
        if restoredRecommendation{canLoadMore=true;listIssue=nil}
        else{listIssue=message}
    }
    private func cancelSearchResolution() {
        if let intent=searchResolveTapIntent{
            StartupTapMeasurementLedger.shared.invalidate(intent,reason:"resolutionCancelled")
            searchResolveTapIntent=nil
        }
        searchResolveTask?.cancel(); searchResolveTask = nil; searchResolveID = UUID()
        searchResolveIssue = nil
    }
    private func resolvedSearchTap(movie:Movie,cid:Int?)->StartupTapIntent?{
        guard let intent=searchResolveTapIntent else{return nil}
        searchResolveTapIntent=nil
        guard let resolved=StartupTapMeasurementLedger.shared.resolve(intent,bvid:movie.bvid,cid:cid) else{
            StartupTapMeasurementLedger.shared.invalidate(intent,reason:"resolutionIdentityMismatchOrExpired")
            return nil
        }
        return resolved
    }
    private func retireSearchTap(_ reason:String){
        if let intent=searchResolveTapIntent{
            StartupTapMeasurementLedger.shared.invalidate(intent,reason:reason)
            searchResolveTapIntent=nil
        }
    }

    nonisolated static func explicitResumeSeconds(from url: URL?) -> Double? {
        guard let resume = url.flatMap(BiliVideoLink.init(url:))?.resumeTime,
              resume.isFinite, resume > 0.25 else { return nil }
        return resume
    }

    func submitSearch(){
        let acceptedAt=CACurrentMediaTime()
        let q=searchText.trimmingCharacters(in:.whitespacesAndNewlines);guard !q.isEmpty else{return}
        cancelSearchResolution()
        let (submission, sourceURL) = BiliSearchSubmission.classifyInput(q)
        if submission == .keyword {
            let changed=section != .search
            if q != submittedSearch {browseRawVideos=[];listing=[]}
            submittedSearch=q
            if changed{browse(.search)}else{close();Task{await refresh()}}
            return
        }
        resolvePlaybackSubmission(submission,sourceURL:sourceURL,source:"macSearchSubmission",acceptedAt:acceptedAt)
    }
    func openPlaybackURL(_ url:URL)->Bool{
        let acceptedAt=CACurrentMediaTime()
        guard let submission=BiliSearchSubmission.classifyURL(url) else{return false}
        cancelSearchResolution()
        resolvePlaybackSubmission(submission,sourceURL:url,source:"macLink",acceptedAt:acceptedAt)
        return true
    }
    private func resolvePlaybackSubmission(_ submission:BiliSearchSubmission,sourceURL:URL?=nil,source:String,acceptedAt:Double){
        let requestID = searchResolveID, auth = catalog.snapshot()
        if case .video(let bvid,let aid,_,let cid)=submission,
           let knownBVID=bvid ?? aid.flatMap(BiliVideoID.avToBV){
            searchResolveTapIntent=StartupTapMeasurementLedger.shared.begin(bvid:knownBVID,cid:cid,
                source:source,at:acceptedAt,ownerID:startupMeasurementOwner)
        }else{
            searchResolveTapIntent=StartupTapMeasurementLedger.shared.beginUnresolved(source:source,
                at:acceptedAt,ownerID:startupMeasurementOwner)
        }
        searchResolveTask = Task { [weak self, catalog] in
            defer {
                if let self,self.searchResolveID==requestID{self.retireSearchTap("resolutionDiscarded")}
            }
            do {
                let resolvedSourceURL: URL?
                let target: BiliSearchSubmission
                if case .short(let url) = submission {
                    let destURL = try await BiliSearchSubmission.resolveShortDestinationURL(url)
                    resolvedSourceURL = destURL
                    guard let classified = BiliSearchSubmission.classifyURL(destURL) else { throw URLError(.badURL) }
                    if case .short = classified { throw URLError(.badURL) }
                    target = classified
                } else {
                    resolvedSourceURL = sourceURL
                    target = submission
                }
                let explicitResume = Self.explicitResumeSeconds(from: resolvedSourceURL)
                switch target {
                case .invalidPart:
                    guard let self,!Task.isCancelled,self.searchResolveID==requestID,self.catalog.snapshot()==auth else{return}
                    self.retireSearchTap("invalidPart")
                    self.searchResolveTask=nil;self.searchResolveIssue="链接指定的分P或 CID 无效。"
                    return
                case .pgcEpisode(let ep):
                    let (movie,cid)=try await catalog.resolveSearchPGC(route:PgcSeasonRoute(episodeID:ep,seasonID:nil,title:"番剧",cover:nil),expectedAuth:auth)
                    try Task.checkCancellation()
                    guard let self,self.searchResolveID==requestID,self.catalog.snapshot()==auth else{return}
                    self.searchResolveTask=nil
                    let tap=self.resolvedSearchTap(movie:movie,cid:cid)
                    self.relatedReturnStack.clear()
                    self.open(movie,preferredCID:cid,userTap:tap != nil,acceptedTap:tap)
                    return
                case .pgcSeason(let seasonID):
                    let (movie,cid)=try await catalog.resolveSearchPGC(route:PgcSeasonRoute(seasonID:seasonID,title:"番剧",cover:nil),expectedAuth:auth)
                    try Task.checkCancellation()
                    guard let self,self.searchResolveID==requestID,self.catalog.snapshot()==auth else{return}
                    self.searchResolveTask=nil
                    let tap=self.resolvedSearchTap(movie:movie,cid:cid)
                    self.relatedReturnStack.clear()
                    self.open(movie,preferredCID:cid,userTap:tap != nil,acceptedTap:tap)
                    return
                case .pgcMedia:
                    guard let self,!Task.isCancelled,self.searchResolveID==requestID,self.catalog.snapshot()==auth else{return}
                    self.retireSearchTap("unsupportedMediaLink")
                    self.searchResolveTask=nil
                    self.searchResolveIssue="此链接仅包含番剧媒体编号，请复制该番剧的播放页或具体分集链接。"
                    return
                default:break
                }
                guard case .video(let bvid, let aid, let page, let cid) = target else { throw CatalogError.rejected }
                let (movie, selectedCID,detailReceipt) = try await catalog.resolveSearchVideo(bvid: bvid, aid: aid,
                    page: page, cid: cid, expectedAuth: auth)
                try Task.checkCancellation()
                guard let self, self.searchResolveID == requestID, self.catalog.snapshot() == auth else { return }
                self.searchResolveTask = nil
                let tap=self.resolvedSearchTap(movie:movie,cid:selectedCID)
                self.relatedReturnStack.clear()
                self.open(movie,preferredCID:selectedCID,userTap:tap != nil,
                    accountResume:explicitResume,
                    entryIntent:explicitResume != nil ? .historyContinuation : nil,
                    acceptedTap:tap,resolvedSearchReceipt:detailReceipt)
            } catch {
                guard let self, !Task.isCancelled, self.searchResolveID == requestID,
                      self.catalog.snapshot() == auth else { return }
                self.retireSearchTap("resolutionFailed")
                self.searchResolveTask = nil
                self.searchResolveIssue = "无法打开此视频链接：" + error.localizedDescription
            }
        }
    }
    // Independent content lanes. Their lifetimes follow current media/account, not
    // the fullscreen shelf; tab toggles neither cancel nor duplicate valid requests.
    func setPanel(_ selected:ShelfPanel?){
        let refresh=shelfPanel==selected
        shelfPanel=selected
        if selected == .comments {
            rightInspector.returnToComments()
            loadComments(force:refresh)
        }
        if selected == .related{loadRelated(force:refresh)}
    }
    func ensureDetailContentLoaded(){
        loadComments(automatic:true)
        loadRelated(automatic:true)
    }
    var detailAID: Int? {
        currentDetail?.aid.flatMap { $0 > 0 ? $0 : nil } ?? current?.aid.flatMap { $0 > 0 ? $0 : nil }
    }
    var detailInteractionContext: MacDetailInteractionContext? {
        guard let current, let aid = detailAID else { return nil }
        return MacDetailInteractionContext(aid: aid, bvid: current.bvid, auth: catalog.snapshot(.interaction))
    }
    func loadComments(force:Bool=false){loadComments(force:force,automatic:false)}
    private func loadComments(force:Bool=false,automatic:Bool){
        guard startupSidecarGate.permits(generation,explicit:!automatic) else{return}
        requestComments(append:false,force:force)
    }
    func hydratePreview(_ row: MacCommentPreview, threshold: Int) {
        let visibleCount = CommentInlineReplyExpandPolicy.effectiveReplyCount(
            reportedReplyCount: row.rcount, embeddedReplyCount: row.replies.count)
        guard let context = detailInteractionContext,
              CommentInlineReplyExpandPolicy.needsPreviewHydration(
                embeddedReplyCount: row.replies.count,
                visibleReplyCount: visibleCount,
                threshold: threshold) else { return }
        let playbackGeneration = generation, sort = selectedCommentSort
        let replySort = CommentSort.readDefaultReply()
        previewHydrator.enqueue(rootID: row.id) { [weak self] in
            guard let self, !Task.isCancelled, self.detailAID == context.aid,
                  self.catalog.snapshot(.interaction) == context.auth,
                  CommentSort.readDefaultReply() == replySort else { return }
            guard let page = try? await self.catalog.commentReplies(aid: context.aid, rootID: row.id,
                page: 1, sort: replySort, expectedAuth: context.auth), !Task.isCancelled,
                self.generation == playbackGeneration, self.selectedCommentSort == sort,
                CommentSort.readDefaultReply() == replySort, self.commentSubject == context.aid,
                self.detailAID == context.aid, self.catalog.snapshot(.interaction) == context.auth,
                let index = self.comments.firstIndex(where: { $0.id == row.id }) else { return }
            var seen = Set<Int>()
            let children = (page.replies ?? []).filter { $0.id != row.id && seen.insert($0.id).inserted }
            if children.count > self.comments[index].replies.count {
                self.comments[index].replies = Array(children.prefix(CommentInlineReplyExpandPolicy.maximumEmbeddedPreviewCount))
            }
        }
    }
    func loadMoreComments(){
        guard canLoadMoreComments,commentTask==nil else{return}
        requestComments(append:true,force:false)
    }
    private func requestComments(append:Bool,force:Bool){
        guard current != nil else { return }
        guard let aid = detailAID else {
            // The feed may omit AID. Detail hydration calls ensureDetailContentLoaded;
            // CID is never substituted for the comment subject.
            commentsLoading=loadingPlayback
            if !loadingPlayback{commentsIssue=CatalogError.rejected.localizedDescription}
            return
        }
        let sort = selectedCommentSort
        let changedSubject = commentSubject != aid || loadedCommentSort != sort
        if append && changedSubject{return}
        if !force && !changedSubject{
            if commentTask != nil || (!append && commentsFetched){return}
        }
        let cursor=append ? commentCursor:nil
        if append && cursor==nil{return}
        commentTask?.cancel();commentRequestID=UUID()
        let request=commentRequestID,id=generation,auth=catalog.snapshot(BiliRequestAccountUse.commentWeb.purpose)
        if !append {
            previewHydrator.reset()
            if changedSubject { comments = []; commentInputDisabled = false; commentsClosed = false }
            commentCursor = nil; canLoadMoreComments = false; commentsFetched = false
        }
        commentSubject = aid; loadedCommentSort = sort; commentsIssue = nil; commentsLoading = true
        commentTask=Task(priority:.utility){[weak self] in
            do{
                guard let self else{return}
                guard let target = MacCommentTarget.video(aid) else { throw CatalogError.rejected }
                let existing = append ? self.comments : []
                let result = try await self.catalog.commentBatch(target: target, sort: sort, cursor: cursor,
                    existingIDs: Set(existing.map(\.id)), expectedAuth: auth)
                try Task.checkCancellation()
                guard self.generation==id,self.commentRequestID==request,self.catalog.snapshot(BiliRequestAccountUse.commentWeb.purpose)==auth else{return}
                self.comments = existing + result.items
                if !append {
                    self.commentInputDisabled = result.inputDisabled
                    self.commentsClosed = false
                    self.commentsRefreshRevision &+= 1
                }
                self.commentCursor = result.next
                self.canLoadMoreComments = self.commentCursor != nil
                if result.needsContinue { self.commentsIssue = "暂未加载到更多评论，轻点继续" }
                self.commentsFetched=true;self.commentsLoading=false;self.commentTask=nil
            }catch{
                guard let self,!Task.isCancelled,self.generation==id,self.commentRequestID==request,self.catalog.snapshot(BiliRequestAccountUse.commentWeb.purpose)==auth else{return}
                if case BiliAPIError.api(code: 12002, message: let message) = error {
                    self.comments = []; self.canLoadMoreComments = false; self.commentCursor = nil
                    self.commentsClosed = true; self.commentInputDisabled = true; self.commentsFetched = true
                    self.commentsIssue = message?.trimmedNil ?? "UP 主已关闭评论区"
                } else {
                    self.commentsIssue = MacDetailInteractionContext.message(for: error)
                }
                self.commentsLoading = false; self.commentTask = nil
            }
        }
    }
    func loadRelated(force:Bool=false,automatic:Bool=false){
        guard startupSidecarGate.permits(generation,explicit:!automatic),let movie=current else{return}
        if !force && (relatedTask != nil || relatedFetched){return}
        relatedTask?.cancel();relatedRequestID=UUID()
        let request=relatedRequestID,id=generation,auth=catalog.snapshot(.main)
        relatedIssue=nil;relatedLoading=true
        if force { relatedRawVideos=[];relatedPagination.reset();related=[];canLoadMoreRelated=false;relatedFetched=false }
        relatedTask=Task(priority:.utility){[weak self] in
            do{
                guard let self else{return}
                let result=try await self.catalog.relatedVideos(movie,forceRefresh:force,expectedAuth:auth)
                try Task.checkCancellation()
                guard self.generation==id,self.relatedRequestID==request,self.catalog.snapshot(.main)==auth else{return}
                self.relatedRawVideos=result
                self.applyRelatedFilter()
                self.relatedFetched=true;self.relatedLoading=false;self.relatedTask=nil
            }catch{
                guard let self,!Task.isCancelled,self.generation==id,self.relatedRequestID==request,self.catalog.snapshot(.main)==auth else{return}
                self.relatedIssue=error.localizedDescription;self.relatedLoading=false;self.relatedTask=nil
            }
        }
    }
    func loadMoreRelated(){
        guard canLoadMoreRelated else{return}
        _ = relatedPagination.loadNextBatch()
        related = relatedPagination.displayed.map(Movie.init)
        canLoadMoreRelated = relatedPagination.hasMore
    }
    func applyRelatedFilter(_ predicate: ((VideoItem) -> Bool)? = nil){
        guard let movie=current else{return}
        let filtered=VideoRecommendationFilter.filtered(relatedRawVideos,
            configuration:VideoRecommendationFilterConfiguration.stored(),context:.related)
        let source=predicate.map{filtered.filter($0)} ?? filtered
        let bvid=BiliVideoID.canonicalPlayableID(movie.bvid)
        let previousCount=relatedPagination.currentBVID==bvid ? relatedPagination.displayed.count:0
        relatedPagination.reset()
        relatedPagination.applyInitialPool(source,currentBVID:bvid)
        // A local filter edit keeps the already-opened window size where possible.
        while relatedPagination.displayed.count<previousCount,relatedPagination.hasMore{
            _=relatedPagination.loadNextBatch()
        }
        related = relatedPagination.displayed.map(Movie.init)
        canLoadMoreRelated = relatedPagination.hasMore
    }
    private func resetComments(){
        selectedCommentSort = CommentSort.readDefault()
        previewHydrator.reset()
        commentTask?.cancel();commentTask=nil;commentRequestID=UUID()
        comments=[];commentsIssue=nil;commentsLoading=false
        commentSubject = nil; loadedCommentSort = nil; commentCursor = nil; canLoadMoreComments = false
        commentsFetched = false; commentInputDisabled = false; commentsClosed = false
    }
    private func resetRelated(){
        relatedTask?.cancel();relatedTask=nil;relatedRequestID=UUID()
        relatedRawVideos=[];relatedPagination.reset()
        related=[];relatedIssue=nil;relatedLoading=false
        canLoadMoreRelated=false;relatedFetched=false
    }
    private func resetSupplemental(){
        supplementalTask?.cancel();supplementalTask=nil;supplementalOwnership.invalidate()
        supplementalContext=nil;chapterStore.reset();supplementalInfo=nil
        subtitleTask?.cancel();subtitleTask=nil;subtitleSelectionID=UUID();subtitleManualOverride=false
        subtitleStore.invalidateTrackLoad()
    }
    private func loadSupplementalIfNeeded(){
        guard ready,let movie=current,let cid=currentCID,let plan=activePlan,catalog.isCurrent(plan) else{return}
#if canImport(Libmpv)
        // Actual presented drawable (or explicit paused-ready intent) owns the supplemental release.
        guard playbackPaused || drawableMilliseconds != nil else{return}
#endif
        let purpose=BiliRequestAccountUse.commentWeb.purpose
        let context=SupplementalContext(mediaID:generation,bvid:movie.bvid,cid:cid,
            auth:catalog.snapshot(purpose),network:plan.scope)
        if supplementalContext != context{resetSupplemental();supplementalContext=context}
        guard let token=supplementalOwnership.begin(for:context,oncePerContext:true) else{return}
        let aid=detailAID
        supplementalTask=Task(priority:.utility){ @MainActor [weak self] in
            guard let self else{return}
            var submitted=false
            defer{
                let released=submitted ? self.supplementalOwnership.finish(token):self.supplementalOwnership.cancel(token)
                if released{self.supplementalTask=nil}
            }
            do {
                // Existing audio/MPV readiness releases sidecars. Do not compete with a
                // tracked first presented frame; paused-ready and non-measured starts
                // need no frame-advance receipt, but still get a small utility delay.
                try await Task.sleep(for:.milliseconds(250))
                let deadline=ContinuousClock.now.advanced(by:.seconds(2))
                while (self.startupTapAttempt != nil && self.startupTapIntent?.measurementOnly==false) || self.loadingPlayback {
                    guard ContinuousClock.now<deadline else{break}
                    try await Task.sleep(for:.milliseconds(100))
                    guard self.supplementalOwnership.owns(token),self.generation==context.mediaID else{return}
                }
                guard self.ready,!self.loadingPlayback,!Task.isCancelled,self.supplementalOwnership.owns(token),self.generation==context.mediaID,
                      self.current?.bvid==context.bvid,self.currentCID==context.cid,self.catalog.isCurrent(plan),
                      self.catalog.snapshot(purpose)==context.auth,context.network.isCurrent() else{return}
                submitted=true
                let value=try await self.catalog.fetchVideoSupplemental(aid:aid,cid:cid,bvid:context.bvid,
                    auth:context.auth,scope:context.network)
                try Task.checkCancellation()
                guard self.supplementalOwnership.owns(token),self.generation==context.mediaID,
                      self.current?.bvid==context.bvid,self.currentCID==context.cid,self.catalog.isCurrent(plan),
                      self.catalog.snapshot(purpose)==context.auth,context.network.isCurrent() else{return}
                self.chapterStore.replace(with:value.viewPoints,forCID:cid)
                // Keep unused signed track/mask addresses in this exact memory-only context.
                // No CDN cue/mask fetch until the validated consumer is wired.
                self.supplementalInfo=value
                self.subtitleStore.setTracks(value.subtitles,forCID:cid)
                self.applySubtitlePreference()
            }catch{return}
        }
    }
    func applySubtitlePreference(){
        guard !subtitleManualOverride,subtitleContextIsCurrent else{return}
        let target=VideoSubtitlePreference.readStored().preferredTrack(in:subtitleStore.tracks,isMuted:nativeMuted || volume<=0)?.lan
        guard target != subtitleStore.selectedLan else{return}
        selectSubtitle(lan:target,manual:false)
    }
    func subtitlePreferenceDidChange(){
        subtitleManualOverride=false;applySubtitlePreference()
    }
    private func subtitleSelectionMatches(_ token:UUID,context:SupplementalContext,lan:String)->Bool{
        subtitleSelectionID==token && subtitleContextIsCurrent && supplementalContext==context && subtitleStore.selectedLan==lan
    }
    func selectSubtitle(lan:String?,manual:Bool=true){
        guard subtitleContextIsCurrent,let context=supplementalContext else{return}
        if let lan,!subtitleStore.tracks.contains(where:{$0.lan==lan}){return}
        if manual{subtitleManualOverride=true}
        subtitleTask?.cancel();subtitleTask=nil;subtitleSelectionID=UUID()
        let token=subtitleSelectionID
        subtitleStore.setSelectedLan(lan);subtitleStore.setLoadErrorMessage(nil)
        guard let lan,let track=subtitleStore.tracks.first(where:{$0.lan==lan}) else{return}
        if let cues=subtitleStore.cues(for:lan),!cues.isEmpty{subtitleStore.updateCurrentCue(at:position);return}
        let scope=VideoSubtitleCacheScope(accountMID:context.auth.accountMID,credentialVersion:context.auth.version,
            guestMode:!context.auth.isLoggedIn,network:context.network,cid:context.cid)
        subtitleTask=Task(priority:.utility){ @MainActor [weak self] in
            guard let self else{return}
            defer{if self.subtitleSelectionID==token{self.subtitleTask=nil}}
            @MainActor func owns()->Bool {
                self.subtitleSelectionMatches(token,context:context,lan:lan)
            }
            do{
                let cues=try await VideoSubtitleCueTransport.load(track:track){raw in
                    try await VideoSubtitleCueTransport.shared.cues(raw:raw,track:track,scope:scope,isCurrent:{[weak self] in
                        guard let self else{return false}
                        return await self.subtitleSelectionMatches(token,context:context,lan:lan)
                    })
                }
                guard !Task.isCancelled,owns() else{return}
                self.subtitleStore.storeCues(cues,for:lan)
                self.subtitleStore.updateCurrentCue(at:self.position)
                if cues.isEmpty{self.subtitleStore.setLoadErrorMessage("该字幕轨内容为空")}
            }catch is CancellationError{return}catch{
                guard !Task.isCancelled,owns() else{return}
                self.subtitleStore.setLoadErrorMessage("字幕内容加载失败")
            }
        }
    }
    private func resetDetailContent(){
        videoShotPreview.reset()
        rightInspector.resetForNewVideo()
        resetSupplemental()
        resetComments()
        resetRelated()
    }
    func accountDidChange()->Bool{
        cancelSearchResolution()
        let current=Dictionary(uniqueKeysWithValues:BiliAccountPurpose.allCases.map{($0,catalog.snapshot($0))})
        let previous=accountScopes
        accountScopes=current
        let playbackChanged=previous[.playback] != current[.playback]
        let mainChanged=previous[.main] != current[.main]
        let interactionChanged=previous[.interaction] != current[.interaction]
        if interactionChanged { detailInteractionEpoch &+= 1 }
        let activeBrowsePurpose:BiliAccountPurpose?=switch section{
        case .dynamic:.dynamicFeed
        case .history, .favorites, .watchLater:nil
        case .recommend,.popular,.search:.main
        }
        let browseChanged=activeBrowsePurpose.map{previous[$0] != current[$0]} ?? false
        if mainChanged{invalidateBrowseCache();recommendIndex=0;recommendCursor=BiliAppRecommendCursor();recommendationActualSource=nil;recommendSnapshotVideos=[];recommendationSnapshotEligible=true;browseRawVideos=[]}
        if previous[.dynamicFeed] != current[.dynamicFeed]{
            followingDirectory.reset();retainedDynamicFeeds.reset();dynamicHostMID=nil;browseAccountEpoch &+= 1
            clearDynamicFeedLane()
        }
        if previous[.historyRead] != current[.historyRead]{
            reloadHistory()
#if canImport(Libmpv)
            invalidateCloudResume()
#endif
        }
        if previous[.historyWrite] != current[.historyWrite] {
            historyWriteOwner=nil; catalog.referenceHistoryFinalization.retire(); historyProgressLane.cancel()
        }
        if playbackChanged{clearCardStartup();close()}
        else if mainChanged || interactionChanged{
            if interactionChanged{resetComments();resetSupplemental()}
            if mainChanged{resetRelated()}
            if self.current != nil{
                if interactionChanged{loadComments(automatic:true);loadSupplementalIfNeeded()}
                if mainChanged{loadRelated(automatic:true)}
            }
        }
        if browseChanged{
            clearCardStartup()
            listGeneration=UUID();listing=[];listIssue=nil;loading=false;canLoadMore=false
            return true
        }
        return false
    }
    func close() {
        relatedReturnStack.clear()
        cancelSearchResolution()
        closePlayback(preservingStartupWarmFor: nil, flushHistory: true)
    }
    func closeForTermination() {
        close()
    }
    func openRelated(_ movie: Movie, preservingPlayerFullscreen: Bool = false, userTap: Bool = false) {
        if let previous = current, previous.bvid != movie.bvid {
            let cid = currentCID ?? requestedPlaybackCID
            let validPosition = position.isFinite ? max(0, position) : 0
#if canImport(Libmpv)
            let savedPosition = !ready && nativeResumeTime.isFinite ? max(validPosition, nativeResumeTime) : validPosition
#else
            let savedPosition = validPosition
#endif
            relatedReturnStack.push(.init(mediaID: generation, movie: previous, cid: cid, seconds: savedPosition,
                wantsPlayback: !playbackPaused, rate: speed, auth: catalog.snapshot()))
        }
        open(movie, userTap: userTap, preservingPlayerFullscreen: preservingPlayerFullscreen)
    }
    func popOrClose() {
        guard let prior = relatedReturnStack.pop(auth: catalog.snapshot()) else { close(); return }
        open(prior.movie, preferredCID: prior.cid, accountResume: prior.seconds,
            entryIntent: .evictedReturn, playbackIntentOverride: prior.wantsPlayback, rateOverride: prior.rate)
    }
    private func closePlayback(preservingStartupWarmFor bvid: String?, preservingPlayerFullscreen: Bool = false, flushHistory: Bool = false) {
        cancelStartupSidecarGate()
        invalidateStartupTap("closed")
        activeDiagnosticsTapID=nil
        StartupTapMeasurementLedger.shared.clearSnapshot(ownerID:startupMeasurementOwner)
        closeDrainReceipt=nil
#if canImport(Libmpv)
        earlyAdmissionSurfaceOwner=nil;attachedSurfaceOwner=nil
#endif
        playURLLoadCoordinator.invalidate();requestedPlaybackCID=nil
        retireViewportStartup()
        catalog.cancelPendingStartupWarmup(preserving:bvid)
        if !preservingPlayerFullscreen { exitPlayerFullscreen() }
#if canImport(Libmpv)
        invalidateCloudResume()
        cancelPlaybackCompletion()
        cancelDeferredReferenceReconnect();referenceReconnectReopenPosition=nil;referenceRecovery?.retire();referenceRecovery=nil
        audioRecoveryRefreshTask?.cancel();audioRecoveryRefreshTask=nil;retainedAudioRecoveryTaskID=nil;cancelEarlyAudioRefresh();earlyAudioRefreshOwner.reset();audioRecoveryFailedURLs.removeAll();audioRecoveryRefreshAttempts=0;audioRecoveryCompatibilityHistory = .init();audioRefreshHadGenuineExhaustion=false;compatibilityPrecheckSpent=false;audioRecoveryCDNConfiguration=nil;compatibleAudioReceipt=nil
        manualSwitchTask?.cancel();manualSwitchTask=nil;manualRenditionTrace=nil;manualSwitchPending=false;manualRestoreControls=nil;manualVariantIssue=nil
        let closingID=generation
        let closingWasReady=ready
        let closingHistoryOwner=historyWriteOwner
        let closingAID=detailAID
#endif
        historyWriteOwner=nil
        catalog.referenceHistoryFinalization.retire()
        historyProgressLane.cancel(preservingLast:true)
        resetDetailContent();nativeMuted=false;shelfPanel=nil;position=0;duration=0;playbackPaused=false;controlsPending=false;editingSeek=false;sliderValue=0;gesturePreviewSeconds=nil
        speedBoostPhase = .idle; speedBoostRate = PlayerSpeedBoostPolicy.defaultBoostRate; isSpeedBoostLockHighlighted = false
#if canImport(Libmpv)
        stopRelay();nativeSurface?.metalLayer.clear()
#endif
        generation=UUID();loadTask?.cancel();observation=nil
        closeCompletion?.cancel();closeCompletion=nil
#if !canImport(Libmpv)
        player.pause();player.replaceCurrentItem(with:nil)
#endif
        if flushHistory {
            localHistory.flushPendingWrites()
        }
#if canImport(Libmpv)
        if let plan=activePlan,catalog.isCurrent(plan),let movie=current,let cid=currentCID,
           let owner=closingHistoryOwner,catalog.historyWriteOwner()==owner,owner.scope==localHistory.writeScope{
            catalog.referenceHistoryFinalization.begin(closingID,lane:historyProgressLane)
            // Start the snapshot immediately on runtime queue. The result is tagged with the
            // prior media UUID and will be committed only while that exact scoped entry exists.
            let (result,continuation)=AsyncStream<(Double?,Double?,CFTimeInterval)>.makeStream()
            native.snapshotAndStop {pos,duration in
                continuation.yield((pos,duration,CACurrentMediaTime()));continuation.finish()
            }
            closeCompletion=Task{@MainActor [weak self, catalog, localHistory] in
                for await (pos,duration,stoppedAt) in result {
                    if closingWasReady { self?.relatedReturnStack.updatePosition(mediaID:closingID,seconds:pos) }
                    guard let pos,let duration,catalog.isCurrent(plan),catalog.historyWriteOwner()==owner else{return stoppedAt}
                    if localHistory.saveProgress(bvid:movie.bvid,cid:cid,playbackID:closingID,
                                                 elapsed:pos,duration:duration,scope:owner.scope,persistence:.offMainImmediate){
                        guard let self else{return stoppedAt}
                        self.reloadHistory()
                        // This snapshot belongs to exactly the retired media; the
                        // next startup waits only for native stop, never this POST.
                        guard self.finalizingHistoryPlaybackID==closingID else{return stoppedAt}
                        self.submitHistoryProgress(movie:movie,aid:closingAID,cid:cid,pos:pos,duration:duration,
                            owner:owner,playbackID:closingID,closing:true,force:true)
                    }
                    return stoppedAt
                }
                return nil
            }
        }else if relatedReturnStack.contains(mediaID:closingID) {
            // Navigation progress is local-only and available even in guest/incognito.
            // Drain the same native engine once; never write this return intent to history.
            let (result,continuation)=AsyncStream<(Double?,CFTimeInterval)>.makeStream()
            native.snapshotAndStop {pos,_ in
                continuation.yield((pos,CACurrentMediaTime()));continuation.finish()
            }
            closeCompletion=Task{@MainActor [weak self] in
                for await (pos,stoppedAt) in result {
                    if closingWasReady { self?.relatedReturnStack.updatePosition(mediaID:closingID,seconds:pos) }
                    return stoppedAt
                }
                return nil
            }
        }else{
            // Even a guest, incognito, or non-history session has a native drain.
            // Keep a single completion for this queue operation; no extra snapshot.
            let (result,continuation)=AsyncStream<CFTimeInterval>.makeStream()
            let receipt=MacStartupMetadataExperiment.enabled(MacStartupMetadataExperiment.earlyAdmissionKey)
                ? MacCloseDrainReceipt():nil
            closeDrainReceipt=receipt
            native.stop(onStopped:{
                let stoppedAt=CACurrentMediaTime()
                receipt?.complete(at:stoppedAt)
                continuation.yield(stoppedAt);continuation.finish()
            })
            closeCompletion=Task{@MainActor in
                for await stoppedAt in result{return stoppedAt}
                return nil
            }
        }
        pendingNativeURL=nil;nativeResumeTime=0;nativeResumePaused=false;nativeResumeMuted=nil;confirmedUnplayableVideoURLs.removeAll();nativeStage="";relayStage=""
#endif
        activePlan=nil;apiMilliseconds=nil;fileLoadedMilliseconds=nil;restartMilliseconds=nil;rawRestartMilliseconds=nil;drawableMilliseconds=nil;audioReadyMilliseconds=nil;audioReadySinceSubmitMilliseconds=nil;audioPrecheckMilliseconds=nil;audioSwitchCount=0;selectedAudioHost=nil;selectedAudioSpecification=nil;playbackDiagnostics = .init();lastDiagLogClock=0;mediaOpenClock=nil;mpvSubmitClock=nil;selectedRoute = nil; currentDetail=nil;currentCID=nil;current = nil; fileTitle = nil; playbackIssue = nil; loadingPlayback = false; ready = false
    }
    func browse(_ s:Section) {
        cancelSearchResolution()
        if s==section{if current != nil || fileTitle != nil{close()};return}
        saveCurrentBrowseCache()
        clearCardStartup();close();listGeneration=UUID()
        clearDynamicFeedLane();listIssue=nil;loading=false;canLoadMore=false
        section=s
        if s == .dynamic {
            listing=[];browseRawVideos=[]
            _ = restoreDynamicFeedIfPresent(dynamicBrowseContext())
        } else if s == .history {
            listing=[];browseRawVideos=[]
            reloadHistory()
        } else if s == .favorites || s == .watchLater {
            listing=[];browseRawVideos=[]
        } else if !restoreBrowseCacheIfValid(for: s) {
            listing=[];browseRawVideos=[]
            recommendSnapshotVideos=[];recommendationSnapshotEligible=true;recommendationActualSource=nil
        }
    }
    func retryPlayback() {
#if canImport(Libmpv)
        if deferredReferenceReconnect != nil,resumeDeferredReferenceReconnect(explicitUserRetry:true){return}
        if let target=referenceReconnectReopenPosition,target.isFinite,target>=0 {
            if let movie=current,let cid=currentCID,let reference=referenceRecovery,let plan=activePlan,
               reference.mediaID==generation,reference.movie.bvid==movie.bvid,reference.cid==cid,
               reference.ownsReconnectPresentation(plan:plan,ownerCurrent:true) {
                let muted=nativeMuted,rate=speed
                open(movie,preferredCID:cid,entryIntent:.recovery,playbackIntentOverride:true,rateOverride:rate,
                    experimentalRecoveryResume:(seconds:target,muted:muted));return
            }
            referenceReconnectReopenPosition=nil // never carry old account position into a new route
        }
#endif
        guard let movie=current else { return }
        // Even a request that failed before currentCID was published still
        // owns the explicitly selected part, not the feed's default CID.
        open(movie,preferredCID:currentCID ?? requestedPlaybackCID,entryIntent:.recovery)
    }
    func open(_ movie: Movie, preferredCID: Int? = nil, resume: Bool = false, userTap: Bool = false,
              accountResume: Double? = nil, preservingPlayerFullscreen: Bool = false,
              entryIntent requestedEntry: PlaybackLoadEntryIntent? = nil, playbackIntentOverride:Bool? = nil,
              acceptedTap:StartupTapIntent?=nil, rateOverride:Double?=nil,
              resolvedSearchReceipt:DesktopCatalog.ResolvedSearchDetailReceipt?=nil,
              experimentalRecoveryResume:(seconds:Double,muted:Bool?)?=nil) {
        let tapAt=CACurrentMediaTime()
        let decision=SharedPlaybackEntryDecision.resolve(requestedEntry:requestedEntry,
            explicitResume:resume || accountResume != nil,preferredCID:preferredCID,previousBVID:current?.bvid,
            nextBVID:movie.bvid,previousWantsPlayback:!playbackPaused,autoplay:VideoPlaybackPreferenceStorage.autoplayEnabled(),
            playbackIntentOverride:playbackIntentOverride)
        let entryIntent=decision.entry,readsHistory=decision.readsHistory,nextWantsPlayback=decision.wantsPlayback
        if nextWantsPlayback {
            MPVRelaySharedSessionPool.preconnectObservedHealthyOrigins(scope: .current())
        }
        let nextRate=rateOverride ?? (decision.retainsRate ? speed:CiliPlaybackPreferenceStorage.readDefaultRate())
        let overlapClose=MacPlaybackOpenOrdering.permitsOverlap(entry:entryIntent,previousBVID:current?.bvid,nextBVID:movie.bvid,
            selectedCID:preferredCID,isPGC:movie.isPGC,explicitPlaybackIntent:playbackIntentOverride != nil)
        var measurement:StartupTapIntent?
        if let acceptedTap{measurement=acceptedTap}
        else if userTap,nextWantsPlayback {
            measurement=StartupTapMeasurementLedger.shared.begin(bvid:movie.bvid,cid:preferredCID,
                source:"macCard",at:tapAt,ownerID:startupMeasurementOwner)
        }else{measurement=nil}
        cancelSearchResolution()
        invalidateStartupTap("navigation")
        closePlayback(preservingStartupWarmFor: entryIntent.allowsStartupCache ? movie.bvid:nil,
                      preservingPlayerFullscreen: preservingPlayerFullscreen)
        guard let loadID=playURLLoadCoordinator.begin(entryIntent:entryIntent) else {
            if let measurement{StartupTapMeasurementLedger.shared.invalidate(measurement,reason:"loadAdmissionRejected")}
            return
        }
        if measurement==nil,nextWantsPlayback,entryIntent != .recovery {
            measurement=StartupTapMeasurementLedger.shared.beginConfirmedAdmissionOnly(
                bvid:movie.bvid,cid:preferredCID,at:tapAt,ownerID:startupMeasurementOwner)
        }
        if let measurement,nextWantsPlayback {
            StartupTapMeasurementLedger.shared.recordConfirmedAdmission(
                bvid:movie.bvid,cid:preferredCID,at:tapAt,
                ownerID:startupMeasurementOwner,expectedTapID:measurement.id)
        }
        speed = nextRate
        playbackPaused = !nextWantsPlayback
#if canImport(Libmpv)
        nativeResumePaused=playbackPaused
        nativeResumeMuted=entryIntent == .recovery ? experimentalRecoveryResume?.muted:nil
        manualRestoreControls = (rate: nextRate, volume: volume)
#endif
        requestedPlaybackCID=preferredCID
        let closeReturnedAt=CACurrentMediaTime()
        recoveryCoordinator.reset()
        routeRetryBudget.resetForExplicitUserChange()
        chainFailedVideoURLMemory.clear()
        recoveryAttemptCount=0
        if let measurement {
            if nextWantsPlayback,
               let claimed=StartupTapMeasurementLedger.shared.claim(bvid:movie.bvid,cid:preferredCID,
                    ownerID:startupMeasurementOwner),claimed.id==measurement.id {
                startupTapIntent=claimed
                activeDiagnosticsTapID=claimed.id
                #if canImport(Libmpv)
                StartupTapMeasurementLedger.shared.recordEngine(claimed,engine:.mpv)
                #else
                StartupTapMeasurementLedger.shared.recordEngine(claimed,engine:.avplayer)
                #endif
                noteStartupSubphase("macCloseReturnedMs",at:closeReturnedAt,
                    extra:["macStartupExperimentFlags":String(MacStartupExperimentFlagSnapshot.current()),
                        "macStartupExperimentSingleOpenAudio":MPVAudioStartupPrecheck.experimentalSingleOpenAudioEnabled ? "1":"0"])
            }else{
                StartupTapMeasurementLedger.shared.invalidate(measurement,
                    reason:nextWantsPlayback ? "tapClaimRejected":"autoplayDisabled")
            }
        }
        let closing=closeCompletion
        let id=generation
        let immediateAdmission:Bool
        if #available(macOS 26.0,*) {
            #if !DEBUG
            immediateAdmission=overlapClose
            #else
            immediateAdmission=overlapClose && MacStartupMetadataExperiment.enabled(MacStartupMetadataExperiment.earlyAdmissionKey)
            #endif
        }else{immediateAdmission=false}
        let drainReceipt=immediateAdmission ? closeDrainReceipt:nil
#if canImport(Libmpv)
        if immediateAdmission {earlyAdmissionSurfaceOwner=id}
#endif
        beginStartupSidecarGate(mediaID:id)
        let auth=catalog.snapshot()
        let historyReadScope=readsHistory ? catalog.snapshot(.historyRead) : nil
        historyWriteOwner=catalog.historyWriteOwner()
#if canImport(Libmpv)
        referenceHistory.begin(movie:movie,entryIntent:entryIntent,selectedCID:preferredCID,catalog:catalog)
#endif
        let loadOperation:@MainActor @Sendable () async ->Void = { [weak self, catalog] in
            do {
                guard let self else{return}
                @MainActor func validateOwner() throws {
                    try Task.checkCancellation()
                    guard self.generation==id,self.playURLLoadCoordinator.owns(loadID,entryIntent:entryIntent)
                    else{throw CancellationError()}
                    guard self.catalog.snapshot()==auth else{throw CatalogError.changedScope}
                    if let historyReadScope,catalog.snapshot(.historyRead) != historyReadScope{throw CatalogError.changedScope}
                }
                let (plan,details,cid,saved,apiElapsed,requestKey,cacheCommit)=try await MacPlaybackOpenOrdering.load(
                    overlap:overlapClose,
                    awaitClose:{
                        let stoppedAt:CFTimeInterval?
                        if let completed=drainReceipt?.completedAt{stoppedAt=completed}
                        else{stoppedAt=await closing?.value}
                        try validateOwner()
                        // The queue callback's timestamp is the actual native drain;
                        // the join observation can be later when API takes longer.
                        if let stoppedAt{self.noteStartupSubphase("macNativeCloseStoppedMs",at:stoppedAt)}
                        self.noteStartupSubphase("macCloseAwaitDoneMs",extra:["macCloseOverlap":overlapClose ? "1":"0"])
                    },request:{
                        try validateOwner()
                        // Exact same-page/history continues to read the retired snapshot only
                        // after close. A distinct ordinary open needs no previous progress.
                        let saved=readsHistory && resume ? self.localHistory.entries.first(where:{$0.id==movie.bvid}) : nil
                        let requestedCID=preferredCID ?? saved?.cid
                        self.requestedPlaybackCID=requestedCID
                        let requestKey=catalog.startupSpeculationIdentity(movie)
                        let apiStarted=CACurrentMediaTime()
                        self.noteStartupSubphase("macAPIAdmittedMs",at:apiStarted)
                        let detailObserver:MacDemandDetailObserver?
                        #if DEBUG
                        if let tap=self.startupTapIntent {
                            detailObserver={[weak self] phase,at in
                                guard let self,!Task.isCancelled,self.generation==id,self.playURLLoadCoordinator.owns(loadID,entryIntent:entryIntent),
                                      self.catalog.snapshot()==auth,self.catalog.startupSpeculationIdentity(movie)==requestKey,
                                      self.startupTapIntent?.id==tap.id else{return}
                                self.noteStartupSubphase(phase.rawValue,at:at)
                            }
                        }else{detailObserver=nil}
                        #else
                        detailObserver=nil
                        #endif
                        // The Mac's actual accepted tap owns the same typed
                        // READY claim as mobile. Do not turn a measurement-only
                        // admission into a resource grant or alter cold proof.
                        let readyDemand:DesktopCatalog.ReferenceConfirmedDemand? = {
                            guard nextWantsPlayback,entryIntent == .newOpen,!movie.isPGC,let tap=self.startupTapIntent,!tap.measurementOnly,
                                  StartupTapMeasurementLedger.shared.ownsClaimedPhysicalAction(tap,ownerID:self.startupMeasurementOwner,
                                      bvid:movie.bvid,requestedCID:requestedCID),
                                  let scope=catalog.referenceReadyForegroundScope(for:requestKey) else{return nil}
                            let ownerCurrent:@MainActor @Sendable ()->Bool = {[weak self] in
                                guard let self,!Task.isCancelled,self.generation==id,
                                      self.playURLLoadCoordinator.owns(loadID,entryIntent:entryIntent),
                                      self.startupTapIntent?.id==tap.id,!self.playbackPaused,
                                      self.catalog.snapshot()==auth,self.catalog.startupSpeculationIdentity(movie)==requestKey,
                                      StartupTapMeasurementLedger.shared.ownsClaimedPhysicalAction(tap,ownerID:self.startupMeasurementOwner,
                                      bvid:movie.bvid,requestedCID:requestedCID) else{return false}
                                return true
                            }
                            return .init(ownerID:id,bvid:movie.bvid,aid:movie.aid,page:nil,cid:requestedCID,
                                confirmedAt:tap.at,issuedAt:DispatchTime.now().uptimeNanoseconds,scope:scope,startupScope:requestKey.scope,
                                ownerIsCurrent:ownerCurrent,wantsPlayback:nextWantsPlayback,coldScopeIsCurrent:{
                                    ownerCurrent() && NSApp.isActive && catalog.referenceReadyForegroundScope(for:requestKey)==scope
                                })
                        }()
                        let (plan,details,cid,cacheCommit)=try await catalog.stream(movie,selectedCID:requestedCID,entryIntent:entryIntent,
                            expectedAuth:auth,startupTapIntent:self.startupTapIntent,resolvedSearchReceipt:resolvedSearchReceipt,
                            onDetailRequestStarted:{[weak self] in
                                guard let self,self.generation==id,self.playURLLoadCoordinator.owns(loadID,entryIntent:entryIntent),
                                      self.catalog.snapshot()==auth else{return}
                                self.noteStartupSubphase("macDetailRequestStartedMs")
                            },immediateAdmission:immediateAdmission,demandDetailObserver:detailObserver,
                            referenceReadyDemand:readyDemand)
                        try validateOwner()
                        let apiReceived=CACurrentMediaTime()
                        self.noteStartupSubphase("macAPIResultReceivedMs",at:apiReceived)
                        return (plan,details,cid,saved,(apiReceived-apiStarted)*1000,requestKey,cacheCommit)
                    })
                // The overlap creates a new suspension after the API result. Compare
                // the complete existing cache/request profile (not just auth/CDN), and
                // never install an expired signed manifest after a prolonged drain.
                try validateOwner()
                guard self.catalog.isCurrentSelection(plan),catalog.startupSpeculationIdentity(movie)==requestKey,
                      (!overlapClose || plan.manualManifest.map{PlayURLMediaExpiration.isReusable(expirationDate:$0.expiresAt)} == true),
                      let url=plan.videoCandidates.first else{
                    self.invalidateStartupTap("planScopeChanged")
                    self.loadingPlayback=false;self.playbackIssue=CatalogError.changedScope.localizedDescription;return
                }
                self.currentDetail=details;self.currentCID=cid;self.activePlan=plan;self.apiMilliseconds=apiElapsed
                catalog.commitOpenedStartup(cacheCommit,movie:movie,cid:cid)
                self.noteStartupSubphase("macDetailPublishedMs")
                // Manual requests are allowed during startup. If the explicit
                // subject was provisional, rebind automatically after release;
                // the common detail gate still holds unrequested sidecars here.
                self.ensureDetailContentLoaded()
#if canImport(Libmpv)
                let explicitPreferredCID = preferredCID ?? (accountResume != nil && entryIntent == .historyContinuation ? cid : nil)
                if let explicit=SharedReferenceHistoryCoordinator.explicitResumeTime(entryIntent:entryIntent,
                    readsHistory:readsHistory,preferredCID:explicitPreferredCID,actualCID:cid,accountResume:accountResume,
                    savedCID:saved?.cid,savedElapsed:saved?.elapsed,recoverySeconds:experimentalRecoveryResume?.seconds){
                    self.nativeResumeTime=explicit
                }else{
                    self.referenceHistory.prepare(movie:movie,cid:cid,details:details,plan:plan,catalog:catalog,mediaID:id,
                        localElapsed:{self.localHistory.entries.first(where:{$0.id==movie.bvid && $0.cid==cid})?.elapsed},
                        ownerCurrent:{[weak self] in
                            guard let self,self.generation==id,self.current?.bvid==movie.bvid,self.currentCID==cid else{return false}
                            return self.playURLLoadCoordinator.owns(loadID,entryIntent:entryIntent)
                        },nativeSubmitted:{[weak self] in self?.mpvSubmitClock != nil},
                        applyInitial:{[weak self] time in self?.nativeResumeTime=time})
                }
                self.play(url,generation:id)
#else
                // The dependency-free prototype does not silently play video-only DASH.
                if !plan.expectsExternalAudio{self.play(url,generation:id)}
                else{self.playbackIssue="此开发构建尚未链接 MPV，不能播放独立音轨。";self.loadingPlayback=false}
#endif
            } catch { guard let self,self.generation==id,!Task.isCancelled,
                           self.playURLLoadCoordinator.owns(loadID,entryIntent:entryIntent) else{return}
                self.recordTerminalStartupFailure("openFailure: \(error.localizedDescription)");self.playbackIssue = error.localizedDescription; self.loadingPlayback = false
                if self.commentsLoading && self.commentTask==nil{self.loadComments(automatic:true)} }
        }
        // On the experiment lane, publish logical UI identity first, then
        // immediately execute the confirmed demand's synchronous prefix in
        // this same MainActor turn. No delay or async navigation publication.
        // Risk/account fences remain unchanged; an actual actor suspension can
        // still postpone socket admission, measured independently below.
        if #available(macOS 26.0,*),immediateAdmission {
            noteStartupSubphase("macDemandEnqueuedMs",extra:["macImmediateAdmission":"1"])
            current=movie;loadingPlayback=true;mediaOpenClock=CACurrentMediaTime()
            let task=Task.immediate(priority:PlaybackEntryIntent.confirmedDemand.priority,operation:loadOperation)
            if generation==id,playURLLoadCoordinator.owns(loadID,entryIntent:entryIntent){loadTask=task}
            else{task.cancel()}
        }else{
            loadTask=Task(priority:PlaybackEntryIntent.confirmedDemand.priority,operation:loadOperation)
            noteStartupSubphase("macDemandEnqueuedMs")
            current=movie;loadingPlayback=true;mediaOpenClock=CACurrentMediaTime()
        }
    }
    nonisolated static let supportedLocalVideoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "avi", "webm", "ts", "flv", "wmv", "mpg", "mpeg"
    ]
    nonisolated static func isSupportedLocalVideoFile(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let ext = url.pathExtension.lowercased()
        if supportedLocalVideoExtensions.contains(ext) { return true }
        if let type = UTType(filenameExtension: ext) {
            return type.conforms(to: .movie) || type.conforms(to: .video)
        }
        return false
    }
    @discardableResult func openLocalFile(url: URL) -> Bool {
        guard Self.isSupportedLocalVideoFile(url) else { return false }
        clearCardStartup()
        close(); speed = CiliPlaybackPreferenceStorage.readDefaultRate()
#if canImport(Libmpv)
        manualRestoreControls = (rate: speed, volume: volume)
#endif
        fileTitle = url.lastPathComponent; loadingPlayback = true; mediaOpenClock = CACurrentMediaTime()
        play(url, generation: generation)
        return true
    }
    func openFile() {
        clearCardStartup()
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.movie,.mpeg4Movie,.quickTimeMovie]; panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let u = panel.url else { return }
        _ = openLocalFile(url: u)
    }
    private func play(_ u: URL, generation id: UUID) {
        // Once the successor starts, no deferred final snapshot may initiate or
        // fall back to a new network POST, even for the same BV/CID.
        if finalizingHistoryPlaybackID != nil {
            catalog.referenceHistoryFinalization.retire();historyProgressLane.cancel(preservingLast:true)
        }
        selectedRoute = u.isFileURL ? nil : .selected(url:u)
#if canImport(Libmpv)
        pendingNativeURL=u
        let surfaceState=currentNativeSurfaceAdmissionState()
        noteStartupSubphase("macPlayRequestedMs",extra:["macSurfaceReadyAtPlay":surfaceState == .ready ? "1":"0",
            "macSurfaceStateAtPlay":surfaceState.rawValue])
        startNativeIfReady()
#else
        let item = AVPlayerItem(url:u)
        observation = item.observe(\.status, options:[.initial,.new]) { [weak self] item,_ in
            let status = item.status
            Task { @MainActor [weak self] in
                guard let self,self.generation==id else{return}
                if let plan=self.activePlan,!self.catalog.isCurrent(plan){self.close();return}
                if status == .readyToPlay {
                    self.ready = true; self.loadingPlayback = false
                    if !self.playbackPaused{self.player.playImmediately(atRate: Float(self.speed))}
                    self.recordHistory()
                    self.loadSupplementalIfNeeded()
                } else if status == .failed { self.loadingPlayback = false; self.ready = false; self.playbackIssue = "播放器无法打开这个片源。" }
            }
        }
        player.replaceCurrentItem(with:item)
        releaseStartupSidecars(mediaID:id,reason:"nativeEnqueued")
#endif
    }
#if canImport(Libmpv)
    private func invalidateCloudResume(){
        if referenceHistory.invalidate(){nativeResumeTime=0}
    }
    private func applyLateCloudResumeIfNeeded(position:Double,duration:Double,attempt:UUID)->Bool{
        guard let resume=referenceHistory.takeLate(catalog:catalog,mediaID:generation,currentCID:currentCID,
            ready:ready,editingSeek:editingSeek,manualSwitchPending:manualSwitchPending,playbackPaused:playbackPaused,
            position:position,duration:duration) else{return false}
        let target=resume.target,receipt=resume.receipt
        let tap=startupTapIntent, measurement=startupTapAttempt
        let diagnosticsTapID=activeDiagnosticsTapID
        let bvid=current?.bvid ?? "-"
        if let tap, let measurement {
            _ = StartupTapMeasurementLedger.shared.registerLateHistorySeek(tap,owner:startupMeasurementOwner,
                cid:resume.cid,attempt:measurement,receipt:receipt)
        }
        let cid=resume.cid
        native.command(["seek",String(target),"absolute+exact"],expected:attempt,
            authorization:resume.authorization,
            onNativeCommandIssued:{ at in
                receipt.markIssued(at:at)
                Task { @MainActor in
                    // Event only: do not classify a pending tap at delivery time.
                    StartupTapMeasurementLedger.shared.recordLateHistorySeekIssued(receipt,
                        tapID:diagnosticsTapID,bvid:bvid,cid:cid,nativeAttemptID:attempt)
                }
            })
        return true
    }
#endif
    private func recordHistory(){
        guard let movie=current,let cid=currentCID,let plan=activePlan,catalog.isCurrent(plan),
              let owner=historyWriteOwner,catalog.historyWriteOwner()==owner else{return}
        if localHistory.record(movie:movie,cid:cid,playbackID:generation,scope:owner.scope){reloadHistory()}
    }
    private func submitHistoryProgress(movie:Movie,aid:Int?,cid:Int,pos:Double,duration:Double,
        owner:SharedPlaybackHistoryWriteOwner,playbackID:UUID,closing:Bool=false,force:Bool){
        guard catalog.historyWriteOwner()==owner else{return}
        let playbackIsCurrent:@MainActor @Sendable ()->Bool = {[weak self] in
            guard let self else{return false}
            if closing {return self.finalizingHistoryPlaybackID==playbackID}
            return self.generation==playbackID && self.historyWriteOwner==owner &&
                self.current?.bvid==movie.bvid && self.currentCID==cid && self.ready
        }
        guard playbackIsCurrent() else{return}
        let report=SharedPlaybackHistoryReport(aid:aid ?? movie.aid,cid:cid,progress:pos,
            duration:duration > 0 && duration.isFinite ? duration : nil,bvid:movie.bvid,
            pgcSeasonID:movie.pgcSeasonID,pgcEpisodeID:movie.pgcEpisodeID)
        historyProgressLane.submit(report,owner:owner,threshold:catalog.historySyncThreshold,force:force){[catalog] report,owner in
            // Captured history owner, not a late lookup of the current main account.
            try? await catalog.reportVideoHistory(report,owner:owner,playbackIsCurrent:playbackIsCurrent)
        }
    }
    private func sampleHistoryProgress(position:Double,duration:Double,force:Bool){
        guard ready,let movie=current,let cid=currentCID,let plan=activePlan,catalog.isCurrent(plan),
              let owner=historyWriteOwner else{return}
        guard catalog.historyWriteOwner()==owner else{
            historyWriteOwner=nil;historyProgressLane.cancel();return
        }
        submitHistoryProgress(movie:movie,aid:detailAID,cid:cid,pos:position,duration:duration,
            owner:owner,playbackID:generation,force:force)
    }
    var startupDiagnosticsPresentation:StartupDiagnosticsPresentation{
#if canImport(Libmpv)
        let fallbackEngine:StartupLaunchEngineMarker = .mpv
        let isResume = nativeResumeTime > 0.25
#else
        let fallbackEngine:StartupLaunchEngineMarker = .avplayer
        let isResume = false
#endif
        let didFail = playbackIssue != nil
        guard let bvid=current?.bvid,!bvid.isEmpty,let tapID=activeDiagnosticsTapID else{
            return StartupDiagnosticsPresentation.make(
                snapshot:nil,legacyFirstFrameTotalMs:nil,fallbackEngine:fallbackEngine,
                isPending:false,didFail:false,isResume:false)
        }
        let matched=StartupTapMeasurementLedger.shared.snapshot(
            ownerID:startupMeasurementOwner,tapID:tapID,bvid:bvid,cid:currentCID ?? requestedPlaybackCID,attemptID:startupTapAttempt)
        let isPending = matched != nil && loadingPlayback && !didFail
        return StartupDiagnosticsPresentation.make(
            snapshot:matched,legacyFirstFrameTotalMs:nil,fallbackEngine:fallbackEngine,
            isPending:isPending,didFail:matched != nil && didFail,isResume:matched != nil && isResume)
    }
    var diagnosticsText:String{
        func ms(_ value:Double?)->String{value.map{String(format:"%.0f ms",$0)} ?? "未观测"}
        let variant=activePlan?.variant
        let audioHost=selectedAudioHost
        let route=selectedRoute?.displayText ?? "未知"
#if canImport(Libmpv)
        let relay=relayStage
#else
        let relay="未链接 MPV"
#endif
        return (startupDiagnosticsPresentation.exportLines + [
                "CDN 设置 "+(activePlan?.networkSelection.mode ?? "未知"),"视频线路 "+route,
                "音频线路 "+(audioHost.map{MPVStableVideoRangeRelay.strictCDNHostLabel(for:$0)} ?? "未知"),
                "实际音轨（解码） "+(selectedAudioSpecification?.label ?? "未观测"),
                "画质 "+(variant.map{BiliVideoQuality.title(for:$0.quality)} ?? "未知"),
                "编码 "+(variant?.codec ?? "未知"),relay,
                "音轨切换 \(audioSwitchCount)",
                "掉帧(VO/解码) \(playbackDiagnostics.voDrop.map(String.init) ?? "未观测") / \(playbackDiagnostics.decDrop.map(String.init) ?? "未观测")",
                "缓冲暂停 \(playbackDiagnostics.pausedForCache ? "是":"否")（累计 \(playbackDiagnostics.cacheStallCount) 次）",
                "缓存 \(playbackDiagnostics.cacheBuffering.map{String(format:"%.0f%%",$0)} ?? "未观测") / \(playbackDiagnostics.cacheDuration.map{String(format:"%.1fs",$0)} ?? "未观测")",
                "avsync \(ms(playbackDiagnostics.avsyncMs))（峰值 \(ms(playbackDiagnostics.maxAvsyncMs))）",
                "硬解 \(playbackDiagnostics.hwdecCurrent ?? "未观测") · 源/渲染fps \(playbackDiagnostics.containerFps.map{String(format:"%.2f",$0)} ?? "-") / \(playbackDiagnostics.estimatedVfFps.map{String(format:"%.2f",$0)} ?? "-")",
                "展示fps/p50/p95/max/g40/g60 "+(playbackDiagnostics.presentStats.map{String(format:"%.1f / %@ / %@ / %@ / %d / %d",$0.fps,ms($0.p50Ms),ms($0.p95Ms),ms($0.maxMs),$0.ge40,$0.ge60)} ?? "未观测")]).joined(separator:"\n")
    }
#if canImport(Libmpv)
    private func cancelPlaybackCompletion(){
        playbackCompletionTask?.cancel();playbackCompletionTask=nil;playbackCompletionID=UUID()
    }
    private func handlePlaybackCompletion(mediaID:UUID,attempt:UUID){
        cancelPlaybackCompletion()
        guard ready,!manualSwitchPending,!editingSeek,nativeGeneration==attempt,
              let movie=current,let detail=currentDetail,let cid=currentCID,let plan=activePlan,
              catalog.isCurrent(plan) else{return}
        let order=VideoPlaybackPreferenceStorage.playbackOrder()
        // Related auto-advance has an interactive countdown on iOS. Until its cancellation UI
        // is migrated, do not unexpectedly navigate to a new video from that setting on Mac.
        guard order != .pause,order != .autoPlayRelated else{return}
        let item=VideoItem(bvid:movie.bvid,aid:detail.aid ?? movie.aid,title:detail.title ?? movie.title,
            pic:movie.pic,desc:detail.desc,duration:movie.duration,pubdate:detail.pubdate ?? movie.pubdate,owner:detail.owner,
            stat:detail.stat,cid:detail.cid,pages:detail.pages,dimension:detail.dimension,
            pgcSeasonID:movie.pgcSeasonID,pgcEpisodeID:movie.pgcEpisodeID,ugcSeason:detail.ugcSeason)
        let token=playbackCompletionID
        playbackCompletionTask=Task{ @MainActor [weak self] in
            guard let self else{return}
            defer{if self.playbackCompletionID==token{self.playbackCompletionTask=nil}}
            let season:PgcSeasonInfo?
            if item.isPGCEpisode,order != .singleCycle {
                do{season=try await self.catalog.completionPGCSeason(movie,plan:plan)}
                catch{return} // Metadata unavailable is not a reason to invent a next episode.
            }else{season=nil}
            // Recheck EOF on the serial runtime queue after asynchronous metadata. A stale EOF
            // callback may have been queued just before a user seek or replay.
            let stillEnded=await withCheckedContinuation { continuation in
                self.native.confirmCompletion(expected:attempt){ continuation.resume(returning:$0) }
            }
            guard stillEnded,!Task.isCancelled,self.playbackCompletionID==token,self.generation==mediaID,
                  self.nativeGeneration==attempt,self.currentCID==cid,self.playbackPaused,self.ready,
                  !self.manualSwitchPending,!self.editingSeek,self.catalog.isCurrent(plan),
                  VideoPlaybackPreferenceStorage.playbackOrder()==order else{return}
            switch VideoPlaybackCompletionResolver.resolve(order:order,detail:item,selectedCID:cid,
                    pgcSeasonInfo:season,relatedVideos:[]) {
            case .pause,.selectRelatedVideo:return
            case .replayCurrent:self.native.replayCompleted(expected:attempt)
            case .selectPage(let page):
                self.open(movie,preferredCID:page.cid,preservingPlayerFullscreen:true,entryIntent:.manualPage,
                    playbackIntentOverride:true)
            case .selectUgcSeasonEpisode(let video),.selectPgcEpisode(let video):
                self.open(Movie(video),preferredCID:video.cid,preservingPlayerFullscreen:true,entryIntent:.manualPage,
                    playbackIntentOverride:true)
            }
        }
    }
#endif
    func togglePlayback(){
        invalidateStartupTap("manualPlaybackToggle")
#if canImport(Libmpv)
        if var pending=deferredReferenceReconnect {
            if !playbackPaused && !pending.requiresExplicitRetry {
                playbackPaused=true;nativeResumePaused=true
                if audioRecoveryRefreshTask != nil{referenceReconnectReopenPosition=pending.ticket.position;cancelDeferredReferenceReconnect();loadingPlayback=false;playbackIssue="播放已暂停"}
                else{pending.requiresExplicitRetry=true;deferredReferenceReconnect=pending}
            }else{_ = resumeDeferredReferenceReconnect(explicitUserRetry:true)}
            return
        }
        if referenceReconnectReopenPosition != nil {retryPlayback();return}
#endif
        guard ready else{return}
#if canImport(Libmpv)
        invalidateCloudResume()
        cancelPlaybackCompletion()
        guard let attempt=nativeGeneration else{return};native.togglePlayback(expected:attempt)
#else
        if player.timeControlStatus == .paused {player.play()} else {player.pause()}
#endif
    }
    func seek(_ delta:Double) {
        invalidateStartupTap("seek")
#if canImport(Libmpv)
        invalidateCloudResume()
        cancelPlaybackCompletion();disposeActiveBackupProbeLease()
        if var pending=deferredReferenceReconnect,delta.isFinite {
            let target=min(max(0,pending.ticket.position+max(-120,min(120,delta))),duration>0 ? duration:Double.greatestFiniteMagnitude)
            if audioRecoveryRefreshTask==nil,let updated=pending.reference.retargetDeferredReconnect(pending.ticket,position:target,
                wantsPlayback:pending.ticket.wantsPlayback,ownerCurrent:true){pending.ticket=updated;pending.requiresExplicitRetry=true;deferredReferenceReconnect=pending;position=target}
            else{referenceReconnectReopenPosition=target;cancelDeferredReferenceReconnect();loadingPlayback=false;playbackIssue="播放位置已更改";position=target}
            return
        }
        if let old=referenceReconnectReopenPosition,delta.isFinite {
            let target=max(0,min(old+max(-120,min(120,delta)),duration>0 ? duration:Double.greatestFiniteMagnitude))
            referenceReconnectReopenPosition=target;position=target;return
        }
        guard ready, delta.isFinite else{return}
        native.command(["seek",String(max(-120,min(120,delta))),"relative+exact"])
#else
        guard ready, let item = player.currentItem else {return}
        let now = player.currentTime().seconds; guard now.isFinite else {return}
        let dur = item.duration.seconds
        let end = dur.isFinite ? dur : Double.greatestFiniteMagnitude
        player.seek(to:CMTime(seconds:min(end,max(0,now+delta)),preferredTimescale:600))
#endif
    }
    private static var diagLogEnabled: Bool {
        MacPlaybackDiagLogger.isEnabled
    }

    func readControls(includeDiagnostics:Bool=false){
#if canImport(Libmpv)
        guard ready,!controlsPending,let attempt=nativeGeneration else{return};controlsPending=true
        let wantsDiagLog = includeDiagnostics || Self.diagLogEnabled || startupTapIntent != nil
        // piggyback only on a normal diagnostics sample after drawable qualification
        let includeStartupMediaSnapshot=startupTapIntent != nil && startupMediaSnapshotEligibleNativeID==attempt
            && CACurrentMediaTime()-lastDiagLogClock>=1.0
        native.readControls(expected:attempt,includeDiagnostics:wantsDiagLog,includeStartupMediaSnapshot:includeStartupMediaSnapshot){[weak self] observed,values in Task{@MainActor [weak self] in
            guard let self,self.nativeGeneration==observed else{return};self.controlsPending=false
            guard let values else{return}
            let priorMuted=self.nativeMuted || self.volume<=0
            if let muted=values.muted, muted != self.nativeMuted {self.nativeMuted=muted}
            if let v=values.position,abs(v-self.position)>0.08 {self.position=max(0,v)};if let v=values.duration,abs(v-self.duration)>0.01 {self.duration=max(0,v)}
            let becamePaused=values.paused==true && !self.playbackPaused
            if let v=values.speed,self.speedBoostPhase != .boosting,v != self.speed {self.speed=v};if let v=values.volume,v != self.volume {self.volume=v};if let v=values.paused {self.nativeResumePaused=v;if v != self.playbackPaused{self.playbackPaused=v}}
            if let pos=values.position,pos.isFinite,!self.editingSeek,!self.manualSwitchPending {
                let duration=values.duration ?? self.duration
                if !self.applyLateCloudResumeIfNeeded(position:pos,duration:duration,attempt:observed) {
                    // If the user already watched through the write threshold,
                    // abandon a still-pending resume rather than jump after reporting it.
                    if self.referenceHistory.hasPending && pos>=Double(self.catalog.historySyncThreshold){
                        self.invalidateCloudResume()
                    }
                    if !self.referenceHistory.hasLate {
                        self.sampleHistoryProgress(position:pos,duration:duration,force:becamePaused)
                    }
                }
            }
            if self.subtitleContextIsCurrent {
                self.subtitleStore.updateCurrentCue(at:values.position ?? self.position)
                if priorMuted != (self.nativeMuted || self.volume<=0),VideoSubtitlePreference.readStored() == .autoWhenMuted{
                    self.applySubtitlePreference()
                }
            }
            let stats = wantsDiagLog ? self.nativeSurface?.metalLayer.snapshot(for:observed) : nil
            var snapshot=self.playbackDiagnostics
            if let pfc=values.pausedForCache {
                if pfc && !snapshot.pausedForCache { snapshot.cacheStallCount += 1 }
                snapshot.pausedForCache=pfc
            }
            if wantsDiagLog {
                snapshot.voDrop=values.voDrop;snapshot.decDrop=values.decDrop
                snapshot.cacheBuffering=values.cacheBuffering;snapshot.cacheDuration=values.cacheDuration
                snapshot.avsyncMs=values.avsyncMs
                if let av=values.avsyncMs {
                    let absAv=abs(av)
                    if snapshot.maxAvsyncMs==nil || absAv>(snapshot.maxAvsyncMs ?? 0) { snapshot.maxAvsyncMs=absAv }
                }
                snapshot.containerFps=values.containerFps;snapshot.estimatedVfFps=values.estimatedVfFps
                snapshot.hwdecCurrent=values.hwdecCurrent;snapshot.presentStats=stats
            }
            if snapshot != self.playbackDiagnostics {self.playbackDiagnostics=snapshot}
            let now=CACurrentMediaTime()
            if wantsDiagLog, MacPlaybackDiagLogger.isEnabled, now-self.lastDiagLogClock>=1.0 {
                self.lastDiagLogClock=now
                let variant=self.activePlan?.variant
                var payload:[String:Any]=[
                    "event":"sample",
                    "bvid":self.current?.bvid ?? "local",
                    "quality":variant?.quality ?? -1,
                    "codec":variant?.codec ?? "unknown",
                    "videoHost":self.selectedRoute?.displayText ?? "unknown",
                    "audioHost":self.selectedAudioHost.map{MPVStableVideoRangeRelay.strictCDNHostLabel(for:$0)} ?? "unknown",
                    "relay":self.relayStage,
                    "pos":self.position,"dur":self.duration,"speed":self.speed,"paused":self.playbackPaused,
                    "cacheStallCount":self.playbackDiagnostics.cacheStallCount,"pausedForCache":self.playbackDiagnostics.pausedForCache
                ]
                if let media=values.startupMediaSnapshot,let intent=self.startupTapIntent{
                    payload["tapID"]=intent.id.uuidString;payload["nativeAttemptID"]=observed.uuidString
                    for (key,value) in media {payload[key]=value}
                }
                if let v=self.apiMilliseconds{payload["apiMs"]=v}
                if let v=self.audioPrecheckMilliseconds{payload["audioPrecheckMs"]=v}
                if let v=self.audioReadyMilliseconds{payload["audioReadyMs"]=v}
                if let v=self.audioReadySinceSubmitMilliseconds{payload["audioReadySinceSubmitMs"]=v}
                if let v=self.fileLoadedMilliseconds{payload["fileLoadedMs"]=v}
                if let v=self.rawRestartMilliseconds{payload["rawRestartMs"]=v}
                if let v=self.restartMilliseconds{payload["restartMs"]=v}
                if let v=self.drawableMilliseconds{payload["firstDrawableMs"]=v}
                payload["audioSwitchCount"]=self.audioSwitchCount
                if let spec=self.selectedAudioSpecification {
                    payload["audioStreamID"]=spec.streamID ?? -1;payload["audioCodec"]=spec.codec ?? "unknown"
                    payload["audioBitrate"]=spec.bitrate ?? 0;payload["audioCompatibilityFallback"]=spec.compatibility
                }
                if let v=values.voDrop{payload["voDrop"]=v}
                if let v=values.decDrop{payload["decDrop"]=v}
                if let v=values.cacheBuffering{payload["cacheBuf"]=v}
                if let v=values.cacheDuration{payload["cacheDurS"]=v}
                if let v=values.avsyncMs{payload["avsyncMs"]=v}
                if let v=self.playbackDiagnostics.maxAvsyncMs{payload["maxAvsyncMs"]=v}
                if let v=values.containerFps{payload["srcFps"]=v}
                if let v=values.estimatedVfFps{payload["estVfFps"]=v}
                if let v=values.hwdecCurrent{payload["hwdec"]=v}
                payload["mpvSpeedABI"]=MPVNativeSpeedCapability.current.rawValue
                for (key,value) in values.nonref.diagnosticPairs{payload[key]=value}
                if let s=stats{
                    payload["presFps"]=s.fps;payload["presCount"]=s.presented;payload["presWinMs"]=s.windowMs
                    if let v=s.p50Ms{payload["p50Ms"]=v}
                    if let v=s.p95Ms{payload["p95Ms"]=v}
                    if let v=s.maxMs{payload["maxMs"]=v}
                    payload["ge40"]=s.ge40;payload["ge60"]=s.ge60
                }
                MacPlaybackDiagLogger.write(payload)
            }
        }}
#endif
    }
    func seekAbsolute(_ seconds:Double){
        invalidateStartupTap("seek")
#if canImport(Libmpv)
        invalidateCloudResume()
        cancelPlaybackCompletion();disposeActiveBackupProbeLease()
        if var pending=deferredReferenceReconnect,seconds.isFinite,duration>0 {
            let target=max(0,min(seconds,duration))
            if audioRecoveryRefreshTask==nil,let updated=pending.reference.retargetDeferredReconnect(pending.ticket,position:target,
                wantsPlayback:pending.ticket.wantsPlayback,ownerCurrent:true){pending.ticket=updated;pending.requiresExplicitRetry=true;deferredReferenceReconnect=pending;position=target}
            else{referenceReconnectReopenPosition=target;cancelDeferredReferenceReconnect();loadingPlayback=false;playbackIssue="播放位置已更改";position=target}
            return
        }
        if referenceReconnectReopenPosition != nil,seconds.isFinite,duration>0 {
            let target=max(0,min(seconds,duration));referenceReconnectReopenPosition=target;position=target;return
        }
        guard ready,seconds.isFinite,duration>0 else{return};native.command(["seek",String(max(0,min(seconds,duration))),"absolute+exact"])
#endif
    }
    func setSpeed(_ rate:Double){
#if canImport(Libmpv)
        guard ready,rate.isFinite,(0.5...3).contains(rate) else{return}
        invalidateCloudResume()
        nativeSurface?.clearSpeedBoostForExplicitRateChange()
        native.setSpeed(rate);speed=rate
#endif
    }
    func applySpeedBoostEvent(_ event: MacPlayerSpeedBoostEvent) {
#if canImport(Libmpv)
        switch event {
        case .began(let rate, _):
            invalidateCloudResume()
            speedBoostPhase = .boosting
            speedBoostRate = rate
            isSpeedBoostLockHighlighted = false
            native.setSpeed(rate)
        case .tierChanged(let rate):
            speedBoostRate = rate
            native.setSpeed(rate)
        case .lockHighlightChanged(let highlighted):
            isSpeedBoostLockHighlighted = highlighted
        case .locked(let rate, _):
            speedBoostPhase = .locked
            speedBoostRate = rate
            isSpeedBoostLockHighlighted = false
            speed = rate
        case .restored(let rate, let didCommitLockedMetadata):
            speedBoostPhase = .idle
            isSpeedBoostLockHighlighted = false
            if ready { native.setSpeed(rate) }
            if didCommitLockedMetadata { speed = rate }
        case .clearedForExplicitRateChange:
            speedBoostPhase = .idle
            isSpeedBoostLockHighlighted = false
        case .rejected:
            break
        }
#endif
    }
    func unlockSpeedBoost() {
#if canImport(Libmpv)
        nativeSurface?.unlockSpeedBoost(isTerminated: !ready)
#endif
    }
    func setVolume(_ value:Double){
#if canImport(Libmpv)
        guard ready,value.isFinite else{return}
        let wasMuted=nativeMuted || volume<=0
        let v=max(0,min(100,value));native.command(["set","volume",String(v)]);volume=v
        if wasMuted != (nativeMuted || volume<=0),VideoSubtitlePreference.readStored() == .autoWhenMuted{
            applySubtitlePreference()
        }
#endif
    }
    func perform(_ c:DesktopCommand){switch c{
        case .recommend:browse(.recommend);case .popular:browse(.popular);case .dynamic:browse(.dynamic);case .favorites:browse(.favorites);case .watchLater:browse(.watchLater);case .history:browse(.history);case .refresh:
            if section == .favorites || section == .watchLater { libraryRefreshTrigger &+= 1 }
            else if section == .history { reloadHistory() }
            else { Task { await refresh() } }
        case .navigateBack:popOrClose()
        case .openFile:openFile()
        case .togglePlayback:togglePlayback();case .backwards:seek(-10);case .forwards:seek(10);case .slower:setSpeed(max(0.5,speed-0.25));case .faster:setSpeed(min(3,speed+0.25));case .comments:
            let shouldShowComments = rightInspector.handleCommentsShortcut(isCurrentlyShowingComments: shelfPanel == .comments)
            setPanel(shouldShowComments ? .comments : nil)
        case .playerFullscreen:togglePlayerFullscreen()
    }}
    func available(_ c:DesktopCommand)->Bool{switch c{case .togglePlayback,.backwards,.forwards,.slower,.faster:ready;case .comments:currentDetail?.aid != nil || current?.aid != nil;case .playerFullscreen:canTogglePlayerFullscreen;case .navigateBack:current != nil || fileTitle != nil;default:true}}

}
struct CommandTarget { weak var model:WindowState?; let canSeek:Bool; let isPlayerFullscreen:Bool }
struct WindowContext: FocusedValueKey { typealias Value = CommandTarget }
extension FocusedValues { var ciliWindow: CommandTarget? { get {self[WindowContext.self]} set {self[WindowContext.self]=newValue} } }
@MainActor private final class CiliDesktopAppDelegate: NSObject, NSApplicationDelegate {
    private static let activeWindows = NSHashTable<WindowState>.weakObjects()
    static func register(_ state: WindowState) {
        activeWindows.add(state)
    }
    func applicationWillTerminate(_ notification: Notification) {
        for state in Self.activeWindows.allObjects {
            state.closeForTermination()
        }
        MacLocalHistory(catalog: DesktopCatalog.shared, defaults: .standard).flushPendingWrites()
    }
}
@main struct CiliDesktop: App {
    @NSApplicationDelegateAdaptor(CiliDesktopAppDelegate.self) private var appDelegate
    @StateObject var shortcuts = Shortcuts()
    @AppStorage(AppAppearanceMode.storageKey) private var appearance = AppAppearanceMode.system
    var body:some Scene {
        WindowGroup("Cilicili") { BrowserWindow().environmentObject(shortcuts).preferredColorScheme(appearance.preferredColorScheme)
            .task {
                BiliFirstPartyZoneLookup.shared.enableAutomaticRuntimeIfNormalUI()
                MacResourceCacheCenter.scheduleInitialLimitCheck()
            } }
          .defaultSize(width:1120,height:730)
          .commands { SidebarCommands(); DesktopCommands(shortcuts:shortcuts) }
        Settings {
            MacSettingsWindow().environmentObject(shortcuts).preferredColorScheme(appearance.preferredColorScheme)
        }
    }
}
struct DesktopCommands: Commands {
    @ObservedObject var shortcuts:Shortcuts
    @FocusedValue(\.ciliWindow) var current
    @ViewBuilder func item(_ c:DesktopCommand)->some View {
        let b = shortcuts.map.values[c] ?? c.initial
        let title=c == .playerFullscreen && current?.isPlayerFullscreen == true ? "退出播放器全屏" : c.title
        Button(title) { current?.model?.perform(c) }
          .keyboardShortcut(KeyEquivalent(Character(b.key)),modifiers: [.command, b.option ? .option : [], b.shift ? .shift : []])
          .disabled(current?.model?.available(c) != true)
    }
    var body:some Commands {
        CommandGroup(after:.newItem) { item(.openFile) }
        CommandMenu("前往") {
            item(.recommend);item(.popular);item(.dynamic)
            Divider()
            item(.favorites);item(.watchLater);item(.history)
            Divider()
            Button("搜索") { current?.model?.requestFocusSearch() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(current?.model == nil)
            item(.refresh)
            item(.navigateBack)
        }
        CommandMenu("播放") { item(.togglePlayback);Divider();item(.backwards);item(.forwards);Divider();item(.slower);item(.faster);Divider();item(.comments);Divider();item(.playerFullscreen)
            // Escape is offered only in player-immersive mode; native window fullscreen
            // retains the OS menu command and its Ctrl-Command-F shortcut.
            Button("退出播放器全屏 (Esc)"){current?.model?.exitPlayerFullscreen()}
                .keyboardShortcut(.escape,modifiers:[])
                .disabled(current?.isPlayerFullscreen != true)
        }
    }
}
struct BrowserWindow: View {
    @StateObject var state=WindowState()
    @AppStorage("mac.feed.density.v1") private var density=1
    @AppStorage(HomeRecommendFeedSourcePreference.storageKey) private var recommendSource:HomeRecommendFeedSourcePreference = .defaultValue
    @AppStorage(CiliDynamicFilterStorage.ads) private var filterAds = true
    @AppStorage(CiliDynamicFilterStorage.goods) private var filterGoods = true
    @AppStorage(CiliDynamicFilterStorage.charging) private var filterCharging = false
    @State private var filterKeywords = CiliKeywordPreferencePolicy.dynamicKeywords()
    @State private var recommendationFilter=VideoRecommendationFilterConfiguration.stored()
    @State private var blockedRecommendationMIDs=VideoRecommendationFilterStorage.blockedMIDs()
    private struct BrowseTaskKey: Hashable {
        let base: String
        let filters: [Bool]
        let keywords: [String]
        let recommendSource:HomeRecommendFeedSourcePreference?
    }
    private var browseTaskKey: BrowseTaskKey {
        let dynamic = state.section == .dynamic
        return .init(base: state.browseFilterKey,
            filters: dynamic ? [filterAds, filterGoods, filterCharging] : [],
            keywords: dynamic ? filterKeywords : [],
            recommendSource:state.section == .recommend ? recommendSource:nil)
    }
    @State private var didConsumeStartBVID=false
    @State private var dynamicScrollAnchor:String?
    @State private var browseScrollAnchors: [WindowState.Section: String] = [:]
    @State private var isSearchPresented = false
    @State private var isDropTargeted = false
    @State private var dynamicCommentSubject: MacDynamicCommentSubject?
    @State private var detailTab: MacPlayerDetailTab = .overview
    @State private var isDescriptionExpanded = false
    @State private var isDiagnosticsSheetPresented = false
    @StateObject private var playerChrome = MacPlayerChromeVisibility()
    @AppStorage(PlayerBottomProgressBarMode.storageKey) private var bottomProgressBarMode=PlayerBottomProgressBarMode.readStored()
    @AppStorage("cc.bili.playback.showsFirstFrameTimingHUD.v1") private var showsFirstFrameTimingHUD = false
    @State private var idleBottomDragging=false
    @State private var idleBottomScope:PlayerSeekUndoScope?
    @State private var playerControlsHovered = false
    @State private var playerTopControlsHovered = false
    @State private var playerMorePopover = false
    @State private var speedPopover = false
    @State private var manualMenu=false
    @State private var choices:[MacRenditionKey]=[]
    @State private var playerShelf: VideoDetailFullscreenShelfSection?
    @State private var volumePopover = false
    @State private var subtitlePopover=false
    @AppStorage(VideoSubtitlePreference.storageKey) private var subtitlePreference=VideoSubtitlePreference.readStored()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Environment(\.colorScheme) private var windowColorScheme
    private var isShowingDetail: Bool { state.current != nil || state.fileTitle != nil }
    private var resolvedWindowTitle: String {
        if isShowingDetail {
            return state.currentDetail?.title?.trimmedNil ?? state.current?.title ?? state.fileTitle ?? "Cilicili"
        }
        return state.section.rawValue
    }
    var body:some View{
        NavigationSplitView(columnVisibility:state.playerColumnVisibility){
            List(selection:Binding(get:{Optional(state.section)},set:{if let value=$0{state.browse(value)}})){
                Section("浏览") {ForEach(WindowState.Section.browseSidebarSections){item in Label(item.rawValue,systemImage:item.icon).tag(item)}}
                Section("资料库") {ForEach(WindowState.Section.librarySidebarSections){item in Label(item.rawValue,systemImage:item.icon).tag(item)}}
            }.listStyle(.sidebar).navigationTitle("Cilicili")
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    MacSidebarAccountFooter()
                }
                .navigationSplitViewColumnWidth(min:168,ideal:210,max:260)
        } detail:{
            ZStack {
                browseRoot
                    .opacity(isShowingDetail ? 0 : 1)
                    .allowsHitTesting(!isShowingDetail)
                    .accessibilityHidden(isShowingDetail)
                if isShowingDetail {
                    detail
                        .background(Color(nsColor: .windowBackgroundColor))
                }
            }
            .navigationTitle(isShowingDetail ? "" : resolvedWindowTitle)
        }
        .frame(minWidth:740,minHeight:490)
        .searchable(text:$state.searchText,isPresented:$isSearchPresented,placement:.toolbar,prompt:"搜索视频")
        .onSubmit(of:.search){state.submitSearch()}
        .onChange(of: state.focusSearchRequestID) { _, _ in
            isSearchPresented = true
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDroppedVideoProviders(providers)
        }
        .overlay {
            if isDropTargeted {
                ZStack {
                    Color.accentColor.opacity(0.08)
                    Label("松开以播放本地视频", systemImage: "film.stack")
                        .font(.title3.weight(.semibold))
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay { Capsule().strokeBorder(Color.accentColor.opacity(0.45), lineWidth: 1.5) }
                }
                .allowsHitTesting(false)
            }
        }
        .environment(\.openURL,OpenURLAction{url in state.openPlaybackURL(url) ? .handled:.systemAction})
        .alert("无法打开视频", isPresented: Binding(get: { state.searchResolveIssue != nil },
            set: { if !$0 { state.searchResolveIssue = nil } })) {
            Button("好", role: .cancel) { state.searchResolveIssue = nil }
        } message: { Text(state.searchResolveIssue ?? "") }
        .focusedSceneValue(\.ciliWindow,CommandTarget(model:state,canSeek:state.ready,isPlayerFullscreen:state.isPlayerFullscreen))
        .task(id:browseTaskKey){await state.loadBrowseForCurrentSelection()}
        .onReceive(NotificationCenter.default.publisher(for: .macContentFiltersDidChange)) { _ in
            let next = CiliKeywordPreferencePolicy.dynamicKeywords()
            if filterKeywords != next { filterKeywords = next }
            let configuration=VideoRecommendationFilterConfiguration.stored()
            let mids=VideoRecommendationFilterStorage.blockedMIDs()
            if recommendationFilter != configuration || blockedRecommendationMIDs != mids {
                recommendationFilter=configuration;blockedRecommendationMIDs=mids
                state.reapplyContentFilters()
            }
        }
        .onAppear{
            guard !didConsumeStartBVID else{return}
            let args=ProcessInfo.processInfo.arguments
            if let i=args.firstIndex(of:"--start-bvid"),i+1<args.count{
                let raw=args[i+1]
                if let bvid=BiliVideoID.extractBVID(from:raw){
                    didConsumeStartBVID=true
                    state.open(Movie(bvid:bvid,title:bvid,pic:nil,owner:nil))
                }
            }
        }
        .task(id:state.ready){while state.ready && !Task.isCancelled{state.readControls(includeDiagnostics:isDiagnosticsSheetPresented);try? await Task.sleep(for:.milliseconds(250))}}
        .sheet(item: $dynamicCommentSubject) { subject in
            MacDynamicCommentsSheet(subject: subject, catalog: state.catalog)
        }
        .onChange(of:state.browseAccountEpoch){_,_ in dynamicScrollAnchor=nil; dynamicCommentSubject=nil}
        .onChange(of:state.detailInteractionEpoch){_,_ in dynamicCommentSubject=nil}
        .onChange(of:state.section){_, section in if section != .dynamic { dynamicCommentSubject=nil }}
        .onReceive(DesktopCatalog.shared.account.$accountConfigurationVersion.dropFirst()){_ in
            Task{@MainActor in
                if state.accountDidChange(),state.section != .dynamic{await state.refresh()}
            }
        }.onDisappear{state.close()}
    }
    private func handleDroppedVideoProviders(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            let resolvedURL: URL? = {
                if let data = item as? Data {
                    return URL(dataRepresentation: data, relativeTo: nil)
                }
                if let url = item as? URL { return url }
                if let text = item as? String { return URL(string: text) }
                return nil
            }()
            guard let url = resolvedURL else { return }
            Task { @MainActor in
                _ = state.openLocalFile(url: url)
            }
        }
        return true
    }
    @ViewBuilder private var browseRoot: some View {
        if state.section == .favorites || state.section == .watchLater {
            MacAccountLibraryPane(
                destination: state.section == .favorites ? .favorites : .watchLater,
                state: state, refreshTrigger: state.libraryRefreshTrigger
            )
            .toolbar {
                if !isShowingDetail {
                    ToolbarItemGroup(placement: .primaryAction) {
                        MacFeedDensityMenu(density: $density)
                        MacRefreshButton(isRefreshing: false) { state.libraryRefreshTrigger &+= 1 }
                    }
                }
            }
        } else {
            browse
        }
    }
    var browse:some View {
        let preloadGeneration=state.visibleFeedGeneration
        return VStack(spacing:0) {
        if !isShowingDetail {
            if state.section == .recommend {
                MacFeedHeader(page:.recommend,typography:.system,density:$density,isRefreshing:state.loading){Task{await state.refresh()}}
            } else if state.section == .popular {
                MacFeedHeader(page:.popular,typography:.system,density:$density,isRefreshing:state.loading){Task{await state.refresh()}}
            } else if state.section == .dynamic {
                MacFeedHeader(page:.dynamic,typography:.system,isRefreshing:state.loading){Task{await state.refresh()}}
            }
        }
        if state.section == .dynamic {
            MacDynamicCreatorRail(directory:state.followingDirectory,selected:state.dynamicHostMID,
                accountEpoch:state.browseAccountEpoch,catalog:state.catalog) { mid in
                guard mid != state.dynamicHostMID else { return }
                dynamicScrollAnchor=nil;state.chooseDynamicCreator(mid)
            }
            Divider()
        }
        if state.section == .dynamic {
            GeometryReader { proxy in
                let metrics = MacDynamicFeedLayoutPolicy.resolve(containerWidth: proxy.size.width)
                let dynamicColumns = Array(repeating: GridItem(.flexible(minimum: 1), spacing: MacDynamicFeedLayoutPolicy.columnSpacing, alignment: .top), count: metrics.columns)
                ScrollView {
                    VStack(alignment:.leading,spacing:18){
                        if state.loading && state.dynamicItems.isEmpty{ProgressView().frame(maxWidth:.infinity).padding(28)}
                        if let error=state.listIssue {VStack(alignment:.leading,spacing:8){Text(error).font(.callout).foregroundStyle(.secondary);Button("重试"){Task{await state.refresh()}}.modifier(DesktopGlassControls())}}
                        LazyVGrid(columns:dynamicColumns,alignment:.leading,spacing:MacDynamicFeedLayoutPolicy.columnSpacing){
                            ForEach(state.dynamicItems){item in
                                let preloadMovie: Movie? = (item.archive?.asVideoItem(author:item.author) ?? item.original?.archive?.asVideoItem(author:item.original?.author)).map(Movie.init)
                                MacDynamicFeedCard(item:item,state:state,onOpenVideo:{movie in
                                    #if DEBUG
                                    if MacDynamicRailFixture.enabled { return }
                                    #endif
                                    state.open(movie,userTap:true)
                                }, onOpenComments: { target in
                                    dynamicCommentSubject = .init(item: item, target: target,
                                        auth: state.catalog.snapshot(.interaction))
                                },onPressVideo:{movie in
                                    guard state.visibleFeedGeneration==preloadGeneration else{return}
                                    #if DEBUG
                                    if MacDynamicRailFixture.enabled { return }
                                    #endif
                                    state.prepareCardStartup(movie,intent:.pressedCandidate)
                                })
                                .onHover { hovering in
                                    guard state.visibleFeedGeneration==preloadGeneration else{return}
                                    #if DEBUG
                                    if MacDynamicRailFixture.enabled { return }
                                    #endif
                                    guard let preloadMovie else{return}
                                    if hovering { state.prepareCardStartup(preloadMovie,intent:.visibleCandidate) }
                                    else { state.endCardStartupHover(preloadMovie) }
                                }
                                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("mac.dynamic.viewport")) } action: { _, frame in
                                    #if DEBUG
                                    if MacDynamicRailFixture.enabled { return }
                                    #endif
                                    guard let preloadMovie else{return}
                                    state.updateVisibleFeedCard(preloadMovie,frame:frame,viewportHeight:proxy.size.height,generation:preloadGeneration)
                                }
                                .onDisappear {
                                    if let bvid=preloadMovie?.bvid {
                                        state.removeVisibleFeedCard(bvid:bvid,generation:preloadGeneration)
                                    }
                                }
                            }
                        }.scrollTargetLayout(isEnabled:true)
                        if state.canLoadMore{
                            Button{Task{await state.refresh(append:true)}}label:{if state.loading{ProgressView().controlSize(.small)}else{Text("加载更多")}}.modifier(DesktopGlassControls()).disabled(state.loading).frame(maxWidth:.infinity)
                        }
                    }
                    .frame(width:metrics.contentWidth,alignment:.leading)
                    .padding(.vertical,20)
                    .frame(maxWidth:.infinity,alignment:.center)
                }
                .coordinateSpace(name: "mac.dynamic.viewport")
                .onScrollGeometryChange(for: Double.self) { $0.contentOffset.y } action: { _, nextY in
                    state.noteFeedScrollOffset(nextY,generation:preloadGeneration)
                }
                .modifier(MacDynamicScrollAnchor(enabled:true, anchor:$dynamicScrollAnchor))
            }
        } else {
        GeometryReader { feedProxy in
        ScrollView {
            VStack(alignment:.leading,spacing:18){
                if state.section == .search || state.section == .history {
                    HStack(alignment:.firstTextBaseline){
                        VStack(alignment:.leading,spacing:4){Text(state.section.rawValue).font(.largeTitle.bold());if state.section == .search && !state.submittedSearch.isEmpty{Text(state.submittedSearch).font(.subheadline).foregroundStyle(.secondary)}}
                        Spacer()
                        if state.section == .search, !state.submittedSearch.isEmpty {
                            MacRefreshButton(isRefreshing: state.loading) { Task { await state.refresh() } }
                        }
                    }
                }
                if state.section == .search && state.submittedSearch.isEmpty{ContentUnavailableView("输入关键词或视频链接",systemImage:"magnifyingglass",description:Text("在窗口上方的搜索框搜索。"))}
                else if state.section == .history && state.history.isEmpty{ContentUnavailableView("暂无本机观看历史",systemImage:"clock")}
                if state.loading && state.listing.isEmpty{ProgressView().frame(maxWidth:.infinity).padding(28)}
                if let error=state.listIssue {VStack(alignment:.leading,spacing:8){Text(error).font(.callout).foregroundStyle(.secondary);Button("重试"){Task{await state.refresh()}}.modifier(DesktopGlassControls())}}
                let minimum:[CGFloat]=[290,230,180]
                LazyVGrid(columns:[GridItem(.adaptive(minimum:minimum[max(0,min(density,2))]),spacing:18,alignment:.top)],alignment:.leading,spacing:24){
                    if state.section == .history {
                        ForEach(state.history){entry in
                            historyCardButton(for: entry)
                        }
                    } else {
                        ForEach(state.listing){m in
                            feedCardButton(for: m, preloadGeneration: preloadGeneration, viewportHeight: feedProxy.size.height)
                        }
                    }
                }.scrollTargetLayout(isEnabled: true)
                if state.canLoadMore && state.section.isFeed{
                    Button{Task{await state.refresh(append:true)}}label:{if state.loading{ProgressView().controlSize(.small)}else{Text("加载更多")}}.modifier(DesktopGlassControls()).disabled(state.loading).frame(maxWidth:.infinity)
                }
            }.frame(maxWidth:SharedFeedHeaderLayout.maxWidth,alignment:.leading).padding(24).frame(maxWidth:.infinity,alignment:.center)
        }
        .scrollPosition(id: Binding(
            get: { browseScrollAnchors[state.section] },
            set: { browseScrollAnchors[state.section] = $0 }
        ))
        .coordinateSpace(name: "mac.feed.viewport")
        .onScrollGeometryChange(for: Double.self) { $0.contentOffset.y } action: { _, nextY in
            if state.section == .recommend || state.section == .popular {
                state.noteFeedScrollOffset(nextY,generation:preloadGeneration)
            }
        }
        }
        }
        }.toolbar{
            if !isShowingDetail, (state.section == .search || state.section == .history) {
                ToolbarItem { MacFeedDensityMenu(density: $density) }
            }
        }
    }
    private func historyCardButton(for entry: MacHistoryEntry) -> some View {
        let m = entry.movie
        let totalDuration = entry.duration ?? m.duration.map(Double.init)
        let progress: Double? = {
            guard let total = totalDuration, total > 0, let elapsed = entry.elapsed, elapsed > 0 else { return nil }
            return min(max(elapsed / total, 0), 1)
        }()
        return Button {
            state.open(m, preferredCID: entry.cid, resume: true, userTap: false)
        } label: {
            DesktopFeedCard(movie: m, playbackProgress: progress)
        }
        .buttonStyle(.plain)
        .macVideoCardContextMenu(movie: m, state: state, allowsBlockUP: false)
        .accessibilityLabel(m.title + "，" + (m.owner?.name ?? ""))
        .id(m.id)
    }
    private func feedCardButton(for m: Movie, preloadGeneration: UUID, viewportHeight: CGFloat) -> some View {
        Button {
            state.open(m, resume: false, userTap: true)
        } label: {
            DesktopFeedCard(movie: m)
        }
        .buttonStyle(MacStartupIntentButtonStyle {
            if state.visibleFeedGeneration == preloadGeneration {
                state.prepareCardStartup(m, intent: .pressedCandidate)
            }
        })
        .macVideoCardContextMenu(movie: m, state: state, allowsBlockUP: state.section == .recommend)
        .onHover { hovering in
            if state.visibleFeedGeneration == preloadGeneration {
                if hovering { state.prepareCardStartup(m, intent: .visibleCandidate) }
                else { state.endCardStartupHover(m) }
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("mac.feed.viewport")) } action: { _, frame in
            if state.section == .recommend || state.section == .popular {
                state.updateVisibleFeedCard(m, frame: frame, viewportHeight: viewportHeight, generation: preloadGeneration)
            }
        }
        .onDisappear {
            if state.section == .recommend || state.section == .popular {
                state.removeVisibleFeedCard(bvid: m.bvid, generation: preloadGeneration)
            }
        }
        .accessibilityLabel(m.title + "，" + (m.owner?.name ?? ""))
        .id(m.id)
    }
    private var playerShelfAvailability: [VideoDetailFullscreenShelfSection] {
#if canImport(Libmpv)
        desktopShelfSections
#else
        []
#endif
    }
    private var presentedPlayerShelf: VideoDetailFullscreenShelfSection? {
        playerShelf.flatMap { playerShelfAvailability.contains($0) ? $0 : nil }
    }
    private var pinsPlayerChrome: Bool {
        !state.ready || state.playbackPaused || state.isScrubbingOrPreviewing
            || playerControlsHovered || playerTopControlsHovered || playerMorePopover
            || manualMenu || speedPopover || volumePopover || subtitlePopover || presentedPlayerShelf != nil || voiceOverEnabled
    }

    private func playerPane(fullscreen: Bool) -> some View {
        GeometryReader { proxy in
            let radius = fullscreen ? 0 : MacPlayerChromeMetrics.cornerRadius
            let metrics = PlayerNativeControlMetrics.adaptiveDesktop(for: proxy.size, isFullscreen: fullscreen)
            let blockingError = !state.ready && !state.loadingPlayback && state.playbackIssue != nil
            let activeControlsVisible=playerChrome.isVisible || pinsPlayerChrome
            let showsIdleBottom=state.ready && bottomProgressBarMode.showsIdleHairline(
                isFullscreen:fullscreen,isControlsContainerVisible:activeControlsVisible,
                isLive:false,isAudioOnly:false,isScreenLocked:false,isCollapsedChrome:false,
                isLayoutTransitioning:false,isPictureInPicture:false,hasDuration:state.hasPlayableDuration)
            let gestureOverlayBlocked = blockingError || state.loadingPlayback || state.isScrubbingOrPreviewing
                || manualMenu || speedPopover || volumePopover || subtitlePopover || presentedPlayerShelf != nil || playerMorePopover
            // Hover is not a hard interruption after a native picture press.
            // Initial admission still hit-tests the actual native surface.
            ZStack(alignment: .bottom) {
                // One persistent black canvas, one centered native host. The controller
                // floats over its picture instead of reserving a white external row.
                ZStack {
                    Color.black
#if canImport(Libmpv)
                    MacNativePlayerView(model: state, overlayBlocked: gestureOverlayBlocked,
                        onPointerActivity: { playerChrome.activity() })
                        .aspectRatio(state.currentDetail?.dimension?.aspectRatio ?? 16/9, contentMode: .fit)
                        .overlay {
                            if state.subtitleContextIsCurrent{
                                SharedVideoSubtitleCueOverlay(cueState:state.subtitleStore.cueState,
                                    controlsVisible:playerChrome.isVisible || pinsPlayerChrome,
                                    isFullscreen:fullscreen,extraControlsClearance:presentedPlayerShelf != nil ? 104:0)
                            }
                        }
#else
                    VideoPlayer(player: state.player)
                        .aspectRatio(state.currentDetail?.dimension?.aspectRatio ?? 16/9, contentMode: .fit)
#endif
                    if state.loadingPlayback && !state.ready {
                        PlayerInlineLoadingIndicator(message: "正在打开视频")
                            .accessibilityLabel("正在打开视频")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .allowsHitTesting(false)
                    } else if blockingError {
                        playbackError
                            .foregroundStyle(.white).environment(\.colorScheme, .dark)
                            .padding(12).frame(maxWidth: min(max(proxy.size.width - 24, 0), 400))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
#if canImport(Libmpv)
                if state.speedBoostPhase != .idle {
                    Button {
                        if state.speedBoostPhase == .locked { state.unlockSpeedBoost() }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: state.speedBoostPhase == .locked || state.isSpeedBoostLockHighlighted ? "lock.fill" : "forward.fill")
                                .font(.caption.weight(.semibold))
                            Text(PlayerSpeedBoostPolicy.formattedRateTitle(state.speedBoostRate))
                                .font(.caption.monospacedDigit().weight(.semibold))
                            if state.speedBoostPhase == .boosting {
                                Text(state.isSpeedBoostLockHighlighted ? "松开锁定" : "左右调速 · 上下锁定")
                                    .font(.caption2).foregroundStyle(.white.opacity(0.85))
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white)
                    .background(Capsule().fill(.black.opacity(state.isSpeedBoostLockHighlighted ? 0.78 : 0.62)))
                    .overlay(Capsule().strokeBorder(.white.opacity(0.22), lineWidth: 0.75))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(.top, fullscreen ? 18 : 12)
                    .allowsHitTesting(state.speedBoostPhase == .locked)
                    .accessibilityLabel(state.speedBoostPhase == .locked ? "已锁定倍速 \(PlayerSpeedBoostPolicy.formattedRateTitle(state.speedBoostRate))，点击恢复" : "倍速播放 \(PlayerSpeedBoostPolicy.formattedRateTitle(state.speedBoostRate))")
                    .environment(\.colorScheme, .dark)
                }
                if blockingError {
                    // A short/narrow player must never put its disabled transport
                    // over the error text or the actual Retry hit target.
                    if fullscreen {
                        MacPlayerGlassIcon(symbol: "arrow.down.right.and.arrow.up.left", title: "退出播放器全屏") {
                            state.exitPlayerFullscreen()
                        }.environment(\.colorScheme, .dark)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                            .padding(8)
                    }
                } else if activeControlsVisible && !idleBottomDragging {
                    transportRow(metrics: metrics)
                        .frame(maxWidth: metrics.maxTransportChromeWidth ?? .infinity)
                        .padding(.horizontal, min(metrics.horizontalEdgeInset, fullscreen ? 32 : 20))
                        .padding(.top, 10).padding(.bottom, fullscreen ? 12 : 6)
                        .frame(maxWidth: .infinity)
                        .background {
                            LinearGradient(
                                stops: (fullscreen && presentedPlayerShelf != nil)
                                    ? [
                                        .init(color: .clear, location: 0),
                                        .init(color: .black.opacity(0.32), location: 0.28),
                                        .init(color: .black.opacity(0.68), location: 0.62),
                                        .init(color: .black.opacity(0.86), location: 1),
                                    ]
                                    : [
                                        .init(color: .clear, location: 0),
                                        .init(color: .black.opacity(0.72), location: 1),
                                    ],
                                startPoint: .top, endPoint: .bottom)
                                .allowsHitTesting(false)
                        }
                        .environment(\.colorScheme, .dark)
                        .onHover { hovered in
                            playerControlsHovered = hovered
                            if hovered { playerChrome.activity() }
                        }
                        .transition(.opacity)
                    // Use the same iPad row with real Mac navigation and
                    // diagnostics actions; omit unsupported casting/PiP.
                    if state.speedBoostPhase == .idle, proxy.size.height >= metrics.controlHeight + 100 {
                        playerTopBar(fullscreen:fullscreen,metrics:metrics)
                            .padding(.horizontal,min(metrics.horizontalEdgeInset,fullscreen ? 32 : 20))
                            .padding(.top,fullscreen ? 16 : 10)
                            .environment(\.colorScheme,.dark)
                            .onHover { hovered in
                                playerTopControlsHovered=hovered
                                if hovered { playerChrome.activity() }
                            }
                            .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.top)
                            .transition(.opacity)
                    }
                } else if idleBottomDragging || showsIdleBottom {
                    idleBottomProgressBar(fullscreen:fullscreen)
                }
                if showsFirstFrameTimingHUD, (state.current != nil || state.fileTitle != nil), !blockingError {
                    let showingTopBar = activeControlsVisible && !idleBottomDragging
                        && state.speedBoostPhase == .idle && proxy.size.height >= metrics.controlHeight + 100
                    MacFirstFrameTimingPill(state: state) {
                        isDiagnosticsSheetPresented = true
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(.trailing, min(metrics.horizontalEdgeInset, fullscreen ? 32 : 20))
                    .padding(.top, showingTopBar
                        ? (fullscreen ? 16 : 10) + metrics.controlHeight + 8
                        : (fullscreen ? 16 : 10))
                    .environment(\.colorScheme, .dark)
                    .zIndex(7)
                }
                if !blockingError && state.ready {
                    let showingTransport = activeControlsVisible && !idleBottomDragging
                    let trackInset = showingTransport ? min(metrics.horizontalEdgeInset, fullscreen ? 32 : 20) : 0
                    let previewBottom: CGFloat = {
                        if showingTransport {
                            if presentedPlayerShelf != nil { return fullscreen ? 196 : 178 }
                            return fullscreen ? 94 : 80
                        }
                        return fullscreen ? 34 : 24
                    }()
                    MacSeekPreviewOverlay(
                        store: state.videoShotPreview,
                        chapterTimeline: state.chapterTimeline,
                        isFullscreen: fullscreen,
                        containerWidth: proxy.size.width,
                        trackHorizontalInset: trackInset,
                        bottomClearance: previewBottom
                    )
                    .zIndex(6)
                }
#else
                MacPlayerGlassIcon(symbol: state.isPlayerFullscreen ? "arrow.down.right.and.arrow.up.left" :
                    "arrow.up.left.and.arrow.down.right", title: state.isPlayerFullscreen ? "退出播放器全屏" : "播放器全屏") {
                    state.togglePlayerFullscreen()
                }
                .environment(\.colorScheme, .dark)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(12)
#endif
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .environment(\.playerChapterStops,state.chapterTimeline?.stops ?? [])
            .clipShape(RoundedRectangle(cornerRadius: radius))
            .onContinuousHover { phase in
                if case .active = phase { playerChrome.activity() }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: playerChrome.isVisible)
            .onChange(of: pinsPlayerChrome, initial: true) { _, pinned in
                playerChrome.setPinned(pinned)
            }
            .onChange(of: playerShelfAvailability) { _, available in
                if let playerShelf, !available.contains(playerShelf) { self.playerShelf = nil }
            }
            .onChange(of: fullscreen) { _, _ in
                playerShelf = nil
                state.videoShotPreview.endHover()
                playerChrome.activity()
            }
            .onChange(of: activeControlsVisible) { _, _ in
                state.videoShotPreview.endHover()
            }
            .onChange(of: state.ready) { _, isReady in
                if !isReady {
                    state.videoShotPreview.endHover()
                    state.videoShotPreview.endScrub()
                }
            }
            .onChange(of:subtitlePreference){_,_ in state.subtitlePreferenceDidChange()}
            .onAppear { playerChrome.activity(); playerChrome.setPinned(pinsPlayerChrome) }
            .onDisappear {
                playerControlsHovered = false; playerTopControlsHovered = false; playerMorePopover = false; manualMenu=false; choices=[]; speedPopover = false; volumePopover = false; playerShelf = nil
                state.videoShotPreview.endHover()
                state.videoShotPreview.endScrub()
                playerChrome.reset()
            }
        }
    }

#if canImport(Libmpv)
    private func playerTopBar(fullscreen:Bool,metrics:PlayerNativeControlMetrics)->some View {
        let diameter = PlayerFullscreenChromeMetricsPolicy.topBarControlHeight(metrics: metrics, isFullscreen: fullscreen)
        let iconSize = PlayerFullscreenChromeMetricsPolicy.topBarIconSize(
            diameter: diameter, metrics: metrics, usesIndependentGlass: fullscreen)
        let hitInset=max((44-diameter)/2,0)
        let title=state.currentDetail?.title ?? state.current?.title ?? state.fileTitle ?? ""
        return PlayerNativeTopBar(title:title,metrics:metrics) {
            Button {
                if fullscreen { state.exitPlayerFullscreen() } else { state.popOrClose() }
            } label: {
                PlayerNativeNavigationGlyph(symbol:"chevron.backward",diameter:diameter,iconSize:iconSize,horizontalOffset:-0.5)
            }.buttonStyle(.plain).biliPlayerClearGlass(interactive:true,in:Circle())
                .biliPlayerExpandedHitTarget(horizontal:hitInset,vertical:hitInset)
                .accessibilityLabel(fullscreen ? "退出播放器全屏":"返回")
                .accessibilityIdentifier("ui.mac.player.topBack")
        } trailing: {
            PlayerNativeGlassIconButton(systemName:"ellipsis",accessibilityLabel:"更多播放器选项",
                accessibilityIdentifier:"ui.mac.player.more",metrics:metrics.sized(controlHeight:diameter,iconSize:iconSize)) {
                manualMenu=false;speedPopover=false;volumePopover=false
                playerMorePopover.toggle();playerChrome.activity()
            }.popover(isPresented:$playerMorePopover,arrowEdge:.top) {
                ScrollView {
                    VStack(alignment:.leading,spacing:10) {
                        MacFirstFrameTimingMenuHeader(state: state, showsHUD: $showsFirstFrameTimingHUD)
                        Divider()
                        Text("网络诊断").font(.headline)
                        MacDiagnosticsPane(state: state, clock: state.playbackClock)
                    }.padding(12)
                }.frame(width:330,height:400).environment(\.colorScheme,windowColorScheme)
            }
        }
    }
    private func updateSeekPreview(_ progress: Double, isStart: Bool) {
        if isStart {
            state.videoShotPreview.beginScrub(
                bvid: state.current?.bvid, cid: state.currentCID, progress: progress,
                duration: state.duration, catalog: state.catalog)
        } else {
            state.videoShotPreview.updateScrub(
                bvid: state.current?.bvid, cid: state.currentCID, progress: progress,
                duration: state.duration, catalog: state.catalog)
        }
    }
    private func updateHoverPreview(_ progress: Double?, isCurrent: Bool) {
        guard isCurrent else { state.videoShotPreview.endHover(); return }
        if let progress {
            state.videoShotPreview.updateHover(
                bvid: state.current?.bvid, cid: state.currentCID, progress: progress,
                duration: state.duration, catalog: state.catalog)
        } else {
            state.videoShotPreview.endHover()
        }
    }
    private func idleBottomProgressBar(fullscreen:Bool) -> some View {
        let mediaID=state.generation
        let owns={state.generation==mediaID && state.ready}
        return PlayerBottomEdgeIdleProgressBar(clock:state.playbackClock,canSeek:state.ready && state.hasPlayableDuration,
            isFullscreen:fullscreen,onScrubStart:{progress in
                guard owns(),let scope=state.seekUndoScope else{return}
                idleBottomScope=scope
                state.seekUndo.begin(time:state.position,scope:scope)
                state.editingSeek=true
                state.sliderValue=progress*state.duration
                updateSeekPreview(progress, isStart: true)
            },onScrubChanged:{progress in
                guard owns(),state.editingSeek,let scope=idleBottomScope,scope==state.seekUndoScope else{return}
                state.sliderValue=progress*state.duration
                updateSeekPreview(progress, isStart: false)
            },onScrubEnded:{progress in
                state.videoShotPreview.endScrub()
                guard owns(),state.editingSeek else{idleBottomScope=nil;return}
                state.editingSeek=false
                guard let scope=idleBottomScope,scope==state.seekUndoScope else{
                    idleBottomScope=nil;state.seekUndo.cancel();return
                }
                idleBottomScope=nil
                state.seekUndo.commit(progress:progress,duration:state.duration,scope:scope)
                state.seekAbsolute(progress*state.duration)
                playerChrome.activity()
            },onScrubCancelled:{
                state.videoShotPreview.endScrub()
                guard state.generation==mediaID else{return}
                idleBottomScope=nil
                state.editingSeek=false
                state.seekUndo.cancel()
            },onDraggingChanged:{dragging in
                guard state.generation==mediaID else{return}
                idleBottomDragging=dragging
            },onHoverProgressChanged:{progress in
                updateHoverPreview(progress, isCurrent: owns())
            })
            .environment(\.playerProtectsLandscapeBottomProgress,true)
            .environment(\.colorScheme,.dark)
            .onDisappear{idleBottomScope=nil;idleBottomDragging=false;state.videoShotPreview.endHover()}
    }
    private func transportRow(metrics:PlayerNativeControlMetrics) -> some View {
        let attempt = state.generation
        let isCurrent = { state.generation == attempt && state.ready }
        let sections = desktopShelfSections
        return MacObservedClockView(clock: state.playbackClock) { clock in
        PlayerNativePlaybackControls(clock: clock, seekUndo: state.seekUndo, metrics: metrics, layout: .standard,
            allowsPlay: state.ready, canSeek: state.ready && state.hasPlayableDuration, isPlaying: state.ready && !state.playbackPaused,
            isDanmakuEnabled: false, showsDanmakuButton: false, canToggleFullscreen: true,
            isFullscreenActive: state.isPlayerFullscreen,
            controlsLeadingAccessory: sections.isEmpty ? nil : AnyView(
                PlayerNativeShelfTabs(availableSections: sections, selection: presentedPlayerShelf,
                    chapterTitle: state.chapterTimeline?.current(at:clock.position)?.title,
                    showsCards: presentedPlayerShelf != nil, onSelect: { selection in
                        speedPopover = false; volumePopover = false; playerMorePopover = false
                        if !state.isPlayerFullscreen && (selection == .chapters || selection == .episodes) {
                            playerShelf = nil
                            let targetPanel: MacRightInspectorPanel = selection == .chapters ? .chapters : .episodes
                            let hasChapters = state.chapterTimeline?.chapters.isEmpty == false
                            let hasEpisodes = hasMacEpisodesForInspector
                            let update = {
                                state.rightInspector.toggle(targetPanel, hasChapters: hasChapters, hasEpisodes: hasEpisodes)
                                if state.rightInspector.activePanel != .comments { detailTab = .comments }
                            }
                            if reduceMotion { update() } else { withAnimation(.easeInOut(duration: 0.18), update) }
                            playerChrome.activity()
                            return
                        }
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                            playerShelf = playerShelf == selection ? nil : selection
                        }; playerChrome.activity()
                    }, onClose: { withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) { playerShelf = nil } })
            ),
            controlsAccessory: AnyView(HStack(spacing: metrics.controlSpacing) {
                if state.subtitleContextIsCurrent{
                    MacSubtitleSelector(store:state.subtitleStore,metrics:metrics,isPresented:$subtitlePopover,
                        onOpen:{manualMenu=false;speedPopover=false;volumePopover=false;playerMorePopover=false},
                        onSelect:{ state.selectSubtitle(lan:$0) })
                }
                if let current = state.currentManualChoice {
                    PlayerNativeSelectorPill(metrics:metrics) {
                        Button {
                            choices=state.manualChoices(); manualMenu=true; speedPopover=false; volumePopover=false;playerMorePopover=false
                        } label: {
                            Text(BiliVideoQuality.compactTitle(for:current.quality,fallback:BiliVideoQuality.title(for:current.quality)))
                                .font(.system(size:PlayerNativeSelectorPresentation.fontSize(iconSize:metrics.iconSize),weight:.semibold))
                                .foregroundStyle(.white).padding(.horizontal,metrics.qualityHorizontalPadding)
                                .frame(minWidth:metrics.controlHeight,minHeight:metrics.controlHeight)
                        }.buttonStyle(.plain)
                    }.accessibilityLabel("清晰度与编码").accessibilityIdentifier("ui.mac.player.rendition")
                    .disabled(!state.ready || state.manualSwitchPending)
                    .popover(isPresented:$manualMenu,arrowEdge:.bottom) {
                        ScrollView { VStack(alignment:.leading,spacing:5) {
                            ForEach(choices) { choice in
                                Button { state.selectManual(choice); manualMenu=false } label: {
                                    HStack { Text(choice.title);Spacer();if choice==current { Image(systemName:"checkmark") } }
                                }.accessibilityIdentifier("ui.mac.player.rendition."+choice.testIdentifier)
                            }
                        }.padding(10) }.frame(width:310,height:min(310,max(52,CGFloat(choices.count)*34+20)))
                        .environment(\.colorScheme,windowColorScheme)
                    }
                }
                PlayerNativeSelectorPill(metrics:metrics) {
                    Button {
                        volumePopover=false;manualMenu=false;playerMorePopover=false;speedPopover.toggle()
                    } label: {
                        Text(PlayerNativeSelectorPresentation.speedTitle(rate:state.speed))
                            .font(.system(size:PlayerNativeSelectorPresentation.fontSize(iconSize:metrics.iconSize),weight:.semibold).monospacedDigit())
                            .foregroundStyle(.white).padding(.horizontal,metrics.qualityHorizontalPadding)
                            .frame(minWidth:metrics.controlHeight,minHeight:metrics.controlHeight)
                    }.buttonStyle(.plain)
                }
                    .accessibilityLabel("播放倍速").help("播放倍速").disabled(!state.ready)
                    .help("在画面按住 0.2 秒临时倍速；左右调速，上下锁定，松开恢复")
                    .popover(isPresented: $speedPopover, arrowEdge: .bottom) {
                        let rates = Array(Set([0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 2.5, 3.0, state.speed])).sorted()
                        Picker("播放倍速", selection: Binding(get: { state.speed }, set: { state.setSpeed($0); speedPopover = false })) {
                            ForEach(rates, id: \.self) { rate in Text(String(format: "%g×", rate)).tag(rate) }
                        }.pickerStyle(.radioGroup).labelsHidden()
                            .padding(12).environment(\.colorScheme, windowColorScheme)
                    }
                PlayerNativeGlassIconButton(systemName:state.volume == 0 ? "speaker.slash" : "speaker.wave.2",
                    accessibilityLabel:"播放器音量",metrics:metrics) {
                    speedPopover=false;manualMenu=false;playerMorePopover=false;volumePopover.toggle()
                }.help("播放器音量").disabled(!state.ready)
                    .popover(isPresented: $volumePopover, arrowEdge: .bottom) {
                        HStack(spacing: 10) {
                            Image(systemName: "speaker.fill")
                            Slider(value: Binding(get: { state.volume }, set: { state.setVolume($0) }), in: 0...100)
                                .accessibilityLabel("播放器音量")
                            Text("\(Int(state.volume))%").font(.caption.monospacedDigit()).frame(width: 40)
                        }.frame(width: 220).padding(12).environment(\.colorScheme, windowColorScheme)
                    }
            }), controlsCenterAccessory: nil, progressStyle: .bottomEdgeHairline,
            actions: PlayerNativePlaybackControlsActions(onScrubStart: { progress in
                guard isCurrent() else { return }
                state.gesturePreviewSeconds = nil; state.sliderValue = progress * state.duration
                state.editingSeek = true; playerChrome.activity()
                updateSeekPreview(progress, isStart: true)
            }, onScrubChanged: { progress in
                guard isCurrent(), state.editingSeek else { return }
                state.sliderValue = progress * state.duration
                updateSeekPreview(progress, isStart: false)
            }, onScrubEnded: { progress in
                state.videoShotPreview.endScrub()
                guard isCurrent(), state.editingSeek else { return }
                state.editingSeek = false; state.seekAbsolute(progress * state.duration); playerChrome.activity()
            }, onScrubCancelled: {
                state.videoShotPreview.endScrub()
                guard state.generation == attempt else { return }
                state.editingSeek = false; playerChrome.activity()
            }, onHoverProgressChanged: { progress in
                updateHoverPreview(progress, isCurrent: isCurrent())
            }, onTogglePlayback: { if isCurrent() { state.togglePlayback(); playerChrome.activity() } },
            onToggleDanmaku: {}, onToggleFullscreen: { state.togglePlayerFullscreen(); playerChrome.activity() },
            seekUndoScope: { isCurrent() ? state.seekUndoScope : nil }, onUndoSeek: { progress in
                guard isCurrent(), !state.editingSeek else { return }
                state.seekAbsolute(progress * state.duration); playerChrome.activity()
            }, onSeekUndoVisibilityChanged: { playerChrome.setSeekUndoHold($0) }))
            .environment(\.playerControlsBottomAccessory, presentedPlayerShelf.map { section in
                AnyView(desktopShelfContent(section).transition(reduceMotion ? .identity : .offset(y: 104).combined(with: .opacity)))
            })
            .environment(\.playerShelfHidesOtherTransportActions, state.isPlayerFullscreen && presentedPlayerShelf != nil)
            .environment(\.playerShelfDisablesProgress, state.isPlayerFullscreen && presentedPlayerShelf != nil)
            .environment(\.playerControlsLeadingAccessoryYieldsWidth, true)
            .overlay(alignment:.top) {
                if let issue=state.manualVariantIssue { Text("切换未执行："+issue).font(.caption).foregroundStyle(.white)
                    .padding(6).background(.black.opacity(0.7),in:Capsule()).fixedSize().offset(y:-30).allowsHitTesting(false) }
            }
            .id(attempt)
            .environment(\.playerBottomEdgeButtonRowInsets, EdgeInsets())
            .accessibilityIdentifier("ui.mac.player.transport")
        }
    }

    private var desktopShelfSections: [VideoDetailFullscreenShelfSection] {
        guard state.current != nil, let detail = state.currentDetail else { return [] }
        return PlayerShelfTabAlignmentPolicy.orderedSections(
            hasWatching: state.related.contains(where: { $0.id != state.current?.id }),
            hasChapters: state.chapterTimeline?.chapters.isEmpty == false,
            hasEpisodes: detail.pgcEpisodes.count > 1
                || !MacEpisodeListSelection.multiPageItems(from: detail.pages).isEmpty
                || (detail.ugcSeason.map { MacEpisodeListSelection.playableCollectionEntries(from: $0).count } ?? 0) > 1)
    }
    @ViewBuilder private func desktopShelfContent(_ section: VideoDetailFullscreenShelfSection) -> some View {
        if let movie = state.current, let detail = state.currentDetail {
            let model = VideoItem(bvid: movie.bvid, aid: detail.aid, title: detail.title ?? movie.title, pic: movie.pic,
                desc: detail.desc, duration: movie.duration, pubdate: detail.pubdate ?? movie.pubdate, owner: detail.owner, stat: detail.stat,
                cid: detail.cid, pages: detail.pages, dimension: detail.dimension,
                pgcSeasonID: movie.pgcSeasonID, pgcEpisodeID: movie.pgcEpisodeID, ugcSeason: detail.ugcSeason)
            let items = detail.ugcSeason.map { MacEpisodeListSelection.playableCollectionEntries(from: $0).map(\.item) } ?? []
            let next = Array(state.related.filter { $0.id != movie.id }.prefix(12)).map {
                VideoItem(bvid: $0.bvid, aid: $0.aid, title: $0.title, pic: $0.pic, desc: nil, duration: $0.duration,
                    pubdate: $0.pubdate, owner: nil, stat: nil, cid: nil, pages: nil, dimension: nil)
            }
            MacObservedClockView(clock: state.playbackClock) { clock in
            let activeChapterID = state.chapterTimeline?.current(at: clock.position)?.id
            PlayerNativeShelfCards(selection: section, detail: model, selectedCID: state.currentCID,
                pages: MacEpisodeListSelection.multiPageItems(from: detail.pages), seasonItems: items,
                nextItems: next, pgcItems: detail.pgcEpisodes,
                currentChapterID: activeChapterID, chapterCount: state.chapterTimeline?.chapters.count ?? 0,
                activePlayVariant: state.activePlayVariant,
                hasSubtitles: state.subtitleContextIsCurrent && !state.subtitleStore.tracks.isEmpty,
                height: 112, onComments: {
                    playerShelf = nil; state.rightInspector.returnToComments(); state.exitPlayerFullscreen(); state.setPanel(.comments)
                }, onRestartPlayback: {
                    playerShelf = nil; state.seekAbsolute(0)
                    if state.playbackPaused { state.togglePlayback() }
                    playerChrome.activity()
                }, onOpenDetail: {
                    playerShelf = nil; state.exitPlayerFullscreen(); playerChrome.activity()
                }, onPage: { page in
                    playerShelf = nil
                    if page.cid != state.currentCID { state.open(movie, preferredCID: page.cid, preservingPlayerFullscreen: true) }
                }, onSeasonEpisode: { entry in
                    playerShelf = nil
                    if entry.bvid != movie.bvid || (entry.isPGCEpisode && entry.pgcEpisodeID != movie.pgcEpisodeID) {
                        state.open(Movie(entry), preservingPlayerFullscreen: true)
                    }
                }, onRelated: { entry in
                    playerShelf = nil
                    if let nextMovie = state.related.first(where: { $0.id == entry.bvid }) { state.openRelated(nextMovie, preservingPlayerFullscreen: true) }
                }, chapters: {
                    if let timeline=state.chapterTimeline {
                        let mediaID=state.generation
                        ForEach(timeline.chapters){ chapter in
                            PlayerNativeShelfChapterCard(chapter:chapter,
                                isCurrent:activeChapterID==chapter.id,
                                height:112,showsThumbnail:true,action:{
                                    guard state.generation==mediaID,state.ready,let current=state.chapterTimeline,
                                          current.cid==timeline.cid,let progress=current.progress(for:chapter),
                                          let scope=state.seekUndoScope else{return}
                                    state.seekUndo.begin(time:state.position,scope:scope)
                                    state.seekUndo.commit(progress:progress,duration:current.duration,scope:scope)
                                    state.seekAbsolute(progress*current.duration)
                                    playerShelf=nil;playerChrome.activity()
                                },thumbnail:{
                                    MacChapterThumbnailView(
                                        chapter: chapter,
                                        bvid: movie.bvid,
                                        cid: timeline.cid,
                                        catalog: state.catalog,
                                        store: state.videoShotPreview,
                                        fallbackCoverURL: movie.pic
                                    )
                                })
                                .id(PlayerShelfChapterIdentity.id(for: chapter))
                        }
                    }
                }, artwork: { raw, avatar in
                    let url = raw.flatMap { URL(string: $0.normalizedBiliURL()) }.flatMap { $0.scheme == "https" ? $0 : nil }
                    MacPublicMediaImage(url: url, pixelLimit: avatar ? 160 : 480) { phase in
                        if let image = phase.image { image.resizable().scaledToFill() }
                        else { Image(systemName: avatar ? "person.crop.circle.fill" : "play.rectangle").resizable().scaledToFit() }
                    }
                })
                .padding(.top, 6)
            }
        }
    }
#endif
    static func clock(_ value:Double)->String{
        let s=Int(max(0,min(value.isFinite ? value:0,864000)))
        return BiliFormatters.clockDuration(s, padLeadingMinutes: false)
    }
    @ViewBuilder private var playbackError: some View {
        if let error = state.playbackIssue {
            VStack(alignment: .leading, spacing: 6) {
                Label(error, systemImage: "exclamationmark.triangle").font(.callout)
                    .lineLimit(3).help(error)
                if let movie = state.current {
                    HStack(spacing: 8) {
                        Button("重试") { state.retryPlayback() }
                            .accessibilityIdentifier("ui.mac.player.retry")
                        if let link = DesktopCatalog.watchPage(movie) {
                            Link("在哔哩哔哩打开", destination: link).lineLimit(1)
                        }
                    }.controlSize(.small)
                }
            }.accessibilityIdentifier("ui.mac.player.error")
        }
    }
    var detail: some View {
        let navigationActivation = state.generation
        return MacPlayerDetailLayout(fullscreen: state.isPlayerFullscreen, tab: detailTab,
            navigationActivationID: navigationActivation,
            allowsBackSwipe: (state.current != nil || state.fileTitle != nil) && !state.isPlayerFullscreen
                && !state.isScrubbingOrPreviewing && state.speedBoostPhase != .boosting
                && !manualMenu && !speedPopover && !volumePopover && !playerMorePopover
                && !isDiagnosticsSheetPresented && presentedPlayerShelf == nil,
            onBackSwipe: {
                // A native swipe animation can complete just before SwiftUI
                // rebinds the monitor. Revalidate the actual route owner here.
                guard state.generation == navigationActivation, !state.isPlayerFullscreen,
                    state.current != nil || state.fileTitle != nil else { return }
                state.popOrClose()
            },
            player: { fullscreen in playerPane(fullscreen: fullscreen) },
            overview: { split in overviewPane(split: split) },
            comments: { split in commentsPane(split: split) })
            .padding(state.isPlayerFullscreen ? 0 : 16)
            .navigationTitle("")
            .toolbar {
                if !state.isPlayerFullscreen {
                    ToolbarItem(placement: .navigation) {
                        Button(action: state.popOrClose) { Image(systemName: "chevron.backward") }
                            .accessibilityLabel("返回").accessibilityIdentifier("ui.mac.player.detail.back")
                    }
                    if #available(macOS 26, *) {
                        ToolbarItem(placement: .navigation) {
                            MacVideoDetailHeading(state: state)
                        }.sharedBackgroundVisibility(.hidden)
                    } else {
                        ToolbarItem(placement: .navigation) {
                            MacVideoDetailHeading(state: state)
                        }
                    }
                }
            }
            .onChange(of: state.shelfPanel) { old, next in
                if next == .comments {
                    state.rightInspector.returnToComments()
                    detailTab = .comments
                } else if old == .comments {
                    detailTab = .overview
                }
            }
            .onChange(of: state.currentCID) { _, _ in
                resetDetailOverlays()
            }
            .task(id: state.current?.id) {
                resetDetailOverlays()
                state.rightInspector.resetForNewVideo()
                isDescriptionExpanded = UserDefaults.standard.bool(forKey: CiliDetailPreferenceStorage.expandDescription)
                detailTab = .overview
                guard state.current != nil else { return }
                state.ensureDetailContentLoaded()
                if UserDefaults.standard.string(forKey: CiliDetailPreferenceStorage.contentTab) == VideoDetailContentTab.comments.rawValue {
                    detailTab = .comments
                    state.setPanel(.comments)
                }
            }
            .sheet(isPresented: $isDiagnosticsSheetPresented) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("播放器网络诊断").font(.headline)
                        Spacer()
                        Button("关闭") { isDiagnosticsSheetPresented = false }
                            .keyboardShortcut(.cancelAction)
                    }
                    ScrollView { MacDiagnosticsPane(state: state, clock: state.playbackClock) }
                }
                .padding(16)
                .frame(width: 400, height: 360)
                .environment(\.colorScheme, windowColorScheme)
            }
    }

    private var hasMacEpisodesForInspector: Bool {
        guard let detail = state.currentDetail else { return false }
        return detail.pgcEpisodes.count > 1
            || !MacEpisodeListSelection.multiPageItems(from: detail.pages).isEmpty
            || (detail.ugcSeason.map { MacEpisodeListSelection.playableCollectionEntries(from: $0).count } ?? 0) > 1
    }

    private func openMacRightInspector(_ panel: MacRightInspectorPanel) {
        let hasChapters = state.chapterTimeline?.chapters.isEmpty == false
        let hasEpisodes = hasMacEpisodesForInspector
        let update = {
            state.rightInspector.select(panel, hasChapters: hasChapters, hasEpisodes: hasEpisodes)
            if state.rightInspector.activePanel != .comments { detailTab = .comments }
        }
        if reduceMotion { update() } else { withAnimation(.easeInOut(duration: 0.18), update) }
    }

    private var detailTabs: some View {
        Picker("视频内容", selection: Binding(get: { detailTab }, set: { tab in
            detailTab = tab
            if tab == .comments {
                state.rightInspector.returnToComments()
                if state.shelfPanel != .comments { state.setPanel(.comments) }
            } else if tab == .overview, state.shelfPanel == .comments {
                state.setPanel(nil)
            }
        })) {
            ForEach(MacPlayerDetailTab.allCases, id: \.self) { tab in
                Text(tab.rawValue).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityIdentifier("ui.mac.player.detail.tabs")
    }

    private func overviewPane(split: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if !split, state.current != nil { detailTabs }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let movie = state.current, let url = DesktopCatalog.watchPage(movie) {
                        MacVideoActions(url: url, movie: movie, catalog: state.catalog,
                            context: state.detailInteractionContext, stat: state.currentDetail?.stat,
                            onOpenDiagnostics: { isDiagnosticsSheetPresented = true })
                            .id(MacDetailInteractionIdentity(bvid: movie.bvid, aid: state.detailAID,
                                accountEpoch: state.detailInteractionEpoch))
                    }
                    if state.current != nil {
                        if let exact = BiliFormatters.exactDateTime(state.currentDetail?.pubdate ?? state.current?.pubdate), !exact.isEmpty {
                            Label("发布于 \(exact)", systemImage: "calendar")
                                .font(MacDetailType.font(.metadata))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .accessibilityIdentifier("ui.mac.player.detail.publishTime")
                        }
                        if let desc = state.currentDetail?.desc, !desc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            MacCollapsibleDescription(text: desc, isExpanded: $isDescriptionExpanded)
                        }
                        collectionContent
                        episodesContent
                        if state.ready { playbackError }
                        relatedContent
                    } else if state.ready {
                        playbackError
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 16)
            }
        }
    }

    @ViewBuilder private var collectionContent: some View {
        if let season = state.currentDetail?.ugcSeason, let currentMovie = state.current {
            let entries = MacEpisodeListSelection.playableCollectionEntries(from: season)
            if entries.count > 1 {
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        openMacRightInspector(.episodes)
                    } label: {
                        SharedVideoSelectionHeaderLabel(title: MacEpisodeListSelection.collectionHeaderTitle(for: season))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("在右侧面板打开合集完整列表")
                    .accessibilityIdentifier("ui.mac.player.collection.header")
                    SharedVideoSelectionRail(items: entries.map { entry in
                        SharedVideoSelectionRailItem(id: entry.item.bvid,title: entry.title,
                            isSelected: MacEpisodeListSelection.isCollectionSelected(
                                episodeBVID: entry.item.bvid,currentBVID: currentMovie.bvid))
                    }) { bvid in
                        if let entry=entries.first(where: {$0.item.bvid == bvid}) { state.open(Movie(entry.item),userTap:true) }
                    }.background { MacBackSwipeExcludedRegion().allowsHitTesting(false) }
                }
                .accessibilityIdentifier("ui.mac.player.collection")
            }
        }
    }

    @ViewBuilder private var episodesContent: some View {
        let pages = MacEpisodeListSelection.multiPageItems(from: state.currentDetail?.pages)
        if !pages.isEmpty, let movie = state.current {
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    openMacRightInspector(.episodes)
                } label: {
                    SharedVideoSelectionHeaderLabel(title: "分P")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("在右侧面板打开分P完整列表")
                .accessibilityIdentifier("ui.mac.player.episodes.header")
                SharedVideoSelectionRail(items: pages.map { page in
                    SharedVideoSelectionRailItem(id: page.cid,title: MacEpisodeListSelection.pageTitle(page),
                        isSelected: MacEpisodeListSelection.isPageSelected(pageCID: page.cid,currentCID: state.currentCID))
                }) { cid in state.open(movie,preferredCID:cid) }
                    .background { MacBackSwipeExcludedRegion().allowsHitTesting(false) }
            }
            .accessibilityIdentifier("ui.mac.player.episodes")
        }
    }

    private var relatedContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("相关推荐").font(.headline).accessibilityAddTraits(.isHeader)
            if state.relatedLoading && state.related.isEmpty {
                ProgressView("正在加载相关推荐").frame(maxWidth: .infinity).padding(.vertical, 20)
            } else if let error = state.relatedIssue, state.related.isEmpty {
                Text(error).foregroundStyle(.secondary)
                Button("重试") { state.loadRelated(force: true) }.modifier(DesktopGlassControls())
            } else if state.related.isEmpty {
                Text("暂无相关推荐").foregroundStyle(.secondary)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: 12)],
                alignment: .leading, spacing: 14) {
                ForEach(state.related) { movie in
                    Button { state.openRelated(movie,userTap:true) } label: {
                        DesktopFeedCard(movie: movie)
                    }.buttonStyle(MacStartupIntentButtonStyle { state.prepareCardStartup(movie,intent:.pressedCandidate) })
                        .macVideoCardContextMenu(movie: movie, state: state, allowsBlockUP: true)
                        .onHover { hovering in
                            if hovering { state.prepareCardStartup(movie,intent:.visibleCandidate) }
                            else { state.endCardStartupHover(movie) }
                        }.accessibilityLabel(movie.title)
                }
            }
            if state.canLoadMoreRelated {
                Button("加载更多") { state.loadMoreRelated() }
                    .modifier(DesktopGlassControls())
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("ui.mac.player.related.loadMore")
            }
        }.accessibilityIdentifier("ui.mac.player.related")
    }

    private func resetDetailOverlays() {
        playerShelf = nil; manualMenu = false; choices = []
        speedPopover = false; volumePopover = false
        isDiagnosticsSheetPresented = false
        state.videoShotPreview.reset()
        playerChrome.activity()
    }

    private func commentsPane(split: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !split, state.current != nil { detailTabs }
            MacRightInspectorView(state: state, inspectorState: $state.rightInspector) {
                MacVideoComments(state: state, context: state.detailInteractionContext)
                    .id(MacDetailInteractionIdentity(bvid: state.current?.bvid, aid: state.detailAID,
                        accountEpoch: state.detailInteractionEpoch))
            }
        }.accessibilityIdentifier("ui.mac.player.comments")
    }


}
private struct MacObservedClockView<Content: View>: View {
    @ObservedObject var clock: MacPlaybackClockStore
    @ViewBuilder let content: (MacPlaybackClockStore) -> Content
    var body: some View { content(clock) }
}

private struct MacDiagnosticsPane: View {
    @ObservedObject var state: WindowState
    @ObservedObject var clock: MacPlaybackClockStore

    var body: some View {
        let _ = clock.playbackDiagnostics
        let text = state.diagnosticsText
        VStack(alignment: .leading, spacing: 8) {
            Text(text).font(.caption).monospacedDigit().textSelection(.enabled)
            Button("复制网络诊断") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }.controlSize(.small)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MacFirstFrameTimingSummary: Equatable {
    let valueText: String
    let detailText: String
    let dotColor: Color
    let exportText: String

    @MainActor
    static func make(state: WindowState) -> MacFirstFrameTimingSummary {
        let presentation = state.startupDiagnosticsPresentation
        let hostLabel: String? = {
            let label = MPVStableVideoRangeRelay.strictCDNHostLabel(for: state.selectedRoute?.host)
            return (label.isEmpty || label == "unknown" || label == "other" || label == "未知") ? nil : label
        }()
        let isResume = presentation.totalEvidenceKind == .resumeUnqualifiedFrame
            || presentation.totalEvidenceKind == .excludedResume
        let baseValue: String
        let dotColor: Color
        if let ms = presentation.totalMs, ms.isFinite, ms >= 0 {
            let rounded = Int(ms.rounded())
            baseValue = isResume ? "(续播) \(rounded)ms" : "\(rounded)ms"
            if rounded < 1400 { dotColor = .green }
            else if rounded < 2500 { dotColor = .orange }
            else { dotColor = .red }
        } else if state.playbackIssue != nil || presentation.totalEvidenceKind == .failed {
            baseValue = "失败"
            dotColor = .red
        } else if state.loadingPlayback || presentation.totalEvidenceKind == .pending {
            baseValue = "…"
            dotColor = .secondary
        } else {
            baseValue = "-"
            dotColor = .secondary
        }
        let detailText = hostLabel.map { "\(baseValue) · \($0)" } ?? baseValue
        let exportText = presentation.exportLines.joined(separator: "\n")
        return MacFirstFrameTimingSummary(
            valueText: baseValue,
            detailText: detailText,
            dotColor: dotColor,
            exportText: exportText
        )
    }
}

private struct MacFirstFrameTimingMenuHeader: View {
    @ObservedObject var state: WindowState
    @Binding var showsHUD: Bool

    var body: some View {
        let summary = MacFirstFrameTimingSummary.make(state: state)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle()
                    .fill(summary.dotColor)
                    .frame(width: 7, height: 7)
                Text("首帧耗时")
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 8)
                Text(summary.detailText)
                    .font(.caption.weight(.medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(summary.exportText, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help("复制首帧耗时")
                .accessibilityLabel("复制首帧耗时")
            }
            .accessibilityIdentifier("ui.mac.player.more.firstFrame")
            Toggle("显示首帧耗时角标", isOn: $showsHUD)
                .controlSize(.small)
                .accessibilityIdentifier("ui.mac.player.more.firstFrameHUDToggle")
        }
    }
}

private struct MacFirstFrameTimingPill: View {
    @ObservedObject var state: WindowState
    let onTap: () -> Void

    var body: some View {
        let summary = MacFirstFrameTimingSummary.make(state: state)
        Button(action: onTap) {
            HStack(spacing: 5) {
                Circle()
                    .fill(summary.dotColor)
                    .frame(width: 6, height: 6)
                Text("首帧 \(summary.detailText)")
                    .font(.caption2.weight(.medium).monospacedDigit())
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.black.opacity(0.56), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .help("点击查看网络诊断与 6 段首帧耗时")
        .contextMenu {
            Button("复制首帧耗时") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(summary.exportText, forType: .string)
            }
        }
        .accessibilityLabel("首帧耗时 \(summary.detailText)")
        .accessibilityIdentifier("ui.mac.player.firstFrameHUD")
    }
}

@MainActor final class EditState: ObservableObject { @Published var editing:DesktopCommand?; @Published var message="" }
struct KeysSettings: View {
    @EnvironmentObject var shortcuts:Shortcuts
    @StateObject private var editor = EditState()
    var body:some View { Form {
        Section("快捷键") {
            ForEach(DesktopCommand.allCases) {c in
                LabeledContent(c.title) {
                    if editor.editing == c { KeyCapture { e in
                        if e.keyCode == 53 { editor.editing=nil; editor.message=""; return }
                        guard let x=e.characters(byApplyingModifiers: [])?.lowercased(), e.modifierFlags.contains(.command),
                              !e.modifierFlags.contains(.control) else {editor.message="请使用 ⌘ 加字母或数字，可加 ⇧ 或 ⌥。";return}
                        let k=BindingKey(x,option:e.modifierFlags.contains(.option),shift:e.modifierFlags.contains(.shift))
                        guard shortcuts.map.set(k,for:c) else {editor.message="此组合已占用或由系统保留。";return}
                        shortcuts.save(); editor.editing=nil;editor.message=""
                    }.frame(width:140,height:28) }
                    else {Button(shortcuts.map.values[c]?.label ?? c.initial.label){editor.editing=c;editor.message=""}.accessibilityLabel("修改\(c.title)快捷键")}
                }
            }
            if !editor.message.isEmpty {Text(editor.message).foregroundStyle(.secondary)}
            Button("恢复默认快捷键"){shortcuts.map=KeyMap();shortcuts.save();editor.editing=nil;editor.message=""}
        }
    }.formStyle(.grouped) }
}
struct KeyCapture:NSViewRepresentable {
    let action:(NSEvent)->Void
    func makeNSView(context:Context)->CaptureView {let v=CaptureView(labelWithString:"按下组合键 · Esc 取消");v.onCapture=action;return v}
    func updateNSView(_ nsView:CaptureView,context:Context){nsView.onCapture=action}
    final class CaptureView:NSTextField {
        var onCapture:((NSEvent)->Void)?
        override var acceptsFirstResponder:Bool{true}
        override func viewDidMoveToWindow(){super.viewDidMoveToWindow();DispatchQueue.main.async{[weak self] in guard let self else{return};self.window?.makeFirstResponder(self)}}
        override func performKeyEquivalent(with event:NSEvent)->Bool{
            guard self.window?.firstResponder === self else{return super.performKeyEquivalent(with:event)}
            onCapture?(event);return true
        }
        override func keyDown(with e:NSEvent){onCapture?(e)}
    }
}

#if canImport(Libmpv)
struct MacNativePlayerView:NSViewRepresentable {
    let model:WindowState
    var overlayBlocked: Bool = false
    var onPointerActivity: () -> Void = {}
    func makeNSView(context:Context)->MacMPVMetalHostView{
        let view=MacMPVMetalHostView()
        bindSurfaceOwner(to:view)
        bindInput(to: view)
        return view
    }
    func updateNSView(_ view:MacMPVMetalHostView,context:Context){
        bindInput(to:view)
        let owner=model.generation
        // Preserve the existing callback when this optional admission trial
        // is off. A reused current host only needs rebinding for a new owner.
        if model.needsEarlyAdmissionSurface(for:owner){bindSurfaceOwner(to:view)}
        if view.window != nil,model.needsEarlyAdmissionSurface(for:owner){
            // A reused host has no new window callback. Respect SwiftUI's
            // update transaction: do not publish player state from updateNSView.
            DispatchQueue.main.async{[weak model,weak view] in
                guard let model,let view,view.window != nil,model.needsEarlyAdmissionSurface(for:owner) else{return}
                model.attachNativeSurface(view,mediaOwner:owner)
            }
        }
    }
    private func bindSurfaceOwner(to view:MacMPVMetalHostView){
        let owner=model.generation
        view.onWindowAttachment={ [weak model,weak view] attached in
            guard let model,let view else{return}
            DispatchQueue.main.async{
                if attached,view.window != nil{model.attachNativeSurface(view,mediaOwner:owner)}
                else if view.window == nil{model.detachNativeSurface(view)}
            }
        }
    }
    private func bindInput(to view: MacMPVMetalHostView) {
        view.onPointerActivity = onPointerActivity
        view.onGesturePreview = { [weak model] seconds in model?.updateGesturePreview(seconds) }
        view.onSpeedBoostEvent = { [weak model] event in model?.applySpeedBoostEvent(event) }
        view.updateGestureBinding(
            activationID: model.playbackInputActivationID,
            scope: MacPlaybackInputScope(
                mediaID: model.current?.id ?? model.fileTitle, cid: model.currentCID, isReady: model.ready && model.duration > 0),
            overlayBlocked: overlayBlocked
        )
        view.gestureContextProvider = { [weak model, weak view] in
            guard let model, let view else { return nil }
            return MacPlayerGestureContext(
                activationID: model.playbackInputActivationID,
                scope: MacPlaybackInputScope(
                    mediaID: model.current?.id ?? model.fileTitle, cid: model.currentCID, isReady: model.ready && model.duration > 0),
                windowIsKey: view.window?.isKeyWindow == true,
                videoSurfaceEligible: !overlayBlocked,
                canSeek: model.ready && model.duration > 0,
                canPinchFullscreen: model.canTogglePlayerFullscreen,
                isPlayerFullscreen: model.isPlayerFullscreen,
                position: model.position,
                duration: model.duration,
                surfaceWidth: view.bounds.width,
                surfaceHeight: view.bounds.height,
                isPlaying: model.ready && !model.playbackPaused,
                isLiveStream: false,
                isTerminated: !model.ready,
                currentRate: model.speed
            )
        }
        view.onPlaybackInput = { [weak model] command in
            guard let model else { return false }
            switch command {
            case .ignore: return true
            case .togglePlayback:
                guard model.ready else { return false }
                model.togglePlayback()
            case .seek(let seconds):
                guard model.ready, model.duration > 0 else { return false }
                model.seek(seconds)
            case .seekAbsolute(let seconds):
                guard model.ready, model.duration > 0, seconds.isFinite else { return false }
                model.updateGesturePreview(nil)
                model.seekAbsolute(seconds)
            case .enterPlayerFullscreen:
                guard model.canTogglePlayerFullscreen else { return false }
                model.enterPlayerFullscreen()
            case .toggleFullscreen:
                guard model.canTogglePlayerFullscreen else { return false }
                model.togglePlayerFullscreen()
            case .exitPlayerFullscreen:
                guard model.isPlayerFullscreen else { return false }
                model.exitPlayerFullscreen()
            }
            return true
        }
    }
}
#endif

private struct MacStartupIntentButtonStyle:ButtonStyle{
    let onPress:()->Void
    func makeBody(configuration:Configuration)->some View{
        configuration.label.onChange(of:configuration.isPressed){_,pressed in if pressed{onPress()}}
    }
}
struct MacSidebarAccountFooter: View {
    @ObservedObject private var account = DesktopCatalog.shared.account
    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                MacDetailAvatar(rawURL: account.user?.face, size: 28, pixelLimit: 96)
                VStack(alignment: .leading, spacing: 1) {
                    Text(account.user?.uname ?? (account.isLoggedIn ? "已登录" : "未登录"))
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    Text(account.isLoggedIn ? "Bilibili 账号" : "在设置中登录")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                SettingsLink {
                    Image(systemName: "gearshape")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("设置 (⌘,)")
                .accessibilityLabel("打开设置")
                .accessibilityIdentifier("ui.mac.sidebar.settings")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .background(.bar)
    }
}

struct MacVideoCardContextMenuModifier: ViewModifier {
    let movie: Movie
    let state: WindowState
    let allowsBlockUP: Bool

    func body(content: Content) -> some View {
        let watchURL = DesktopCatalog.watchPage(movie)
        content.contextMenu {
            Button("播放", systemImage: "play.fill") {
                state.open(movie, userTap: true)
            }
            if state.catalog.snapshot(.interaction).isLoggedIn, (movie.aid ?? 0) > 0 || !movie.bvid.isEmpty {
                Button("添加到稍后再看", systemImage: "clock.badge.checkmark") {
                    let auth = state.catalog.snapshot(.interaction)
                    Task {
                        try? await state.catalog.addToWatchLater(aid: movie.aid, bvid: movie.bvid, expectedAuth: auth)
                    }
                }
            }
            Divider()
            if let watchURL {
                Button("复制链接", systemImage: "link") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(watchURL.absoluteString, forType: .string)
                }
            }
            if !movie.bvid.isEmpty {
                Button("复制 BV 号", systemImage: "number") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(movie.bvid, forType: .string)
                }
            }
            if let watchURL {
                Button("在浏览器中打开", systemImage: "safari") {
                    NSWorkspace.shared.open(watchURL)
                }
                ShareLink(item: watchURL, subject: Text(movie.title)) {
                    Label("分享", systemImage: "square.and.arrow.up")
                }
            }
            if allowsBlockUP, let mid = movie.owner?.mid, mid > 0 {
                Divider()
                Button("屏蔽 UP 主「\(movie.owner?.name ?? "该作者")」", systemImage: "hand.raised", role: .destructive) {
                    VideoRecommendationFilterStorage.addBlockedMID(Int64(mid), name: movie.owner?.name)
                    NotificationCenter.default.post(name: .macContentFiltersDidChange, object: nil)
                    state.reapplyContentFilters()
                }
            }
        }
    }
}

extension View {
    func macVideoCardContextMenu(movie: Movie, state: WindowState, allowsBlockUP: Bool = true) -> some View {
        modifier(MacVideoCardContextMenuModifier(movie: movie, state: state, allowsBlockUP: allowsBlockUP))
    }
}

struct DesktopFeedCard:View{
    let movie:Movie
    var playbackProgress: Double? = nil
    @AppStorage(VideoCoverDurationBadgeSettings.storageKey) private var showsDuration = VideoCoverDurationBadgeSettings.defaultIsEnabled
    @AppStorage(VideoCoverStatsSettings.storageKey) private var showsCoverStats = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    private var typography = MacReadingTypography()
    static func count(_ value:Int)->String{BiliFormatters.compactCount(value)}
    var body:some View{VStack(alignment:.leading,spacing:6){
        MovieCover(urlString:movie.pic, isHovered: isHovered).overlay(alignment:.bottomTrailing){
            if showsDuration, let duration=movie.duration,duration>0{Text(BrowserWindow.clock(Double(duration))).font(.caption2.monospacedDigit()).padding(.horizontal,5).padding(.vertical,3).background(.black.opacity(0.72),in:RoundedRectangle(cornerRadius:4)).foregroundStyle(.white).padding(6)}
        }
        .overlay(alignment: .bottomLeading) {
            if showsCoverStats, let count = movie.viewCount {
                Label(Self.count(count), systemImage: "play.rectangle").font(.caption2.monospacedDigit())
                    .padding(.horizontal, 5).padding(.vertical, 3)
                    .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 4))
                    .foregroundStyle(.white).padding(6).accessibilityLabel("\(count) 次播放")
            }
        }
        .overlay(alignment: .bottom) {
            if let playbackProgress, playbackProgress > 0.01 {
                GeometryReader { barProxy in
                    ZStack(alignment: .leading) {
                        Rectangle().fill(Color.black.opacity(0.38))
                        Rectangle()
                            .fill(Color.accentColor)
                            .frame(width: barProxy.size.width * min(max(playbackProgress, 0), 1))
                    }
                }
                .frame(height: 3)
                .clipShape(RoundedRectangle(cornerRadius: 1.5))
                .padding(.horizontal, 1)
            }
        }
        Text(movie.title).font(typography.font(.homeCardTitle, weight: .semibold)).lineLimit(2,reservesSpace:true).frame(maxWidth:.infinity,alignment:.leading)
            .foregroundStyle(isHovered ? Color.accentColor : .primary)
        Text([movie.owner?.name,movie.viewCount.map{Self.count($0)+" 播放"},BiliFormatters.relativeTime(movie.pubdate).trimmedNil].compactMap{$0}.joined(separator:" · ")).font(typography.font(.homeCardMeta)).foregroundStyle(.secondary).lineLimit(1)
        if let reason=movie.reason,!reason.isEmpty{Text(reason).font(.caption2).foregroundStyle(.secondary).lineLimit(1)}
    }
    .contentShape(Rectangle())
    .onHover { hovering in
        if reduceMotion { isHovered = hovering }
        else { withAnimation(.easeOut(duration: 0.14)) { isHovered = hovering } }
    }}
}
private struct MovieCover:View {
    let urlString:String?
    var isHovered: Bool = false
    @AppStorage(VideoCoverAspectRatio.storageKey) private var ratio = VideoCoverAspectRatio.defaultValue
    @AppStorage(CiliDisplayPreferenceStorage.darkCoverDimming) private var dimsCover = false
    @Environment(\.colorScheme) private var colorScheme
    var url:URL? {
        guard let value=urlString,let u=URL(string:value.normalizedBiliURL()),u.scheme=="https" else{return nil}
        return u
    }
    private var thumbnailURL: URL? {
        guard let url, url.query == nil,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = components.host?.lowercased(),
              host == "hdslb.com" || host.hasSuffix(".hdslb.com"),
              !components.path.isEmpty
        else { return url }
        let path = components.path
        let lastSlash = path.lastIndex(of: "/") ?? path.startIndex
        let basePath: String
        if let suffixStart = path[lastSlash...].firstIndex(of: "@") {
            basePath = String(path[..<suffixStart])
        } else {
            basePath = path
        }
        guard !basePath.isEmpty, !basePath.hasSuffix("/") else { return url }
        if SharedBiliImageTransport.isGIFURLPath(basePath) { return url }
        components.path = "\(basePath)@640w_360h_1c.webp"
        return components.url ?? url
    }
    var body:some View{
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        Color.secondary.opacity(0.1).aspectRatio(ratio.ratio,contentMode:.fit).overlay {
            if let source = url {MacPublicMediaImage(url:thumbnailURL ?? source,fallback:source,pixelLimit:720){phase in
                if let image=phase.image {
                    image.resizable().scaledToFill()
                        .scaleEffect(isHovered ? 1.02 : 1.0)
                } else {Color.clear}
            }}
        }.overlay { if dimsCover && colorScheme == .dark { Color.black.opacity(0.16).allowsHitTesting(false) } }
            .clipped()
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(
                    isHovered ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.08),
                    lineWidth: isHovered ? 1.2 : 0.6
                )
                .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(isHovered ? 0.14 : 0), radius: isHovered ? 8 : 0, y: isHovered ? 3 : 0)
    }
}

@MainActor final class MacLoginState:ObservableObject {
    @Published var qrImage:NSImage?
    @Published var status=""
    @Published var running=false
    private var task:Task<Void,Never>?
    deinit{task?.cancel()}
    func stop(){task?.cancel();task=nil;qrImage=nil;running=false}
    func login(){
        stop();running=true;status="生成二维码..."
        task=Task{[weak self] in
            guard let self else{return}
            defer {if !Task.isCancelled{self.running=false}}
            do{
                let auth=DesktopCatalog.shared.snapshot(.main)
                let code=try await DesktopCatalog.shared.generateLogin(expectedAuth:auth)
                try Task.checkCancellation()
                guard let u=URL(string:code.url),u.scheme=="https",let host=u.host,
                      (host=="bilibili.com" || host.hasSuffix(".bilibili.com")) else{throw CatalogError.rejected}
                let filter=CIFilter.qrCodeGenerator()
                filter.message=Data(code.url.utf8)
                guard let image=filter.outputImage?.transformed(by:CGAffineTransform(scaleX:6,y:6)),
                      let cg=CIContext().createCGImage(image,from:image.extent) else{throw CatalogError.rejected}
                qrImage=NSImage(cgImage:cg,size:NSSize(width:200,height:200));status="使用哔哩哔哩扫描二维码"
                for _ in 0..<60 {
                    try await Task.sleep(nanoseconds:2_000_000_000)
                    let poll=try await DesktopCatalog.shared.pollLogin(code.qrcodeKey,expectedAuth:auth)
                    try Task.checkCancellation()
                    switch poll{
                    case .confirmed: qrImage=nil;status="登录成功";return
                    case .expired: qrImage=nil;status="二维码已过期";return
                    case .waitingForConfirm: status="请在手机上确认"
                    case .waitingForScan: status="等待扫描"
                    case .unknown: qrImage=nil;status="登录未完成，请重试";return
                    }
                }
                qrImage=nil;status="二维码已超时"
            }catch{if !Task.isCancelled{qrImage=nil;status=error.localizedDescription}}
        }
    }
}
struct AccountSettings:View {
    @ObservedObject private var account=DesktopCatalog.shared.account
    @StateObject private var login=MacLoginState()
    var body:some View {
        VStack(spacing:12) {
            if let error=account.credentialStorageError{
                Text(error).foregroundStyle(.secondary)
                Button("重试凭据存储"){
                    account.retryCredentialStorage()
                    login.status=account.credentialStorageError ?? "凭据存储已恢复"
                }
            }
            if let user=account.user,user.isLogin==true{
                Label(user.uname ?? (user.mid.map { "已登录（MID \($0)）" } ?? "已登录"),systemImage:"person.crop.circle.fill")
                Button("退出登录"){do{try account.logout();login.status="已退出"}catch{login.status=error.localizedDescription}}
            }else{
                if let image=login.qrImage{Image(nsImage:image).interpolation(.none).frame(width:200,height:200)}
                Button("二维码登录"){login.login()}.disabled(login.running || account.credentialStorageError != nil)
                if login.running{Button("取消"){login.stop()}}
            }
            Text(login.status).font(.caption).foregroundStyle(.secondary)
            Text("登录信息持久保存在当前用户的 macOS 登录钥匙串（隔离命名空间、不同步 iCloud、不读取浏览器或 iOS 凭据）。").font(.caption).foregroundStyle(.secondary)
        }.padding(20).onDisappear{login.stop()}
    }
}

struct DesktopGlassControls:ViewModifier {
    func body(content:Content)->some View{
        if #available(macOS 26,*) {content.buttonStyle(.glass)}
        else{content.buttonStyle(.bordered)}
    }
}

struct MacEpisodeListSelection {
    struct CollectionEntry: Equatable, Sendable {
        let item: VideoItem
        let title: String
    }

    static func collectionHeaderTitle(for season: UgcSeason) -> String {
        season.displayTitle.map { "合集 · \($0)" } ?? "合集"
    }

    static func playableCollectionEntries(from season: UgcSeason?) -> [CollectionEntry] {
        guard let season else { return [] }
        return season.episodes.enumerated().compactMap { index, episode in
            guard episode.isPlayable, let item = episode.videoItem(in: season) else { return nil }
            let title = episode.displayTitle.isEmpty ? "第 \(index + 1) 集" : episode.displayTitle
            return CollectionEntry(item: item, title: title)
        }
    }

    static func multiPageItems(from pages: [VideoPage]?) -> [VideoPage] {
        guard let pages, pages.count > 1 else { return [] }
        return pages
    }

    static func pageTitle(_ page: VideoPage) -> String {
        page.part?.trimmedNil ?? "第 \(page.page ?? 1) 集"
    }

    static func isCollectionSelected(episodeBVID: String, currentBVID: String) -> Bool {
        episodeBVID == currentBVID
    }

    static func isPageSelected(pageCID: Int, currentCID: Int?) -> Bool {
        pageCID == currentCID
    }
}

private struct MacCollapsibleDescription: View {
    private static let maxCollapsedLines = 3
    let text: String
    @Binding var isExpanded: Bool
    @AppStorage(CiliDetailPreferenceStorage.expandDescription) private var alwaysExpanded = false
    private var typography = MacReadingTypography()
    @State private var containerWidth: CGFloat = 0

    private var collapsedSnippet: (text: String, isTruncated: Bool) {
        let width = containerWidth > 40 ? containerWidth : 360
        let font = NSFont.systemFont(ofSize: typography.pointSizes.pointSize(for: .videoDetailBody))
        let attr = NSAttributedString(string: text, attributes: [.font: font])
        let typesetter = CTTypesetterCreateWithAttributedString(attr)
        let length = attr.length
        var startIndex = 0
        var lineIndex = 0
        while startIndex < length && lineIndex < Self.maxCollapsedLines {
            let isLastLine = (lineIndex == Self.maxCollapsedLines - 1)
            let count = CTTypesetterSuggestLineBreak(typesetter, startIndex, Double(width))
            if count <= 0 { break }
            if isLastLine && startIndex + count < length {
                let ns = text as NSString
                let end = min(startIndex + count, ns.length)
                let slice = ns.substring(to: end).trimmingCharacters(in: .whitespacesAndNewlines)
                return (slice, true)
            }
            startIndex += count
            lineIndex += 1
        }
        if startIndex < length {
            let ns = text as NSString
            let slice = ns.substring(to: min(startIndex, ns.length)).trimmingCharacters(in: .whitespacesAndNewlines)
            return (slice, true)
        }
        return (text, false)
    }

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let preview = collapsedSnippet
        let accentColor = Color.macDetailAccent(for: colorScheme)
        VStack(alignment: .leading, spacing: 6) {
            if !preview.isTruncated {
                descriptionText(text)
            } else if isExpanded {
                descriptionText(text)
                Button {
                    isExpanded = false
                } label: {
                    Label("收起简介", systemImage: "chevron.up")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(accentColor)
                        .frame(minHeight: 28, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("ui.mac.player.detail.description.collapse")
            } else {
                descriptionText(preview.text + "…")
                Button {
                    isExpanded = true
                } label: {
                    Label("展开简介", systemImage: "chevron.down")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(accentColor)
                        .frame(minHeight: 28, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("ui.mac.player.detail.description.expand")
            }
        }
        .onChange(of: alwaysExpanded) { _, expanded in
            isExpanded = expanded
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { _, width in
            if abs(containerWidth - width) > 1 { containerWidth = width }
        }
    }

    private func descriptionText(_ content: String) -> some View {
        Text(content)
            .font(typography.font(.videoDetailBody))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contextMenu {
                Button("复制简介") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
            }
    }
}

private struct MacDynamicFeedCard: View {
    let item: DynamicFeedItem
    let state: WindowState
    let onOpenVideo: (Movie) -> Void
    let onOpenComments: (MacCommentTarget) -> Void
    var onPressVideo: ((Movie) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if let face = item.author?.face, let url = URL(string: face.normalizedBiliURL()), url.scheme == "https" {
                    MacPublicMediaImage(url: url, pixelLimit: 96) { phase in
                        if let image = phase.image { image.resizable().scaledToFill() }
                        else { Circle().fill(.quaternary) }
                    }.frame(width: 28, height: 28).clipShape(Circle())
                } else {
                    Image(systemName: "person.crop.circle")
                        .font(.system(size: 24)).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.author?.name ?? "UP 主")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if let pubTime = item.author?.pubTime, !pubTime.isEmpty {
                        Text(pubTime).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            if let article = item.article { articleBody(article, showsCover: item.imageItems.isEmpty) }
            if let text = item.displayText?.trimmedNil, text != item.article?.summary, text != item.article?.title {
                Text(text).font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if !item.imageItems.isEmpty {
                dynamicImages(item.imageItems)
            }
            otherMedia(pgc: item.pgc, live: item.live, paid: item.paidContent)
            if item.isForward && (item.original == nil || item.original?.visible == false) {
                DynamicForwardUnavailableView()
            }
            if let video = item.archive?.asVideoItem(author: item.author), DesktopCatalog.watchPage(Movie(video)) != nil {
                let movie = Movie(video)
                Button { onOpenVideo(movie) } label: {
                    DesktopFeedCard(movie: movie)
                }
                .buttonStyle(MacStartupIntentButtonStyle { onPressVideo?(movie) })
                .macVideoCardContextMenu(movie: movie, state: state, allowsBlockUP: true)
                .accessibilityLabel(video.title)
            }
            if let original = item.original, original.visible != false {
                VStack(alignment: .leading, spacing: 8) {
                    if let origAuthor = original.author?.name, !origAuthor.isEmpty {
                        Text(origAuthor).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    }
                    if let article = original.article { articleBody(article, showsCover: original.imageItems.isEmpty) }
                    if let origText = original.displayText?.trimmedNil, origText != original.article?.summary, origText != original.article?.title {
                        Text(origText).font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !original.imageItems.isEmpty {
                        dynamicImages(original.imageItems)
                    }
                    otherMedia(pgc: original.pgc, live: original.live, paid: original.paidContent)
                    if let origVideo = original.archive?.asVideoItem(author: original.author),
                       DesktopCatalog.watchPage(Movie(origVideo)) != nil
                    {
                        let origMovie = Movie(origVideo)
                        Button { onOpenVideo(origMovie) } label: {
                            DesktopFeedCard(movie: origMovie)
                        }
                        .buttonStyle(MacStartupIntentButtonStyle { onPressVideo?(origMovie) })
                        .macVideoCardContextMenu(movie: origMovie, state: state, allowsBlockUP: true)
                        .accessibilityLabel(origVideo.title)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
            if let target = MacCommentTarget.dynamic(item) {
                Button { onOpenComments(target) } label: {
                    Label(item.replyCount.map(DesktopFeedCard.count) ?? "评论", systemImage: "bubble")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("查看动态评论")
                .accessibilityValue(item.replyCount.map(String.init) ?? "")
                .accessibilityIdentifier("ui.mac.dynamic.openComments")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder private func otherMedia(pgc: DynamicPGC?, live: DynamicLive?, paid: DynamicPaidContent?) -> some View {
        if let pgc {
            mediaSummary(title: pgc.title, subtitle: pgc.badgeText, cover: pgc.cover)
        } else if let live {
            mediaSummary(title: live.displayTitle, subtitle: live.areaName, cover: live.normalizedCoverURL)
        } else if let paid {
            mediaSummary(title: paid.title, subtitle: paid.subtitle ?? paid.badgeText, cover: paid.normalizedCoverURL)
        }
    }
    @ViewBuilder private func mediaSummary(title: String, subtitle: String?, cover: String?) -> some View {
        Text(title).font(.headline).lineLimit(2)
        if let subtitle, !subtitle.isEmpty { Text(subtitle).font(.subheadline).foregroundStyle(.secondary) }
        if let cover { dynamicImages([DynamicImageItem(url: cover, width: nil, height: nil, size: nil)]) }
    }
    private func dynamicImages(_ images: [DynamicImageItem]) -> some View {
        CommentImageButton(images: images, transitionScope: item.id)
    }
    @ViewBuilder private func articleBody(_ article: DynamicArticle, showsCover: Bool) -> some View {
        SharedArticlePreviewText(article: article)
        if showsCover, let cover = article.cover {
            dynamicImages([DynamicImageItem(url: cover, width: nil, height: nil, size: nil)])
        }
    }
}

private struct MacSettingsWindow: View {
    var body: some View {
        MacPreferencesPane(accountLibrary: false, state: nil)
            .frame(minWidth: 620, idealWidth: 840, minHeight: 420, idealHeight: 560)
    }
}


private struct MacSubtitleSelector:View {
    @ObservedObject var store:VideoDetailSubtitleStore
    let metrics:PlayerNativeControlMetrics
    @Binding var isPresented:Bool
    let onOpen:()->Void
    let onSelect:(String?)->Void
    @ViewBuilder var body:some View{
        if store.hasTracks{
            PlayerNativeGlassIconButton(systemName:store.selectedLan==nil ? "captions.bubble":"captions.bubble.fill",
                accessibilityLabel:"字幕",accessibilityIdentifier:"ui.player.subtitle.toggle",metrics:metrics){
                    onOpen();isPresented.toggle()
                }.onDisappear{isPresented=false}.popover(isPresented:$isPresented,arrowEdge:.bottom){
                    VStack(alignment:.leading,spacing:6){
                        Button{onSelect(nil);isPresented=false} label:{
                            HStack{Text("关闭");Spacer();if store.selectedLan==nil{Image(systemName:"checkmark")}}
                        }.accessibilityIdentifier("ui.player.subtitle.track.off")
                        ForEach(store.tracks){track in
                            Button{onSelect(track.lan);isPresented=false} label:{
                                HStack{
                                    Text(track.lanDoc)
                                    if track.isAI{Text("AI").foregroundStyle(.secondary)}
                                    Spacer()
                                    if store.selectedLan==track.lan{Image(systemName:"checkmark")}
                                }
                            }.accessibilityIdentifier("ui.player.subtitle.track."+track.lan)
                        }
                        if let error=store.loadErrorMessage{
                            Text(error).foregroundStyle(.secondary).font(.caption)
                            if let selected=store.selectedLan{Button("重试"){onSelect(selected)}}
                        }
                    }.padding(12).frame(minWidth:210)
                }
        }
    }
}
