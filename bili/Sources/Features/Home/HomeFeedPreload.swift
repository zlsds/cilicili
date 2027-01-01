import Foundation
import os
import SwiftUI
import UIKit

nonisolated struct HomeFeedPreloadContext: Sendable {
    let api: BiliAPIClient
    let preferredQuality: Int?
    let cdnPreference: PlaybackCDNPreference
    let accountScope: String?

    init(
        api: BiliAPIClient,
        preferredQuality: Int?,
        cdnPreference: PlaybackCDNPreference,
        accountScope: String? = nil
    ) {
        self.api = api
        self.preferredQuality = preferredQuality
        self.cdnPreference = cdnPreference
        self.accountScope = accountScope
    }

    @MainActor
    static func current(from dependencies: AppDependencies) -> HomeFeedPreloadContext {
        let store = dependencies.libraryStore
        return HomeFeedPreloadContext(
            api: dependencies.api,
            preferredQuality: store.effectivePreferredVideoQuality,
            cdnPreference: store.effectivePlaybackCDNPreference,
            accountScope: PlaybackAccountScopeIdentity.make(
                libraryStore: store, sessionStore: dependencies.sessionStore))
    }
}

nonisolated enum HomeFeedImagePrefetchPolicy {
    static func initialPrefetchLimit(layout: HomeFeedLayout, isConservative: Bool) -> Int {
        isConservative ? 4 : (usesDoubleColumn(layout) ? 12 : 8)
    }
    static func maximumConcurrentLoads(isConservative: Bool) -> Int { isConservative ? 2 : 6 }
    static func lookaheadStartIndex(visibleIndex: Int, layout: HomeFeedLayout) -> Int {
        max(0, visibleIndex + (usesDoubleColumn(layout) ? 4 : 3))
    }
    static func lookaheadLimit(layout: HomeFeedLayout, isConservative: Bool) -> Int {
        isConservative ? 4 : (usesDoubleColumn(layout) ? 12 : 8)
    }
    static func lookaheadDebounceNanoseconds() -> UInt64 { 30_000_000 }
    private static func usesDoubleColumn(_ layout: HomeFeedLayout) -> Bool {
        switch layout {
        case .doubleColumn, .borderedDoubleColumn: true
        case .singleColumn, .borderedSingleColumn: false
        }
    }
}

nonisolated struct HomeFeedCoverPrefetchProfile: Equatable {
    private enum Style: String { case maxSide, exactCrop }
    private let style: Style
    private let size: CGSize
    private let displayScale: CGFloat
    private let maximumPixelLength: Int
    var targetPixelSize: Int {
        String.biliThumbnailMaxPixelSide(fitting: size, scale: displayScale, maximumPixelLength: maximumPixelLength)
    }
    var cacheIdentity: String {
        // Key the prefetch task by the actual download and decode sizes. Capped crops
        // preserve their aspect ratio on this fork, even within the same point bucket.
        let pixels = String.biliProportionalThumbnailPixelSize(fitting: size, scale: displayScale, maximum: maximumPixelLength)
        return "\(style.rawValue)|\(pixels.width)x\(pixels.height)|\(targetPixelSize)|\(displayScale)|\(maximumPixelLength)"
    }
    static func make(layout: HomeFeedLayout, metrics: HomeFeedLayoutMetrics, displayScale: CGFloat)
        -> HomeFeedCoverPrefetchProfile
    {
        let maxLen: Int
        let style: Style
        let size: CGSize?
        switch layout {
        case .singleColumn:
            maxLen = 720
            style = .exactCrop
            size = metrics.singleColumnFixedCoverSize
        case .borderedSingleColumn:
            maxLen = 480
            style = .exactCrop
            size = metrics.borderedSingleColumnCoverSize
        case .doubleColumn, .borderedDoubleColumn:
            maxLen = 480
            style = .exactCrop
            size = metrics.doubleColumnFixedCoverSize
        }
        guard let size, size.width > 0, size.height > 0 else {
            return fallback(for: layout, coverAspectRatio: metrics.coverAspectRatio)
        }
        return HomeFeedCoverPrefetchProfile(
            style: style, size: size, displayScale: max(displayScale, 1), maximumPixelLength: maxLen)
    }
    static func fallback(for layout: HomeFeedLayout, coverAspectRatio: VideoCoverAspectRatio = .defaultValue)
        -> HomeFeedCoverPrefetchProfile
    {
        switch layout {
        case .singleColumn:
            HomeFeedCoverPrefetchProfile(
                style: .exactCrop, size: CGSize(width: 240, height: 240 * coverAspectRatio.heightToWidthRatio),
                displayScale: 3, maximumPixelLength: 720)
        case .borderedSingleColumn:
            HomeFeedCoverPrefetchProfile(
                style: .exactCrop, size: coverAspectRatio.compactRowCoverSize, displayScale: 3, maximumPixelLength: 480)
        case .doubleColumn, .borderedDoubleColumn:
            HomeFeedCoverPrefetchProfile(
                style: .exactCrop, size: CGSize(width: 160, height: 160 * coverAspectRatio.heightToWidthRatio),
                displayScale: 3, maximumPixelLength: 480)
        }
    }
    func source(for originalSource: String) -> RemoteImageSource? {
        let source = originalSource.normalizedBiliURL()
        let urlString =
            style == .maxSide
            ? source.biliImageThumbnailURL(fitting: size, scale: displayScale, maximumPixelLength: maximumPixelLength)
            : source.biliCoverThumbnailURL(fitting: size, scale: displayScale, maximumPixelLength: maximumPixelLength)
        guard let url = URL(string: urlString) else { return nil }
        return RemoteImageSource(url: url, fallbackURL: URL(string: source))
    }
}

private nonisolated struct HomeFeedImagePrefetchPlan {
    let coverSources: [RemoteImageSource]
    let coverTargetPixelSize: Int
    static func make(for videos: [VideoItem], profile: HomeFeedCoverPrefetchProfile, startIndex: Int = 0, limit: Int)
        -> HomeFeedImagePrefetchPlan
    {
        var seenCovers = Set<String>()
        var coverSources = [RemoteImageSource]()
        let safeStart = min(max(startIndex, 0), videos.count)
        for video in videos.dropFirst(safeStart).prefix(limit) {
            if let src = video.pic?.normalizedBiliURL(), let cover = profile.source(for: src),
                seenCovers.insert(src).inserted
            {
                coverSources.append(cover)
            }
        }
        return HomeFeedImagePrefetchPlan(coverSources: coverSources, coverTargetPixelSize: profile.targetPixelSize)
    }
}

struct HomeFeedImageLookaheadRequest: Equatable {
    let feedRootBVID: String
    let startIndex: Int
    let profile: HomeFeedCoverPrefetchProfile
}

@MainActor final class HomeFeedMediaPreloadCoordinator {
    let api: BiliAPIClient
    let libraryStore: LibraryStore
    var imagePrefetchTask, imageLookaheadTask, playbackPreloadTask: Task<Void, Never>?
    var imagePrefetchProfile: HomeFeedCoverPrefetchProfile?
    var imageLookaheadRequest: HomeFeedImageLookaheadRequest?
    var imageLookaheadFeedRootBVID = ""
    init(api: BiliAPIClient, libraryStore: LibraryStore) {
        self.api = api
        self.libraryStore = libraryStore
    }
    deinit {
        imagePrefetchTask?.cancel()
        imageLookaheadTask?.cancel()
        playbackPreloadTask?.cancel()
    }
    private var effectiveHomeFeedLayout: HomeFeedLayout {
        let restricts = AdaptiveLayoutPolicy.restrictsHomeFeedLayoutToAdaptiveGrid(
            for: UIApplication.shared.playbackDetailForegroundKeyWindow)
        return AdaptiveLayoutPolicy.effectiveHomeFeedLayout(
            libraryStore.homeFeedLayout, restrictsToAdaptiveGrid: restricts)
    }
    func updateImagePrefetchProfile(_ profile: HomeFeedCoverPrefetchProfile) {
        guard imagePrefetchProfile != profile else { return }
        imagePrefetchProfile = profile
        imageLookaheadTask?.cancel()
        imageLookaheadTask = nil
        imageLookaheadRequest = nil
    }
    func scheduleImagePrefetch(for videos: [VideoItem]) {
        imagePrefetchTask?.cancel()
        resetImageLookaheadIfNeeded(for: videos)
        let isConservative = PlaybackEnvironment.current.shouldPreferConservativePlayback
        let layout = effectiveHomeFeedLayout
        let plan = HomeFeedImagePrefetchPlan.make(
            for: videos,
            profile: imagePrefetchProfile
                ?? .fallback(for: layout, coverAspectRatio: libraryStore.videoCoverAspectRatio),
            limit: HomeFeedImagePrefetchPolicy.initialPrefetchLimit(layout: layout, isConservative: isConservative))
        guard !plan.coverSources.isEmpty else { return }
        let sources = plan.coverSources
        let targetSize = plan.coverTargetPixelSize
        imagePrefetchTask = Task(priority: .userInitiated) {
            await RemoteImageCache.shared.prefetch(
                sources, targetPixelSize: targetSize,
                maximumConcurrentLoads: HomeFeedImagePrefetchPolicy.maximumConcurrentLoads(
                    isConservative: isConservative))
        }
    }
    func scheduleImageLookahead(for videos: [VideoItem], visibleIndex: Int) {
        guard videos.indices.contains(visibleIndex) else { return }
        resetImageLookaheadIfNeeded(for: videos)
        let isConservative = PlaybackEnvironment.current.shouldPreferConservativePlayback
        let layout = effectiveHomeFeedLayout
        let startIndex = HomeFeedImagePrefetchPolicy.lookaheadStartIndex(visibleIndex: visibleIndex, layout: layout)
        guard startIndex < videos.count else { return }
        let profile =
            imagePrefetchProfile ?? .fallback(for: layout, coverAspectRatio: libraryStore.videoCoverAspectRatio)
        let request = HomeFeedImageLookaheadRequest(
            feedRootBVID: imageLookaheadFeedRootBVID, startIndex: startIndex, profile: profile)
        guard request != imageLookaheadRequest else { return }
        imageLookaheadTask?.cancel()
        imageLookaheadRequest = request
        let concurrency = HomeFeedImagePrefetchPolicy.maximumConcurrentLoads(isConservative: isConservative)
        let lookaheadLimit = HomeFeedImagePrefetchPolicy.lookaheadLimit(layout: layout, isConservative: isConservative)
        let snapshotVideos = videos
        imageLookaheadTask = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(nanoseconds: HomeFeedImagePrefetchPolicy.lookaheadDebounceNanoseconds()) } catch {
                return
            }
            guard !Task.isCancelled else { return }
            let plan = HomeFeedImagePrefetchPlan.make(
                for: snapshotVideos, profile: profile, startIndex: startIndex, limit: lookaheadLimit)
            guard !plan.coverSources.isEmpty, !Task.isCancelled else {
                if let self, self.imageLookaheadRequest == request {
                    self.imageLookaheadTask = nil
                }
                return
            }
            await RemoteImageCache.shared.prefetch(
                plan.coverSources, targetPixelSize: plan.coverTargetPixelSize, maximumConcurrentLoads: concurrency)
            guard !Task.isCancelled, let self, self.imageLookaheadRequest == request else { return }
            self.imageLookaheadTask = nil
        }
    }
    nonisolated static func normalizedPlaybackPreloadInitialDelay(_ initialDelay: TimeInterval) -> TimeInterval {
        max(0.04, initialDelay)
    }
    func schedulePlaybackPreload(for videos: [VideoItem], initialDelay: TimeInterval) {
        playbackPreloadTask?.cancel()
        guard !videos.isEmpty, !PlaybackEnvironment.current.shouldPreferConservativePlayback else {
            playbackPreloadTask = nil
            return
        }
        let preferredQuality = libraryStore.effectivePreferredVideoQuality
        let cdnPreference = libraryStore.effectivePlaybackCDNPreference
        let accountScope = PlaybackAccountScopeIdentity.make(
            libraryStore: libraryStore, sessionStore: api.sessionStore)
        playbackPreloadTask = Task(priority: .utility) { [api, cdnPreference, accountScope] in
            let startupDelay = Self.normalizedPlaybackPreloadInitialDelay(initialDelay)
            try? await Task.sleep(nanoseconds: UInt64(startupDelay * 1_000_000_000))
            let fgDelay = await ResourceLoadingForegroundPriorityGate.shared.backgroundDelayNanoseconds(for: .home)
            if fgDelay > 0 { try? await Task.sleep(nanoseconds: fgDelay) }
            while HomeScrollActivity.shared.isScrolling, !Task.isCancelled {
                await HomeScrollActivity.shared.waitUntilIdle()
            }
            guard !Task.isCancelled,
                let video = videos.first(where: { !$0.bvid.isEmpty && !$0.bvid.hasPrefix("av") && !$0.isPGCEpisode })
            else { return }
            if MacReferencePlaybackMode.isEnabled {
                api.macReferenceCoordinator.preloadSpeculative(video,preferredQuality:preferredQuality,cdnPreference:cdnPreference,
                    expectedAccountScope:accountScope,intent:.visibleCandidate,source:"homeInitial",sequential:true)
            } else {
                await VideoPreloadCenter.shared.preloadSpeculativeStartup(
                    video, api: api, preferredQuality: preferredQuality, cdnPreference: cdnPreference,
                    intent: .visibleCandidate, expectedAccountScope: accountScope, source: "homeInitial")
            }
        }
    }
    private func resetImageLookaheadIfNeeded(for videos: [VideoItem]) {
        let rootBVID = videos.first?.bvid ?? ""
        guard rootBVID != imageLookaheadFeedRootBVID else { return }
        imageLookaheadTask?.cancel()
        imageLookaheadTask = nil
        imageLookaheadRequest = nil
        imageLookaheadFeedRootBVID = rootBVID
    }
}

@MainActor final class HomeScrollActivity {
    static let shared = HomeScrollActivity()

    private var scrollingPages: Set<UUID> = []
    private var idleWaiters: [UUID: AsyncStream<Void>.Continuation] = [:]
    var isScrolling: Bool { !scrollingPages.isEmpty }

    func waitUntilIdle() async {
        guard isScrolling, !Task.isCancelled else { return }
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        idleWaiters[id] = continuation
        defer { idleWaiters[id] = nil }
        await withTaskCancellationHandler {
            for await _ in stream {}
        } onCancel: {
            continuation.finish()
        }
    }

    func update(page: UUID, isScrolling: Bool) {
        if isScrolling {
            scrollingPages.insert(page)
        } else if scrollingPages.remove(page) != nil, scrollingPages.isEmpty {
            let waiters = idleWaiters.values
            idleWaiters.removeAll()
            for waiter in waiters { waiter.finish() }
        }
    }
}

@MainActor final class HomeFeedPreloadActions {
    private struct StableCandidate {
        let video: VideoItem
        let index: Int
    }
    private static let pressPreloadCooldownSeconds: TimeInterval = 2.0
    private var pressedPreloadTimestamps = [String: TimeInterval]()
    private var stableVisibleCandidates = [String: StableCandidate]()
    private var stableVisibleBudget = StableVisiblePreloadBudget()
    private var stableVisiblePreloadTask: Task<Void, Never>?
    private var stableVisibleSelection = StableVisiblePreloadSelection<String>()
    private var stableVisibleFeedRootBVID = ""
    private var latestContext: HomeFeedPreloadContext?
    private var speculativeOwner = UUID()
    // Only standalone navigation owns this admission. RootTab owns its routed taps.
    private let localPlaybackDemandGate = RecentPlaybackPreloadGate()
    private let scrollActivityID = UUID()
    private var isScrolling = false
    private var participatesInHomeScrollActivity = false
    private let sourcePrefix: String
    private var unconfirmedPressTask: Task<Void, Never>?
    private(set) var isPaused: Bool
    init(sourcePrefix: String = "home", startsPaused: Bool = false) {
        self.sourcePrefix = sourcePrefix
        isPaused = startsPaused
    }
    deinit {
        stableVisiblePreloadTask?.cancel()
        unconfirmedPressTask?.cancel()
        if participatesInHomeScrollActivity, isScrolling {
            Task { @MainActor [scrollActivityID] in
                HomeScrollActivity.shared.update(page: scrollActivityID, isScrolling: false)
            }
        }
    }
    func setScrollPhase(_ phase: ScrollPhase) {
        let isScrolling = phase != .idle
        guard self.isScrolling != isScrolling else { return }
        self.isScrolling = isScrolling
        if isScrolling { cancelStableVisiblePreload() }
        publishHomeScrollActivity()
        if !isScrolling, !isPaused, let latestContext {
            scheduleStableVisiblePreload(context: latestContext)
        }
    }
    func setHomeScrollActivityEnabled(_ enabled: Bool) {
        guard participatesInHomeScrollActivity != enabled else { return }
        participatesInHomeScrollActivity = enabled
        publishHomeScrollActivity()
    }
    private func publishHomeScrollActivity() {
        HomeScrollActivity.shared.update(
            page: scrollActivityID, isScrolling: participatesInHomeScrollActivity && isScrolling)
    }
    func pauseVisiblePreload(preserving bvid: String? = nil) {
        guard !isPaused else { return }
        isPaused = true
        cancelStableVisiblePreload()
        unconfirmedPressTask?.cancel()
        unconfirmedPressTask = nil
        if sourcePrefix == "home" || sourcePrefix == "dailyPicks" || sourcePrefix == "dynamic" {
            let retired = speculativeOwner
            speculativeOwner = UUID()
            if MacReferencePlaybackMode.isEnabled {latestContext?.api.macReferenceCoordinator.cancelSpeculative(ownedBy:retired,preserving:bvid)}
            else{Task { await VideoPreloadCenter.shared.cancelOrdinarySpeculation(ownedBy: retired, preserving: bvid) }}
        }
    }
    func invalidateDailyPicksVisibility(eligibleBVIDs: Set<String>, context: HomeFeedPreloadContext,
        resetsBudget: Bool) {
        // Reuse still-mounted rows but never carry the old page's admitted speculation.
        pauseVisiblePreload()
        stableVisibleCandidates = stableVisibleCandidates.filter { eligibleBVIDs.contains($0.key) }
        stableVisibleBudget.invalidate(resetsBudget: resetsBudget)
        if resetsBudget { pressedPreloadTimestamps.removeAll() }
        latestContext = context
        // The view rechecks active/path/scope before resuming.
    }
    func resumeVisiblePreloadIfNeeded(context: HomeFeedPreloadContext? = nil) {
        localPlaybackDemandGate.cancelAdmission()
        isPaused = false
        if let context {
            latestContext = context
        }
        guard let activeContext = context ?? latestContext else { return }
        scheduleStableVisiblePreload(context: activeContext)
    }
    func beginPressedPreloadIfNeeded(for video: VideoItem, context: HomeFeedPreloadContext,
        intent: PlaybackEntryIntent = .pressedCandidate) {
        guard intent != .visibleCandidate else { return }
        let confirmed = !intent.isSpeculative
        let bvid = video.bvid
        guard !bvid.isEmpty, !bvid.hasPrefix("av"),
            confirmed || (!isPaused && !PlaybackEnvironment.current.shouldPreferConservativePlayback && !video.isPGCEpisode)
        else { return }
        let now = CACurrentMediaTime()
        if !confirmed, let lastPressedAt = pressedPreloadTimestamps[bvid],
            now - lastPressedAt < Self.pressPreloadCooldownSeconds
        {
            return
        }
        if pressedPreloadTimestamps.count >= 64 {
            pressedPreloadTimestamps = pressedPreloadTimestamps.filter {
                now - $0.value < Self.pressPreloadCooldownSeconds * 2
            }
        }
        pressedPreloadTimestamps[bvid] = now
        let accountScope = context.accountScope ?? PlaybackAccountScopeIdentity.make(
            libraryStore: context.api.libraryStore, sessionStore: context.api.sessionStore)
        let owner = speculativeOwner
        let prefix = sourcePrefix
        cancelStableVisiblePreload()
        if confirmed {
            unconfirmedPressTask?.cancel()
            unconfirmedPressTask = nil
            let identity = RootPlaybackDemandFence.Identity(bvid: bvid, cid: video.cid,
                accountScope: accountScope, quality: context.preferredQuality, cdnKey: context.cdnPreference.cacheKey)
            let historyRequest = context.api.cloudHistoryReadRequest()
            _ = localPlaybackDemandGate.admit(identity: identity) { lease in
                await VideoPreloadCenter.shared.admitRootPlaybackDemand(video, api: context.api,
                    preferredQuality: context.preferredQuality, cdnPreference: context.cdnPreference,
                    historyRequest: historyRequest, accountScope: accountScope, lease: lease,
                    source: "\(prefix)Commit")
            }
        } else {
            unconfirmedPressTask?.cancel()
            unconfirmedPressTask = Task(priority: intent.priority) {
                guard !Task.isCancelled else { return }
                if MacReferencePlaybackMode.isEnabled {
                    context.api.macReferenceCoordinator.preloadSpeculative(video,preferredQuality:context.preferredQuality,
                        cdnPreference:context.cdnPreference,expectedAccountScope:accountScope,intent:intent,
                        source:"\(prefix)Press",owner:owner)
                }else{
                    await VideoPreloadCenter.shared.preloadSpeculativeStartup(video, api: context.api,
                        preferredQuality: context.preferredQuality, cdnPreference: context.cdnPreference,
                        intent: intent, expectedAccountScope: accountScope, source: "\(prefix)Press", speculationOwner: owner)
                }
            }
        }
    }
    /// Dynamic uses the actual feed item identity, which need not be a video.
    /// Replacing the feed retires only this view's pending speculative owner.
    func replaceVisibleFeedRoot(_ root:String){
        guard stableVisibleFeedRootBVID != root else{return}
        let retired=speculativeOwner;speculativeOwner=UUID()
        cancelStableVisiblePreload();stableVisibleCandidates.removeAll()
        stableVisibleBudget.invalidate(resetsBudget:true);pressedPreloadTimestamps.removeAll()
        if MacReferencePlaybackMode.isEnabled{latestContext?.api.macReferenceCoordinator.cancelSpeculative(ownedBy:retired)}
        else{Task{await VideoPreloadCenter.shared.cancelOrdinarySpeculation(ownedBy:retired)}}
        stableVisibleFeedRootBVID=root;latestContext=nil
    }
    func recordVisibleCard(_ video: VideoItem, index: Int, context: HomeFeedPreloadContext) {
        let bvid = video.bvid
        guard !bvid.isEmpty else { return }
        if sourcePrefix == "home", index == 0, stableVisibleFeedRootBVID != bvid {
            cancelStableVisiblePreload()
            stableVisibleCandidates.removeAll()
            stableVisibleBudget.invalidate(resetsBudget: true)
            stableVisibleFeedRootBVID = bvid
            latestContext = nil
        }
        guard !bvid.hasPrefix("av"), !video.isPGCEpisode else { return }
        stableVisibleCandidates[bvid] = StableCandidate(video: video, index: index)
        latestContext = context
        guard !isPaused else { return }
        scheduleStableVisiblePreload(context: context)
    }
    func recordCardDisappearance(_ video: VideoItem) {
        guard !video.bvid.isEmpty else { return }
        stableVisibleCandidates.removeValue(forKey: video.bvid)
        if !isPaused {
            let owner = speculativeOwner
            Task { [weak self] in
                guard let self, !self.isPaused, self.speculativeOwner == owner,
                    self.stableVisibleCandidates[video.bvid] == nil else { return }
                if MacReferencePlaybackMode.isEnabled{self.latestContext?.api.macReferenceCoordinator.cancelSpeculative(for:video.bvid,owner:owner)}
                else{await VideoPreloadCenter.shared.cancelOrdinarySpeculation(for:video.bvid,owner:owner)}
            }
        }
        guard !isPaused else {
            cancelStableVisiblePreload()
            return
        }
        if let context = latestContext, !stableVisibleCandidates.isEmpty {
            scheduleStableVisiblePreload(context: context)
        } else {
            cancelStableVisiblePreload()
        }
    }
    private func scheduleStableVisiblePreload(context: HomeFeedPreloadContext) {
        guard !isPaused, !isScrolling else { return }
        if let waiting=stableVisibleSelection.awaitingCompletion {
            if stableVisibleCandidates[waiting.key] != nil{return}
            cancelStableVisiblePreload()
        }
        let ranked=StableVisiblePreloadWindow.topTwo(stableVisibleCandidates.values.sorted {
            $0.index==$1.index ? $0.video.bvid<$1.video.bvid : $0.index<$1.index
        }.map{ $0.video.bvid })
        let candidate=ranked.first(where:{stableVisibleBudget.canRecord($0)}).flatMap{stableVisibleCandidates[$0]}
        guard !PlaybackEnvironment.current.shouldPreferConservativePlayback,
            let candidate
        else {
            cancelStableVisiblePreload()
            return
        }
        let candidateBVID = candidate.video.bvid
        guard let ticket = stableVisibleSelection.select(candidateBVID) else { return }
        stableVisiblePreloadTask?.cancel()
        let feedRootBVID = stableVisibleFeedRootBVID
        let owner = speculativeOwner
        let prefix = sourcePrefix
        let sourcePreference=PlaybackStreamSourcePreference.stored()
        let settingsScope = context.api.libraryStore.currentPlaybackCDNProbeSettingsConfigToken
        let networkGeneration = NetworkPathSnapshot.shared.networkGeneration
        let accountScope = context.accountScope ?? PlaybackAccountScopeIdentity.make(
            libraryStore: context.api.libraryStore, sessionStore: context.api.sessionStore)
        stableVisiblePreloadTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: StableVisiblePreloadBudget.dwellNanoseconds)
            guard !Task.isCancelled, let self else { return }
            var advance=false
            @MainActor func ownsSelection() -> Bool {
                !Task.isCancelled && !self.isPaused && !self.isScrolling && self.speculativeOwner == owner
                    && self.stableVisibleSelection.owns(ticket) && self.stableVisibleFeedRootBVID == feedRootBVID
                    && self.stableVisibleCandidates[candidateBVID] != nil
                    && NetworkPathSnapshot.shared.networkGeneration == networkGeneration
                    && context.api.libraryStore.currentPlaybackCDNProbeSettingsConfigToken == settingsScope
                    && DailyPicksPreloadLifecycle.mayAdmit(cancelled:Task.isCancelled,owner:owner,liveOwner:self.speculativeOwner,
                        active:!self.isPaused,currentScope:PlaybackAccountScopeIdentity.make(libraryStore:context.api.libraryStore,sessionStore:context.api.sessionStore),
                        requestedScope:accountScope,currentQuality:context.api.libraryStore.effectivePreferredVideoQuality,
                        requestedQuality:context.preferredQuality,currentCDN:context.api.libraryStore.effectivePlaybackCDNPreference.cacheKey,
                        requestedCDN:context.cdnPreference.cacheKey)
            }
            defer {
                if self.speculativeOwner == owner,
                    self.stableVisibleSelection.finish(ticket) {
                    self.stableVisiblePreloadTask = nil
                    if advance,!Task.isCancelled,let live=self.latestContext{self.scheduleStableVisiblePreload(context:live)}
                }
            }
            if prefix=="dynamic"{
                let delay=await ResourceLoadingForegroundPriorityGate.shared.backgroundDelayNanoseconds(for:.dynamic)
                if delay>0{do{try await Task.sleep(nanoseconds:delay)}catch{return}}
            }
            guard ownsSelection(), !PlaybackEnvironment.current.shouldPreferConservativePlayback,
                PlaybackStreamSourcePreference.stored()==sourcePreference else { return }
            guard self.stableVisibleBudget.canRecord(candidateBVID),
                self.stableVisibleSelection.markAwaitingCompletion(ticket) else { return }
            PlayerMetricsLog.logger.info("preloadCandidateV1 phase=eligible source=\(prefix, privacy:.public) bvid=\(candidateBVID, privacy:.public) ticket=\(ticket.id.uuidString, privacy:.public) rank=\((ranked.firstIndex(of:candidateBVID) ?? 0)+1, privacy:.public)")
            let outcome:StartupSpeculativeAdmission
            if MacReferencePlaybackMode.isEnabled{
                outcome=context.api.macReferenceCoordinator.preloadSpeculative(candidate.video,preferredQuality:context.preferredQuality,
                    cdnPreference:context.cdnPreference,expectedAccountScope:accountScope,intent:.visibleCandidate,
                    source:"\(prefix)Visible",owner:owner,sequential:true)
            }else{
                outcome=await VideoPreloadCenter.shared.preloadSpeculativeStartup(
                    candidate.video, api: context.api, preferredQuality: context.preferredQuality,
                    cdnPreference: context.cdnPreference, intent: .visibleCandidate, expectedAccountScope: accountScope,
                    source: "\(prefix)Visible", speculationOwner: owner,sequential:true,admissionID:ticket.id)
            }
            // The actor may have admitted real network work just before a
            // cancellation. Account for it within the same feed owner even
            // when the visible ticket is no longer current.
            if outcome == .admitted, self.speculativeOwner == owner,
                self.stableVisibleFeedRootBVID == feedRootBVID {
                self.stableVisibleBudget.recordAdmission(outcome,for:candidateBVID)
            }
            guard ownsSelection() else{return}
            if outcome != .admitted {
                self.stableVisibleBudget.recordAdmission(outcome,for:candidateBVID)
            }
            // Cooling candidates are skipped, never drained; a decline does not
            // prevent advancing to the next eligible visible candidate.
            if outcome == .declined {
                advance=true
                return
            }
            let completed:Bool
            if MacReferencePlaybackMode.isEnabled{
                completed=await context.api.macReferenceCoordinator.awaitSpeculativeReady(candidate.video,owner:owner,
                    expectedAccountScope:accountScope,preferredQuality:context.preferredQuality,cdnPreference:context.cdnPreference)
            }else{
                completed=await VideoPreloadCenter.shared.awaitVisibleSpeculationReady(candidate.video,owner:owner,
                    expectedAccountScope:accountScope,preferredQuality:context.preferredQuality,cdnPreference:context.cdnPreference)
            }
            guard ownsSelection() else{return}
            self.stableVisibleBudget.recordCompletion(for:candidateBVID,completed:completed)
            PlayerMetricsLog.logger.info("preloadCandidateV1 phase=\(completed ? "ready":"finished",privacy:.public) reason=\(completed ? "published":"unavailable",privacy:.public) source=\(prefix,privacy:.public) bvid=\(candidateBVID,privacy:.public) ticket=\(ticket.id.uuidString,privacy:.public)")
            advance=PlaybackStreamSourcePreference.stored()==sourcePreference
        }
    }
    private func cancelStableVisiblePreload() {
        // Bump cooldown synchronously while this ticket is still owned. A later
        // cancellation callback must never update a replacement ticket.
        if let waiting = stableVisibleSelection.awaitingCompletion {
            stableVisibleBudget.recordCompletion(for: waiting.key, completed: false)
        }
        stableVisiblePreloadTask?.cancel()
        stableVisiblePreloadTask = nil
        stableVisibleSelection.clear()
    }
}
