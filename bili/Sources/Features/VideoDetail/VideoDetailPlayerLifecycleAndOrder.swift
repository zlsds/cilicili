import Foundation
import UIKit

nonisolated enum VideoDetailTransitionCoverResolver {
    private struct CandidateCacheKey: Hashable {
        let normalizedURL: String
        let prefersConservativePlayback: Bool
        let displayScaleMilli: Int
    }
    private struct CachedHitKey: Hashable {
        let storeID: ObjectIdentifier
        let normalizedURL: String
        let prefersConservativePlayback: Bool
        let displayScaleMilli: Int
    }
    private struct CachedHitEntry {
        let url: URL
        let pixelSize: Int
    }
    private final class MemoCache: @unchecked Sendable {
        private let lock = NSLock()
        private let maxEntries = 64
        private var candidateURLs: [CandidateCacheKey: [URL]] = [:]
        private var candidateOrder: [CandidateCacheKey] = []
        private var hitHints: [CachedHitKey: CachedHitEntry] = [:]
        private var hitOrder: [CachedHitKey] = []

        func candidates(for key: CandidateCacheKey) -> [URL]? {
            lock.lock()
            defer { lock.unlock() }
            return candidateURLs[key]
        }
        func storeCandidates(_ urls: [URL], for key: CandidateCacheKey) {
            lock.lock()
            candidateURLs[key] = urls
            candidateOrder.removeAll { $0 == key }
            candidateOrder.append(key)
            while candidateOrder.count > maxEntries {
                let evicted = candidateOrder.removeFirst()
                candidateURLs.removeValue(forKey: evicted)
            }
            lock.unlock()
        }
        func hitHint(for key: CachedHitKey) -> CachedHitEntry? {
            lock.lock()
            defer { lock.unlock() }
            return hitHints[key]
        }
        func storeHitHint(_ entry: CachedHitEntry, for key: CachedHitKey) {
            lock.lock()
            hitHints[key] = entry
            hitOrder.removeAll { $0 == key }
            hitOrder.append(key)
            while hitOrder.count > maxEntries {
                let evicted = hitOrder.removeFirst()
                hitHints.removeValue(forKey: evicted)
            }
            lock.unlock()
        }
        func removeHitHint(for key: CachedHitKey) {
            lock.lock()
            hitHints.removeValue(forKey: key)
            hitOrder.removeAll { $0 == key }
            lock.unlock()
        }
    }
    private static let memoCache = MemoCache()

    private static func memoizedCandidateCoverURLs(
        normalized: String,
        prefersConservativePlayback: Bool,
        displayScale: CGFloat
    ) -> [URL] {
        let scaleKey = Int((max(displayScale, 1) * 1000).rounded())
        let key = CandidateCacheKey(
            normalizedURL: normalized,
            prefersConservativePlayback: prefersConservativePlayback,
            displayScaleMilli: scaleKey)
        if let existing = memoCache.candidates(for: key) {
            return existing
        }
        let built = buildCandidateCoverURLs(
            normalized: normalized,
            prefersConservativePlayback: prefersConservativePlayback,
            displayScale: displayScale)
        memoCache.storeCandidates(built, for: key)
        return built
    }

    static func candidateCoverURLs(
        for rawPic: String?,
        prefersConservativePlayback: Bool = PlaybackEnvironment.current.shouldPreferConservativePlayback,
        displayScale: CGFloat = 3
    ) -> [URL] {
        guard let normalized = rawPic?.normalizedBiliURL(), !normalized.isEmpty else { return [] }
        return memoizedCandidateCoverURLs(
            normalized: normalized,
            prefersConservativePlayback: prefersConservativePlayback,
            displayScale: displayScale)
    }

    private static func buildCandidateCoverURLs(
        normalized: String,
        prefersConservativePlayback: Bool,
        displayScale: CGFloat
    ) -> [URL] {
        let primaryWidth = prefersConservativePlayback ? 480 : 720
        let primaryHeight = Int((Double(primaryWidth) * 9.0 / 16.0).rounded())
        let scale = max(displayScale, 1)
        var candidates: [String] = [
            // Exact transition cover size
            normalized.biliCoverThumbnailURL(width: primaryWidth, height: primaryHeight),
            // Double-column (#crop-178) & common card/related variants
            normalized.biliCoverThumbnailURL(width: 480, height: 270),
            normalized.biliCoverThumbnailURL(width: 672, height: 378),
            normalized.biliCoverThumbnailURL(width: 360, height: 203),
            normalized.biliCoverThumbnailURL(width: 960, height: 540),
        ]
        // Cover all persisted Home layouts & VideoCoverAspectRatio crops (16:9, 16:10, 4:3,
        // including bordered single-column compactRowCoverSize such as 432x240 #crop-180).
        for ratio in VideoCoverAspectRatio.allCases {
            candidates.append(
                normalized.biliCoverThumbnailURL(
                    fitting: CGSize(width: 160, height: 160 * ratio.heightToWidthRatio),
                    scale: scale, maximumPixelLength: 480))
            candidates.append(
                normalized.biliCoverThumbnailURL(
                    fitting: ratio.compactRowCoverSize, scale: scale, maximumPixelLength: 480))
            candidates.append(
                normalized.biliCoverThumbnailURL(
                    fitting: CGSize(width: 240, height: 240 * ratio.heightToWidthRatio),
                    scale: scale, maximumPixelLength: 720))
        }
        candidates.append(contentsOf: [
            // Single-column (#fit) variants
            normalized.biliImageThumbnailURL(maxSide: primaryWidth),
            normalized.biliImageThumbnailURL(maxSide: 720),
            normalized.biliImageThumbnailURL(maxSide: 480),
            normalized.biliImageThumbnailURL(maxSide: 672),
            // Bordered home feed legacy variants (#crop-160 / #crop-159)
            normalized.biliCoverThumbnailURL(width: 480, height: 300),
            normalized.biliCoverThumbnailURL(width: 420, height: 264),
            // Normalized source fallback
            normalized,
        ])
        // Also cover the default scale-fitted single-column home profile (240x135)
        let scaledFit = normalized.biliImageThumbnailURL(
            fitting: CGSize(width: 240, height: 135), scale: scale, maximumPixelLength: 720)
        candidates.insert(scaledFit, at: min(1, candidates.count))
        var seen = Set<String>()
        var urls: [URL] = []
        urls.reserveCapacity(candidates.count)
        for candidate in candidates {
            guard let url = URL(string: candidate), seen.insert(candidate).inserted else { continue }
            urls.append(url)
        }
        return urls
    }

    static func cachedTransitionCover(
        for rawPic: String?,
        memoryStore: RemoteImageDecodedMemoryStore = .shared,
        prefersConservativePlayback: Bool = PlaybackEnvironment.current.shouldPreferConservativePlayback,
        displayScale: CGFloat = 3
    ) -> (image: UIImage, url: URL)? {
        guard let normalized = rawPic?.normalizedBiliURL(), !normalized.isEmpty else { return nil }
        let scaleKey = Int((max(displayScale, 1) * 1000).rounded())
        let hitKey = CachedHitKey(
            storeID: ObjectIdentifier(memoryStore),
            normalizedURL: normalized,
            prefersConservativePlayback: prefersConservativePlayback,
            displayScaleMilli: scaleKey)
        let hint = memoCache.hitHint(for: hitKey)
        if let hint,
            let image = memoryStore.image(for: hint.url, scale: displayScale, targetPixelSize: hint.pixelSize)
        {
            return (image, hint.url)
        }
        let candidates = memoizedCandidateCoverURLs(
            normalized: normalized,
            prefersConservativePlayback: prefersConservativePlayback,
            displayScale: displayScale)
        guard !candidates.isEmpty else { return nil }
        let probePixelSizes: [Int] = prefersConservativePlayback ? [480, 360, 720] : [720, 480, 360]
        for candidate in candidates {
            for pixelSize in probePixelSizes {
                if let image = memoryStore.image(for: candidate, scale: displayScale, targetPixelSize: pixelSize) {
                    memoCache.storeHitHint(CachedHitEntry(url: candidate, pixelSize: pixelSize), for: hitKey)
                    return (image, candidate)
                }
            }
        }
        if hint != nil {
            memoCache.removeHitHint(for: hitKey)
        }
        return nil
    }

    static func resolvedTransitionCoverURL(
        for rawPic: String?,
        memoryStore: RemoteImageDecodedMemoryStore = .shared,
        prefersConservativePlayback: Bool = PlaybackEnvironment.current.shouldPreferConservativePlayback,
        displayScale: CGFloat = 3
    ) -> URL? {
        if let hit = cachedTransitionCover(
            for: rawPic, memoryStore: memoryStore, prefersConservativePlayback: prefersConservativePlayback,
            displayScale: displayScale)
        {
            return hit.url
        }
        guard let cover = rawPic?.normalizedBiliURL(), !cover.isEmpty else { return nil }
        let width = prefersConservativePlayback ? 480 : 720
        let height = Int((Double(width) * 9.0 / 16.0).rounded())
        return URL(string: cover.biliCoverThumbnailURL(width: width, height: height)) ?? URL(string: cover)
    }
}

@MainActor final class RelatedVideoSuspendedPlaybackRegistry {
    static let shared = RelatedVideoSuspendedPlaybackRegistry()
    private struct WeakEntry {
        let id: ObjectIdentifier
        weak var viewModel: VideoDetailViewModel?
    }
    private let maxSuspendedCount = 1
    private var entries: [WeakEntry] = []
    func registerSuspended(_ viewModel: VideoDetailViewModel) {
        let targetID = ObjectIdentifier(viewModel)
        entries.removeAll { $0.viewModel == nil || $0.id == targetID }
        entries.append(WeakEntry(id: targetID, viewModel: viewModel))
        while entries.count > maxSuspendedCount {
            entries.removeFirst().viewModel?.evictSuspendedPlayerForDeepNavigationStack()
        }
    }
    func unregister(_ viewModel: VideoDetailViewModel) {
        let targetID = ObjectIdentifier(viewModel)
        entries.removeAll { $0.viewModel == nil || $0.id == targetID }
    }
    func reset() { entries.removeAll() }
}

/// Per-page logical intent only: no signed URL or new cache/TTL.
struct EvictedNavigationPlaybackIntent {
    let bvid: String
    let cid: Int?
    let scope: PlaybackSourceContextScope
    let rate: BiliPlaybackRate?
    let quality: Int?
    let codec: String?
    let dynamicRange: BiliVideoDynamicRange?
    let resolution, frameRate: String?

    func matchesPage(bvid: String, cid: Int?, scope: PlaybackSourceContextScope) -> Bool {
        self.bvid == bvid && self.cid == cid && self.scope.accountScope == scope.accountScope
    }

    func matchesRendition(_ variant: PlayVariant) -> Bool {
        variant.isPlayable && variant.quality == quality && variant.codec == codec
            && variant.dynamicRange == dynamicRange && variant.resolution == resolution && variant.frameRate == frameRate
    }
}

nonisolated struct StartupPlayerLaunchProvenance: Equatable, Sendable {
    let playerTap: StartupTapIntent
    let playerBVID: String
    let playerCID: Int
    let playerGeneration: UInt64
    let playURLGeneration: Int
    let playURLLoadStartTime: CFTimeInterval?
    let navigationLifecycleGeneration: UInt64
    let isOffline: Bool
    let isAudioOnly: Bool
    let engine: StartupLaunchEngineMarker

    static func accepts(
        provenance: Self?,
        currentBVID: String,
        currentCID: Int?,
        currentTapID: UUID?,
        currentPlayerGeneration: UInt64,
        currentPlayURLGeneration: Int,
        currentPlayURLLoadStartTime: CFTimeInterval?,
        currentNavigationGeneration: UInt64,
        isPlaybackInvalidatedForNavigation: Bool,
        isCurrentAudioOnly: Bool,
        isCurrentOffline: Bool
    ) -> Bool {
        guard let provenance,
              !isPlaybackInvalidatedForNavigation,
              !provenance.isOffline,
              !provenance.isAudioOnly,
              !isCurrentOffline,
              !isCurrentAudioOnly,
              currentBVID == provenance.playerBVID,
              currentCID == provenance.playerCID,
              currentTapID == provenance.playerTap.id,
              currentPlayerGeneration == provenance.playerGeneration,
              currentPlayURLGeneration == provenance.playURLGeneration,
              currentPlayURLLoadStartTime == provenance.playURLLoadStartTime,
              currentNavigationGeneration == provenance.navigationLifecycleGeneration
        else { return false }
        return true
    }
}

extension VideoDetailViewModel {
    func acceptsStartupCallback(provenance: StartupPlayerLaunchProvenance?) -> Bool {
        guard let provenance,
              StartupPlayerLaunchProvenance.accepts(
                  provenance: provenance,
                  currentBVID: detail.bvid,
                  currentCID: selectedCID,
                  currentTapID: startupTapIntent?.id,
                  currentPlayerGeneration: startupPlayerGeneration,
                  currentPlayURLGeneration: startupPlayURLGeneration,
                  currentPlayURLLoadStartTime: playURLLoadStartTime,
                  currentNavigationGeneration: navigationLifecycleGeneration,
                  isPlaybackInvalidatedForNavigation: isPlaybackInvalidatedForNavigation,
                  isCurrentAudioOnly: playbackContentMode == .audioOnly,
                  isCurrentOffline: lastPlayURLSource == "offline")
        else { return false }
        return StartupTapMeasurementLedger.shared.matches(
            provenance.playerTap,
            bvid: provenance.playerBVID,
            cid: provenance.playerCID)
    }
    func updateStablePlayerViewModelIfNeeded(
        resumeTimeOverride: TimeInterval? = nil, shouldResumePlayback: Bool? = nil,
        playbackRateOverride: BiliPlaybackRate? = nil, preservesPreviousPlayerUntilFirstFrame: Bool = false,
        usesSeamlessPlaybackHandoff: Bool = false, audioControlsOverride: PlaybackRecoveryLoad.AudioControls? = nil,
        foregroundGrant: SharedForegroundStartupGrant? = nil
    ) {
        guard !isPlaybackInvalidatedForNavigation else { return }
        guard let variant = selectedPlayVariant, variant.isPlayable else {
            finishPlaybackStartupWaiters(with: nil)
            stopAndClearStablePlayer()
            return
        }
        normalizeVideoListenMode(for: variant)
        let identity = playerIdentity(for: variant)
        if stablePlayerIdentity == identity {
            if let resumeTimeOverride {
                updateResumeDiagnostics(
                    source: resumeSourceTitle(for: "stableIdentityResume"), targetTime: resumeTimeOverride,
                    cid: selectedCID, status: "同一播放器，准备应用", reason: "播放器身份未变化")
                applyResumeTimeToCurrentPlayerIfPossible(
                    resumeTimeOverride, reason: "stableIdentityResume", shouldResumePlayback: shouldResumePlayback,
                    playbackRateOverride: playbackRateOverride)
            }
            return
        }
        let previousPlayer = stablePlayerViewModel
        let playbackHandoffSource = usesSeamlessPlaybackHandoff ? previousPlayer : nil
        let resumeCandidate = playbackResumeCandidate(
            resumeTimeOverride: resumeTimeOverride, localResumeTime: currentPlaybackResumeTime())
        let resumeTime = resumeCandidate.time
        let shouldAutoplay = shouldResumePlayback ?? currentPlaybackIntent()
        let playbackRate = playbackRateOverride ?? previousPlayer?.playbackRate ?? .x10
        if preservesPreviousPlayerUntilFirstFrame {
            beginPlaybackTransition(from: previousPlayer, keepsPlaybackActive: playbackHandoffSource != nil)
        } else {
            previousPlayer?.stop(reason: .replacedByAnotherPlayer)
            clearPlaybackTransitionPlayer()
        }
        stablePlayerIdentity = identity
        stablePlayerErrorCancellable = nil
        stablePlayerFirstFrameCancellable = nil
        let signpostState = PlayerMetricsLog.beginSignpostedInterval(
            "PlayerCreate", message: "bvid=\(detail.bvid) cid=\(selectedCID ?? 0) q=\(variant.quality)")
        var signpostMessage = "bvid=\(detail.bvid) creating"
        defer { PlayerMetricsLog.endSignpostedInterval("PlayerCreate", signpostState, message: signpostMessage) }
        recordHLSVideoVariantPlan(startupVariant: variant, alternateVideoRenditions: [])
        let createdPlayer = makeStablePlayerViewModel(
            variant: variant, alternateVideoRenditions: [], resumeTime: resumeTime,
            foregroundGrant: shouldAutoplay && previousPlayer == nil ? foregroundGrant : nil)
        let playerViewModel = createdPlayer.playerViewModel
        if isMacReferenceRoute,playerViewModel.referencePlaybackContext==nil {
            playerViewModel.stop(reason:.replacedByAnotherPlayer)
            playURLState = .failed("参考后端播放器所有权已失效")
            return
        }
        guard !isPlaybackInvalidatedForNavigation else {
            playerViewModel.stop(reason: .navigation)
            return
        }
        audioControlsOverride?.apply(to: playerViewModel)
        installStablePlayerViewModel(
            playerViewModel, variant: variant, resumeCandidate: resumeCandidate, resumeTime: resumeTime,
            playbackRate: playbackRate, shouldAutoplay: shouldAutoplay, playbackHandoffSource: playbackHandoffSource,
            startupProvenance: createdPlayer.startupProvenance)
        signpostMessage = "bvid=\(detail.bvid) ready autoplay=\(shouldAutoplay)"
    }
    /// Reuse the one already prepared AV item only after actual confirmed
    /// Catalog authority and the current signed Ready producer are proved.
    /// This never issues a second API/native prepare or admits speculative audio.
    func installReferencePortraitStandby(_ entry:PortraitFeedStandbyEntry,reference:MobileMacReferencePlaybackReceipt,
        plan:MacDeclaredPlaybackPlan,wantsPlayback:Bool,rate:BiliPlaybackRate)->Bool {
        guard isMacReferenceRoute,!isPlaybackInvalidatedForNavigation,reference===macReferenceReceipt,
              reference.enginePreference == .avPlayer,reference.isCurrent(),reference.initialResumeTarget==0,
              let candidate=entry.referenceReceipt,let source=entry.referenceSource,
              entry.bvid==detail.bvid,entry.cid==selectedCID,entry.selectedVariant==plan.variant,
              reference.matchesSpeculativeStandby(candidate),entry.playerViewModel.isStandbyReady,
              !entry.playerViewModel.isTerminated,!entry.playerViewModel.isStandbyPrewarmFailed,
              let catalog=reference.catalogIfCurrent,
              let context=ReferencePlaybackContext(receipt:reference,plan:plan,securityOwner:reference.makeNativeSecurityOwner(api:api)),
              let expected=context.sourceForAVTransition(base:source,position:0,mode:.video)
        else{return false}
        let player=entry.playerViewModel,ownerID=player.referencePlaybackOwnerID
        guard context.bind(ownerID:ownerID),
              player.bindReferenceStandbyNativeItem(context:context,receipt:candidate,expectedSource:expected,ownerID:ownerID)
        else{return false}
        // Native ownership is now actual, not a speculative promise. Any
        // subsequent terminal owner invalidation must not spawn a second
        // independent playback transaction.
        guard player.promoteReferenceStandby(shouldAutoplay:wantsPlayback,playbackRate:rate) else {
            player.stop(reason:.replacedByAnotherPlayer)
            playURLState = .failed("共享预备播放器所有权已失效")
            return true
        }
        player.configureReferenceHistory(reference.historyCoordinator,catalog:catalog,movie:reference.movie,cid:reference.cid,
            mediaID:reference.id,diagnosticsOwnerID:startupDiagnosticsOwnerID,
            explicitResumeAuthorization:reference.explicitResumeAuthorization(),
            defaults:libraryStore.sharedMacReferenceCatalogAuthority().defaults,
            ownerCurrent:{[weak reference] in reference?.isCurrentScope()==true})
        guard reference.isCurrentScope(),player.validatedReferenceHistoryResumeTime(0)==0 else{
            player.stop(reason:.replacedByAnotherPlayer)
            playURLState = .failed("共享预备播放器当前进度已失效")
            return true
        }
        context.onPlanCommitted={[weak self,weak player,weak context] next in
            guard let self,let player,let context,self.stablePlayerViewModel===player,
                  self.macReferenceReceipt?.id==context.receipt.id else{return}
            self.activeMacReferencePlan=next
            self.currentPlayURLData=next.manualManifest?.data
            self.selectedPlayVariant=next.variant
            self.playVariants=[next.variant]
            if self.playbackContentMode == .audioOnly{self.synchronizeReferenceListenChoice()}
            self.stablePlayerIdentity=self.playerIdentity(for:next.variant)
            self.syncPlayerIdentityRenderStore();self.syncPlaybackRenderStore()
        }
        stablePlayerViewModel?.stop(reason:.replacedByAnotherPlayer)
        clearPlaybackTransitionPlayer()
        stablePlayerIdentity=playerIdentity(for:plan.variant)
        stablePlayerErrorCancellable=nil;stablePlayerFirstFrameCancellable=nil
        if let intent=startupTapIntent{
            StartupTapMeasurementLedger.shared.evidence(intent,values:["referenceStandby":"promoted",
                "referenceStandbyProducer":candidate.producerID.uuidString])
        }
        PlayerMetricsLog.record(.manifestStage,metricsID:detail.bvid,message:
            "backend=macReferenceShared phase=portraitStandbyPromoted owner=\(reference.id.uuidString) producer=\(candidate.producerOrder)")
        // Same actual player callback/history/controls/surface installer.
        // Prewarm time is not labeled as a fresh native startup phase.
        installStablePlayerViewModel(player,variant:plan.variant,
            resumeCandidate:.init(time:0,sourceTitle:"共享预备",reason:"同一 READY 原生媒体项",cid:reference.cid),
            resumeTime:0,playbackRate:rate,shouldAutoplay:wantsPlayback,playbackHandoffSource:nil)
        return true
    }
    func installStablePlayerViewModel(
        _ playerViewModel: PlayerStateViewModel, variant: PlayVariant, resumeCandidate: PlaybackResumeCandidate,
        resumeTime: TimeInterval, playbackRate: BiliPlaybackRate, shouldAutoplay: Bool,
        playbackHandoffSource: PlayerStateViewModel?,
        startupProvenance: StartupPlayerLaunchProvenance? = nil
    ) {
        guard !isPlaybackInvalidatedForNavigation else {
            playerViewModel.stop(reason: .navigation)
            return
        }
        configureStablePlayerStartupCallbacks(playerViewModel, startupProvenance: startupProvenance)
        playerViewModel.setPlaybackRate(playbackRate)
        playerViewModel.setPlaybackIntent(shouldAutoplay)
        playerViewModel.setInitialManualPlaybackPrompt(isAwaitingInitialManualPlayback && !shouldAutoplay)
        playerViewModel.setRelatedVideoReturnPlaybackPrompt(isAwaitingRelatedVideoReturnPlayback && !shouldAutoplay)
        stablePlayerViewModel = playerViewModel
        pendingAutomaticPlaybackIntent = nil
        pendingVideoListenPlaybackIntent = nil
        pendingPageSwitchPlaybackIntent = nil
        persistVideoListenPlaybackSession(wantsPlayback: shouldAutoplay)
        syncPlayerIdentityRenderStore()
        updateResumeDiagnostics(
            source: resumeCandidate.sourceTitle, targetTime: resumeTime > 0.25 ? resumeTime : nil,
            cid: resumeCandidate.cid, status: resumeTime > 0.25 ? "创建播放器，等待首轮 seek" : "从头播放",
            reason: resumeCandidate.reason)
        let usesMPVAutoDeclared = libraryStore.playbackEnginePreference == .mpv
            && libraryStore.playbackCDNPreference == .automatic
        let cdnPreference: PlaybackCDNPreference = usesMPVAutoDeclared
            ? .automatic
            : libraryStore.effectivePlaybackCDNPreference
        PlayerMetricsLog.record(
            .playerCreated, metricsID: detail.bvid, title: detail.title,
            message: "\(variant.title) · CDN \(cdnPreference.title)")
        if let host = variant.videoURL?.host ?? variant.audioURL?.host {
            let safeHost = MPVDeclaredAutoRoutePlan.hostOnlyLabel(host)
            PlayerMetricsLog.record(
                .network, metricsID: detail.bvid, title: detail.title,
                message: "host=\(safeHost) cdn=\(cdnPreference.rawValue) quality=\(variant.quality)")
        }
        observePlaybackErrors(playerViewModel, variant: variant)
        observeFirstFrameMetrics(playerViewModel, variant: variant, resumeCandidate: resumeCandidate)
        applySponsorBlockSegmentsToPlayer()
        scheduleSponsorBlockSegmentsAfterFirstFrame()
        if shouldAutoplay {
            if let playbackHandoffSource {
                playerViewModel.startSeamlessPlaybackHandoff(from: playbackHandoffSource)
            } else {
                playerViewModel.play()
            }
        }
    }
    private func makeStablePlayerViewModel(
        variant: PlayVariant, alternateVideoRenditions: [PlayerVideoRenditionSource], resumeTime: TimeInterval,
        forcedEngine: PlayerRenderingEngine? = nil,
        allowsStartupMeasurement: Bool = true, foregroundGrant: SharedForegroundStartupGrant? = nil
    ) -> (playerViewModel: PlayerStateViewModel, startupProvenance: StartupPlayerLaunchProvenance?) {
        startupPlayerGeneration &+= 1
        let capturedPlayerGeneration = startupPlayerGeneration
        let isAudioOnly = playbackContentMode == .audioOnly
        if isAudioOnly && isMacReferenceRoute {synchronizeReferenceListenChoice()}
        let listenAudioVariant = isAudioOnly ? resolvedVideoListenAudioVariant : nil
        let isOffline = variant.videoURL?.isFileURL == true
            || variant.audioURL?.isFileURL == true
            || lastPlayURLSource == "offline"
        if allowsStartupMeasurement, isOffline || isAudioOnly, let intent = startupTapIntent {
            StartupTapMeasurementLedger.shared.invalidate(
                intent,
                reason: isOffline ? "offlinePlayback" : "audioOnlyPlayback")
            clearStartupDiagnosticsLaunchBinding(clearLedgerSnapshot: true)
        }
        let measuredTap: StartupTapIntent? = {
            guard allowsStartupMeasurement,
                  !isPlaybackInvalidatedForNavigation,
                  let intent = startupTapIntent,
                  let cid = selectedCID, cid > 0,
                  !isAudioOnly, !isOffline,
                  StartupTapMeasurementLedger.shared.bind(intent, bvid: detail.bvid, cid: cid)
            else { return nil }
            StartupTapMeasurementLedger.shared.recordPosition(resumeTime, for: intent, owner: startupDiagnosticsOwnerID, cid: cid)
            commitPendingStartupAPIReady(for: intent, bvid: detail.bvid, cid: cid, variant: variant)
            commitPendingStartupPlayURLTrace(for: intent, bvid: detail.bvid, cid: cid, variant: variant)
            StartupTapMeasurementLedger.shared.evidence(intent, values: [
                "detailElapsedMs": detailLoadElapsedMilliseconds.map(String.init) ?? "unknown",
                "playURLElapsedMs": playURLElapsedMilliseconds.map(String.init) ?? "unknown"
            ])
            return intent
        }()
        // A resumed player keeps a passive diagnostic identity, never the cold-start
        // token consumed by decoder wakeups, speculative media and relay handoff.
        let coldTap = resumeTime <= 0.25 ? measuredTap : nil
        let resumeMeasurement: StartupResumeMeasurement? = {
            guard let tap=measuredTap, let cid=selectedCID, resumeTime > 0.25 else { return nil }
            return StartupTapMeasurementLedger.shared.beginResumeMeasurement(tap, owner:startupDiagnosticsOwnerID, cid:cid, target:resumeTime)
        }()
        let offlineCoverURL: URL? = isOffline
            ? OfflineVideoCacheStore.shared
                .completedEntry(bvid: detail.bvid, cid: selectedCID ?? detail.cid ?? 0)
                .flatMap { OfflineVideoCacheStore.shared.localCoverURL(for: $0) }
            : nil
        let playbackTitle: String = {
            guard isAudioOnly, (detail.pages?.count ?? 0) > 1,
                let part = selectedPage?.part?.trimmingCharacters(in: .whitespacesAndNewlines), !part.isEmpty
            else { return detail.title }
            return part
        }()
        #if DEBUG
            let fixtureEngine: PlayerRenderingEngine? =
                UITestVideoDetailNetworkFixture.isEnabled ? UITestPlayerRenderingEngine() : nil
        #else
            let fixtureEngine: PlayerRenderingEngine? = nil
        #endif
        var resolvedEngine = forcedEngine ?? fixtureEngine
        #if canImport(Libmpv)
            if resolvedEngine == nil, isOffline {
                let candidateSource = PlayerStreamSource(
                    metricsID: detail.bvid,
                    videoURL: isAudioOnly ? nil : variant.videoURL,
                    audioURL: listenAudioVariant?.url ?? variant.audioURL,
                    videoStream: isAudioOnly ? nil : variant.videoStream,
                    audioStream: listenAudioVariant?.stream ?? variant.audioStream,
                    alternateVideoRenditions: [],
                    referer: "",
                    httpHeaders: [:],
                    title: playbackTitle,
                    durationHint: resumeDurationHint(for: selectedCID),
                    isLiveStream: false,
                    isLiveHLS: false,
                    liveHLSFormat: nil,
                    resumeTime: resumeTime,
                    dynamicRange: isAudioOnly ? .sdr : variant.dynamicRange,
                    cdnPreference: libraryStore.effectivePlaybackCDNPreference,
                    playbackContentMode: playbackContentMode,
                    advertisedAudio: [])
                if !AVPlayerHLSBridgeEngine.canPrepareStreamSource(candidateSource) {
                    resolvedEngine = MPVPlayerRenderingEngine()
                }
            }
        #endif
        let referenceMode=isMacReferenceRoute
        let referencePlan:MacDeclaredPlaybackPlan? = {
            guard let plan=activeMacReferencePlan,
                  !isOffline,(!isAudioOnly || ReferencePlaybackContext.exactAVAudioProjection(plan:plan) != nil),
                  plan.variant==variant,plan.manualManifest?.bvid==detail.bvid,
                  plan.manualManifest?.cid==selectedCID,plan.scope.isCurrent(),
                  macReferenceReceipt?.isCurrentScope()==true else{return nil}
            return plan
        }()
        let previousReferencePlayer=stablePlayerViewModel
        let referenceContext:ReferencePlaybackContext? = referencePlan.flatMap { plan in
            guard let receipt=macReferenceReceipt else{return nil}
            if let previous=previousReferencePlayer,let context=previous.referencePlaybackContext,
               context.receipt.id==receipt.id,context.owns(ownerID:previous.referencePlaybackOwnerID),
               MacEarlyAudioRefreshOwnership.matchesPlanIdentity(context.currentPlan,plan,compatibility:plan.usesAudioCompatibilityFallback) {
                return context
            }
            let securityOwner=receipt.makeNativeSecurityOwner(api:api)
            return ReferencePlaybackContext(receipt:receipt,plan:plan,securityOwner:securityOwner)
        }
        if referenceMode {
            // Decoder choice is an OS adapter, not a second playback backend.
            // The actual receipt captures the user setting before the request.
            // Do not automatically switch incompatible AV media to MPV: the
            // AV adapter's existing exact source/capability validation owns
            // that failure, retaining the same declaration and quality.
            let preference=referenceContext?.receipt.enginePreference ?? libraryStore.playbackEnginePreference
            if isAudioOnly || preference == .avPlayer {
                if !(resolvedEngine is AVPlayerHLSBridgeEngine){resolvedEngine=AVPlayerHLSBridgeEngine()}
            }else if !(resolvedEngine is MPVPlayerRenderingEngine),resolvedEngine != nil {
                resolvedEngine=MPVPlayerRenderingEngine()
            }
        }
        if referenceMode,let engine=resolvedEngine as? MPVPlayerRenderingEngine {engine.requireReferenceBackend()}
        func configureReferenceOwner(_ engine:MPVPlayerRenderingEngine) {
            if referenceMode{engine.requireReferenceBackend()}
        }
        let usesMPVAutoDeclared = referenceMode || (!isOffline
            && libraryStore.playbackCDNPreference == .automatic
            && (resolvedEngine is MPVPlayerRenderingEngine
                || (resolvedEngine == nil && libraryStore.playbackEnginePreference == .mpv)))
        // This method is synchronous on the admitting MainActor owner, after
        // the caller's load/context checks. Capture once before the native
        // asynchronous prepare, including AV playback that may later return to MPV.
        let capturedBackupAudioPreference = !isOffline && !isAudioOnly
            && libraryStore.playbackCDNPreference == .automatic && variant.audioStream != nil
            ? libraryStore.prefersBackupAudioURL : PlaybackAudioURLPolicy.defaultValue
        var resolvedVideoURL: URL? = isAudioOnly ? nil : variant.videoURL
        var resolvedAudioURL: URL? = listenAudioVariant?.url ?? variant.audioURL
        let resolvedCDNPreference: PlaybackCDNPreference
        func recordRegionalEvidence() {
            guard let measuredTap,let data=currentPlayURLData,
                  let sourceScope=currentPlayURLContextScope,
                  sourceScope==currentPlaybackSourceContextScope() else{return}
            StartupTapMeasurementLedger.shared.initialRegionalEvidence(measuredTap,
                values:libraryStore.currentRegionalCDNPreference.diagnosticFields(data:data,
                    videoStream:isAudioOnly ? nil:variant.videoStream,
                    audioStream:listenAudioVariant?.stream ?? variant.audioStream,
                    progressiveVideo:!isAudioOnly && variant.isProgressiveFastStart,
                    plannedVideoURL:resolvedVideoURL,plannedAudioURL:resolvedAudioURL,
                    excludeBiliMCDN:libraryStore.excludeBiliMCDN,
                    videoPolicyApplies:usesMPVAutoDeclared && !isAudioOnly,
                    audioPolicyApplies:usesMPVAutoDeclared && !libraryStore.prefersBackupAudioURL))
        }
        if usesMPVAutoDeclared {
            let hint = libraryStore.automaticPlaybackCDNHostHint()
            let scope = PlaybackCDNRouteHealthScope.current()
            let liveFailedHosts = libraryStore.liveFailedRealProbeHosts()
            let liveHealthyUPOSRescueHosts = libraryStore.liveHealthyUPOSRescueHosts()
            let failedVideoChainKey: MPVChainFailedVideoURLMemory.Key?
            let seededFailedVideoURLs: Set<URL>
            if !isAudioOnly,
               let videoStream = variant.videoStream,
               let capturedScope = currentPlayURLContextScope,
               VideoDetailPlaybackRecoveryCoordinator.canReuseDeclaredRouteForContext(
                   capturedScope: capturedScope, currentScope: currentPlaybackSourceContextScope())
            {
                let key = MPVChainFailedVideoURLMemory.Key.make(
                    bvid: detail.bvid,
                    cid: selectedCID ?? 0,
                    videoStream: videoStream,
                    accountScope: referencePlan.map{($0.accountMID.map(String.init) ?? "guest")+"|"+String($0.credentialVersion)} ?? capturedScope.accountScope,
                    networkGeneration: capturedScope.networkGeneration)
                chainFailedVideoURLMemory.validate(against: key)
                failedVideoChainKey = key
                seededFailedVideoURLs = chainFailedVideoURLMemory.urls(for: key)
            } else {
                chainFailedVideoURLMemory.clear()
                failedVideoChainKey = nil
                seededFailedVideoURLs = []
            }
            var approvedVideoPlan: MPVDeclaredAutoRoutePlan?
            if let plan=referencePlan {
                // Map the already-selected Mac plan into the native renderer
                // view of declared routes. No mobile route planner or reselection.
                let urls=plan.videoCandidates
                approvedVideoPlan=MPVDeclaredAutoRoutePlan(orderedURLs:urls,relayEligibleURLs:urls,
                    preferredHostMissing:false,declaredCount:urls.count,eligibleCount:urls.count,
                    mode:urls.count>1 ? .relayMulti:.relaySingleNoBackup,hintHost:nil,hintAgeSeconds:nil,
                    scopeSummary:MPVDeclaredAutoRoutePlan.scopeSummary(for:plan.scope))
                resolvedVideoURL=isAudioOnly ? nil:plan.variant.videoURL
                resolvedAudioURL=isAudioOnly ? listenAudioVariant?.url:plan.variant.audioURL
            }else if !referenceMode,!isAudioOnly, let videoStream = variant.videoStream {
                let rawBasePlan = MPVDeclaredAutoRoutePlan.resolve(
                    primary: URL(string: videoStream.baseURL),
                    backups: videoStream.backupPlayURLs,
                    requestedPreference: .automatic,
                    hint: hint,
                    scope: scope,
                    liveFailedHosts: liveFailedHosts,
                    liveHealthyUPOSRescueHosts: liveHealthyUPOSRescueHosts,
                    regionalPreference: libraryStore.currentRegionalCDNPreference)
                // Consult chain-scoped failed exact video URLs BEFORE selecting an anchor so a
                // previously failed basePlan.primaryURL cannot re-enter when the chosen alternate
                // is filtered out by a newer live hint/health probe.
                let basePlan = rawBasePlan.excludingFailedURLs(seededFailedVideoURLs)
                let finalPlan: MPVDeclaredAutoRoutePlan
                if let candidate = resolvedVideoURL, basePlan.orderedURLs.contains(candidate) {
                    finalPlan = basePlan.anchored(at: candidate)
                } else {
                    finalPlan = basePlan
                }
                approvedVideoPlan = finalPlan
                resolvedVideoURL = finalPlan.primaryURL
                if finalPlan.mode == .noDeclaredCandidates {
                    PlayerMetricsLog.record(
                        .manifestStage, metricsID: detail.bvid, title: detail.title,
                        message: "relayStart state=noDeclaredCandidates \(finalPlan.routeLogFields)")
                } else if finalPlan.usedAllDeclaredFailedUPOSRescue {
                    PlayerMetricsLog.record(
                        .manifestStage, metricsID: detail.bvid, title: detail.title,
                        message: "routeRescue state=uposAllDeclaredFailedRescue media=video \(finalPlan.routeLogFields)")
                }
            }
            if !referenceMode,isAudioOnly, let audioStream = listenAudioVariant?.stream ?? variant.audioStream {
                resolvedAudioURL = MPVDeclaredAutoVariantBuilder.resolveAudioURL(
                    for: audioStream,
                    hint: hint,
                    scope: scope,
                    prefersBackupAudioURL: libraryStore.prefersBackupAudioURL,
                    avoidedHosts: liveFailedHosts,
                    preferredHealthyVideoHost: nil,
                    regionalPreference: libraryStore.currentRegionalCDNPreference)
            }
            let exactFreshAudioRecheck: DASHStream? = {
                guard let request=PlaybackRecoveryLoad.request,isCurrentRecoveryLoad,
                      request.audioExhaustionScope==currentPlaybackSourceContextScope() else{return nil}
                return request.audioExhaustionStream
            }()
            let exactFailedAudioURLs:Set<URL> = {
                guard exactFreshAudioRecheck != nil,let request=PlaybackRecoveryLoad.request,isCurrentRecoveryLoad else{return []}
                return request.audioExhaustionFailedURLs
            }()
            if let mpvEngine = resolvedEngine as? MPVPlayerRenderingEngine {
                configureReferenceOwner(mpvEngine)
                mpvEngine.configureDeclaredAutoVideoPlan(approvedVideoPlan)
                mpvEngine.configureLiveAudioProbeScope(
                    failedHostsProvider: { [weak libraryStore] in
                        libraryStore?.liveFailedRealProbeHosts() ?? []
                    },
                    contextTokenProvider: { [weak libraryStore] in
                        guard let libraryStore else { return "" }
                        return "\(libraryStore.currentPlaybackCDNProbeContextKey)|\(libraryStore.currentPlaybackCDNProbeAccountScope)|\(libraryStore.currentPlaybackCDNProbeSettingsConfigToken)"
                    })
                mpvEngine.configureOneFreshAudioRecheck(previous:exactFreshAudioRecheck,scope:scope,excluded:exactFailedAudioURLs)
                mpvEngine.configureRedirectTrapCleanAlternative { [weak self] in
                    self?.cleanRedirectTrapAlternative(excluding: variant)
                }
                mpvEngine.configureFailedVideoAttemptChain(
                    key: failedVideoChainKey,
                    seededFailedURLs: seededFailedVideoURLs)
                if !referenceMode,(coldTap?.measurementOnly == false || foregroundGrant != nil),let selectedURL=resolvedVideoURL,seededFailedVideoURLs.isEmpty,
                   !isAudioOnly {
                    mpvEngine.configureVideoStartupAuthorization(makeVideoStartupAuthorizationSeed(
                        tap:coldTap,foregroundGrant:foregroundGrant,variant:variant,selectedURL:selectedURL,resumeTime:resumeTime,scope:scope))
                } else {
                    mpvEngine.configureVideoStartupAuthorization(nil)
                }
            } else if resolvedEngine == nil {
                let engine = MPVPlayerRenderingEngine(declaredAutoVideoPlan: approvedVideoPlan)
                configureReferenceOwner(engine)
                engine.configureLiveAudioProbeScope(
                    failedHostsProvider: { [weak libraryStore] in
                        libraryStore?.liveFailedRealProbeHosts() ?? []
                    },
                    contextTokenProvider: { [weak libraryStore] in
                        guard let libraryStore else { return "" }
                        return "\(libraryStore.currentPlaybackCDNProbeContextKey)|\(libraryStore.currentPlaybackCDNProbeAccountScope)|\(libraryStore.currentPlaybackCDNProbeSettingsConfigToken)"
                    })
                engine.configureOneFreshAudioRecheck(previous:exactFreshAudioRecheck,scope:scope,excluded:exactFailedAudioURLs)
                engine.configureRedirectTrapCleanAlternative { [weak self] in
                    self?.cleanRedirectTrapAlternative(excluding: variant)
                }
                engine.configureFailedVideoAttemptChain(
                    key: failedVideoChainKey,
                    seededFailedURLs: seededFailedVideoURLs)
                if !referenceMode,(coldTap?.measurementOnly == false || foregroundGrant != nil),let selectedURL=resolvedVideoURL,seededFailedVideoURLs.isEmpty,
                   !isAudioOnly {
                    engine.configureVideoStartupAuthorization(makeVideoStartupAuthorizationSeed(
                        tap:coldTap,foregroundGrant:foregroundGrant,variant:variant,selectedURL:selectedURL,resumeTime:resumeTime,scope:scope))
                }
                resolvedEngine = engine
            }
            resolvedCDNPreference = referencePlan?.networkSelection.preference ?? .automatic
            recordRegionalEvidence()
            let playerViewModel = PlayerStateViewModel(
                videoURL: resolvedVideoURL, audioURL: resolvedAudioURL,
                videoStream: isAudioOnly ? nil : variant.videoStream,
                audioStream: listenAudioVariant?.stream ?? variant.audioStream,
                advertisedAudio: (isAudioOnly || isOffline) ? [] : currentPlayURLData?.dash?.audio ?? [],
                alternateVideoRenditions: (isAudioOnly || isOffline) ? [] : alternateVideoRenditions, title: playbackTitle,
                authorName: detail.owner?.name,
                referer: isOffline ? "" : "https://www.bilibili.com/video/\(detail.bvid)",
                durationHint: resumeDurationHint(for: selectedCID), resumeTime: resumeTime,
                startupResumePolicy: resumeTime > 0.25 ? .immediate : .deferred,
                dynamicRange: isAudioOnly ? .sdr : variant.dynamicRange,
                cdnPreference: resolvedCDNPreference, requestedCDNPreference: libraryStore.playbackCDNPreference, metricsID: detail.bvid,
                httpHeaders: isOffline ? [:] : BiliHLSManifestBuilder.httpHeaders(
                    referer: "https://www.bilibili.com/video/\(detail.bvid)", cookieHeader: nil),
                artworkURL: isOffline ? offlineCoverURL : playbackTransitionCoverURL(),
                playbackContentMode: playbackContentMode, engine: resolvedEngine, startupTapIntent: coldTap, resumeMeasurement: resumeMeasurement,
                prefersBackupAudioURL: capturedBackupAudioPreference)
            let provenance: StartupPlayerLaunchProvenance? = {
                guard let measuredTap, let cid = selectedCID, cid > 0 else { return nil }
                let engineMarker = resolvedStartupEngineMarker(for: playerViewModel, resolvedEngine: resolvedEngine)
                StartupTapMeasurementLedger.shared.recordViewModelInit(
                    measuredTap,
                    bvid: detail.bvid,
                    cid: cid,
                    engine: engineMarker,
                    at: CACurrentMediaTime())
                return StartupPlayerLaunchProvenance(
                    playerTap: measuredTap,
                    playerBVID: detail.bvid,
                    playerCID: cid,
                    playerGeneration: capturedPlayerGeneration,
                    playURLGeneration: startupPlayURLGeneration,
                    playURLLoadStartTime: playURLLoadStartTime,
                    navigationLifecycleGeneration: navigationLifecycleGeneration,
                    isOffline: isOffline,
                    isAudioOnly: isAudioOnly,
                    engine: engineMarker)
            }()
            if let context=referenceContext,
               (resolvedEngine is MPVPlayerRenderingEngine || resolvedEngine is AVPlayerHLSBridgeEngine),
               ((previousReferencePlayer?.referencePlaybackContext===context &&
                    previousReferencePlayer.map{context.transfer(from:$0.referencePlaybackOwnerID,to:playerViewModel.referencePlaybackOwnerID)}==true)
                    || context.bind(ownerID:playerViewModel.referencePlaybackOwnerID)) {
                playerViewModel.referencePlaybackContext=context
                let receipt=context.receipt
                if let catalog=receipt.catalogIfCurrent {
                    let currentHistoryOwner:@MainActor ()->Bool = {[weak receipt] in receipt?.isCurrentScope()==true}
                    if previousReferencePlayer.map({playerViewModel.takeReferenceHistoryBinding(from:$0,
                        coordinator:receipt.historyCoordinator,ownerCurrent:currentHistoryOwner)}) != true {
                        playerViewModel.configureReferenceHistory(receipt.historyCoordinator,catalog:catalog,
                            movie:receipt.movie,cid:receipt.cid,mediaID:receipt.id,
                            diagnosticsOwnerID:startupDiagnosticsOwnerID,
                            explicitResumeAuthorization:receipt.explicitResumeAuthorization(),
                            defaults:libraryStore.sharedMacReferenceCatalogAuthority().defaults,
                            ownerCurrent:currentHistoryOwner)
                    }
                }
                if let engine=resolvedEngine as? MPVPlayerRenderingEngine {
                    context.configureReferenceMPV(engine,ownerCurrent:{[weak playerViewModel,weak context] in
                        guard let playerViewModel,let context else{return false}
                        return !playerViewModel.isTerminated && context.owns(ownerID:playerViewModel.referencePlaybackOwnerID)
                            && ActivePlaybackCoordinator.shared.isActive(playerViewModel)
                    })
                }
                context.onPlanCommitted={[weak self,weak playerViewModel,weak context] plan in
                    guard let self,let playerViewModel,let context,self.stablePlayerViewModel===playerViewModel,
                          self.macReferenceReceipt?.id==context.receipt.id else{return}
                    self.activeMacReferencePlan=plan
                    self.currentPlayURLData=plan.manualManifest?.data
                    self.selectedPlayVariant=plan.variant
                    self.playVariants=[plan.variant]
                    if self.playbackContentMode == .audioOnly{self.synchronizeReferenceListenChoice()}
                    self.stablePlayerIdentity=self.playerIdentity(for:plan.variant)
                    self.syncPlayerIdentityRenderStore();self.syncPlaybackRenderStore()
                }
            }
            return (playerViewModel, provenance)
        } else {
            resolvedCDNPreference = libraryStore.effectivePlaybackCDNPreference
        }
        recordRegionalEvidence()
        let playerViewModel = PlayerStateViewModel(
            videoURL: resolvedVideoURL, audioURL: resolvedAudioURL,
            videoStream: isAudioOnly ? nil : variant.videoStream,
            audioStream: listenAudioVariant?.stream ?? variant.audioStream,
            advertisedAudio: (isAudioOnly || isOffline) ? [] : currentPlayURLData?.dash?.audio ?? [],
            alternateVideoRenditions: (isAudioOnly || isOffline) ? [] : alternateVideoRenditions, title: playbackTitle,
            authorName: detail.owner?.name,
            referer: isOffline ? "" : "https://www.bilibili.com/video/\(detail.bvid)",
            durationHint: resumeDurationHint(for: selectedCID), resumeTime: resumeTime,
            startupResumePolicy: resumeTime > 0.25 ? .immediate : .deferred,
            dynamicRange: isAudioOnly ? .sdr : variant.dynamicRange,
            cdnPreference: resolvedCDNPreference, requestedCDNPreference: libraryStore.playbackCDNPreference, metricsID: detail.bvid,
            httpHeaders: isOffline ? [:] : BiliHLSManifestBuilder.httpHeaders(
                referer: "https://www.bilibili.com/video/\(detail.bvid)", cookieHeader: nil),
            artworkURL: isOffline ? offlineCoverURL : playbackTransitionCoverURL(),
            playbackContentMode: playbackContentMode, engine: resolvedEngine, startupTapIntent: coldTap, resumeMeasurement: resumeMeasurement,
            prefersBackupAudioURL: capturedBackupAudioPreference)
        let provenance: StartupPlayerLaunchProvenance? = {
            guard let measuredTap, let cid = selectedCID, cid > 0 else { return nil }
            let engineMarker = resolvedStartupEngineMarker(for: playerViewModel, resolvedEngine: resolvedEngine)
            StartupTapMeasurementLedger.shared.recordViewModelInit(
                measuredTap,
                bvid: detail.bvid,
                cid: cid,
                engine: engineMarker,
                at: CACurrentMediaTime())
            return StartupPlayerLaunchProvenance(
                playerTap: measuredTap,
                playerBVID: detail.bvid,
                playerCID: cid,
                playerGeneration: capturedPlayerGeneration,
                playURLGeneration: startupPlayURLGeneration,
                playURLLoadStartTime: playURLLoadStartTime,
                navigationLifecycleGeneration: navigationLifecycleGeneration,
                isOffline: isOffline,
                isAudioOnly: isAudioOnly,
                engine: engineMarker)
        }()
        return (playerViewModel, provenance)
    }
    private func resolvedStartupEngineMarker(
        for playerViewModel: PlayerStateViewModel? = nil,
        resolvedEngine: PlayerRenderingEngine? = nil
    ) -> StartupLaunchEngineMarker {
        if let diag = playerViewModel?.engineDiagnostics {
            switch diag.playbackPipeline {
            case .mpvDirect:
                return .mpv
            case .dashLocalHLS, .liveHLSProxy, .directAVURLAsset:
                return .avplayer
            case .unknown:
                let parsed = StartupLaunchEngineMarker.from(rawValue: diag.engineName)
                if parsed != .unknown { return parsed }
            }
        }
        #if canImport(Libmpv)
            if resolvedEngine is MPVPlayerRenderingEngine { return .mpv }
        #endif
        if resolvedEngine != nil { return .avplayer }
        return libraryStore.playbackEnginePreference == .mpv ? .mpv : .avplayer
    }
    private func makeVideoStartupAuthorizationSeed(tap:StartupTapIntent?,foregroundGrant:SharedForegroundStartupGrant?,variant:PlayVariant,selectedURL:URL,
        resumeTime:TimeInterval,scope:PlaybackCDNRouteHealthScope)->MPVMobileVideoStartupAuthorizationSeed? {
        func reject(_ reason:String)->MPVMobileVideoStartupAuthorizationSeed? {
            PlayerMetricsLog.record(.manifestStage,metricsID:detail.bvid,
                message:"videoHandoffGate stage=seed reason=\(reason) thermal=\(PlaybackEnvironment.current.thermalPressure.rawValue) resume=\(String(format:"%.2f",resumeTime))")
            return nil
        }
        guard MPVVideoOpenRangeHandoff.enabled else{return reject("disabled")}
        guard resumeTime<=0.25 else{return reject("resumeTime")}
        guard !detail.isPGCEpisode,!isPlaybackInvalidatedForNavigation,!hasPendingNavigationInterruption,
              UIApplication.shared.applicationState == .active else{return reject("pgcOrInactive")}
        guard let cid=selectedCID,cid>0 else{return reject("missingCID")}
        let measured = tap.map { !$0.measurementOnly && $0.matches(bvid:detail.bvid,cid:cid,now:CACurrentMediaTime()) &&
            StartupTapMeasurementLedger.shared.matches($0,bvid:detail.bvid,cid:cid) } ?? false
        let playbackBVID = detail.bvid
        let direct = foregroundGrant?.permits(bvid: playbackBVID, cid: cid) == true
        guard measured || direct else{return reject(foregroundGrant == nil ? "tapMismatch" : "foregroundOwnerMismatch")}
        guard let context=currentPlayURLContextScope,context==currentPlaybackSourceContextScope(),
              context.networkGeneration==scope.networkGeneration,
              let data=currentPlayURLData,let video=variant.videoStream,
              data.dash?.video?.contains(video)==true,
              ([video.baseURL]+(video.backupURL ?? [])).contains(selectedURL.absoluteString),
              !selectedURL.isPCDNOrMCDNURL else{return reject("contextOrStream")}
        if !measured && direct {
            guard let audio = variant.audioStream, data.dash?.audio?.contains(audio) == true,
                  let selectedAudioURL = variant.audioURL,
                  ([audio.baseURL] + (audio.backupURL ?? [])).contains(selectedAudioURL.absoluteString),
                  SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(selectedAudioURL),
                  !selectedAudioURL.isPCDNOrMCDNURL else { return reject("directAudioIdentity") }
        }
        let now=Date()
        let expiration=PlayURLMediaExpiration.expirationDate(for:data,storedAt:now,
            fallbackTTL:StartupSpeculationPolicy.readyTTL)
        guard MPVVideoOpenRangeHandoff.signedURLHasReusableExpiry(selectedURL,now:now),
              PlayURLMediaExpiration.isReusable(expirationDate:expiration,now:now) else{return reject("expired")}
        let network=SharedDeclaredPlaybackNetworkSelection.current()
        guard MPVVideoOpenRangeHandoff.permitsPath(scope:scope,selection:network) else{return reject("pathDisallowed")}
        let library=libraryStore,session=sessionStore
        let settings=library.threadSafeRequestSettings()
        let credential=session.requestAccountScope(for:.playback,multiAccountEnabled:settings.multiAccountEnabled,
            guestModeEnabled:settings.guestModeEnabled).credential
        // No guessed anonymous scope or retained credentials in the seed.
        guard !settings.guestModeEnabled,credential.isLoggedIn,credential.isPurposeEnabled,let mid=credential.accountMID,mid>0,
              session.threadSafePlaybackAccountScopeKey(multiAccountEnabled:settings.multiAccountEnabled,
                  guestModeEnabled:settings.guestModeEnabled)==context.accountScope else{return reject("accountIneligible")}
        let version=credential.version,codec=VideoCodecPreference.stored()
        let hardware=PlaybackHardwareDecodePolicy.stored(),backup=PlaybackAudioURLPolicy.stored()
        let currentSecurityOwner:@Sendable ()->Bool = {
            let currentNetwork=SharedDeclaredPlaybackNetworkSelection.current()
            // A changed path alone may retire the optimized lease. Source policy,
            // account and actual signed validity are independent of that choice.
            guard currentNetwork.mode==network.mode,currentNetwork.customHost==network.customHost,
                  currentNetwork.protocolFamily==network.protocolFamily,currentNetwork.excludeBiliMCDN==network.excludeBiliMCDN,
                  VideoCodecPreference.stored()==codec,PlaybackHardwareDecodePolicy.stored()==hardware,
                  PlaybackAudioURLPolicy.stored()==backup else{return false}
            let current=library.threadSafeRequestSettings()
            guard !current.guestModeEnabled,current.multiAccountEnabled==settings.multiAccountEnabled,
                  current.preferredVideoQuality==settings.preferredVideoQuality,
                  current.cellularPreferredVideoQuality==settings.cellularPreferredVideoQuality,
                  current.playbackStreamSourcePreference==settings.playbackStreamSourcePreference,
                  current.playbackPlayableFallbackDeadlineExperimentEnabled==settings.playbackPlayableFallbackDeadlineExperimentEnabled,
                  session.threadSafePlaybackAccountScopeKey(multiAccountEnabled:current.multiAccountEnabled,
                      guestModeEnabled:current.guestModeEnabled)==context.accountScope
            else{return false}
            let owner=session.requestAccountScope(for:.playback,multiAccountEnabled:current.multiAccountEnabled,
                guestModeEnabled:current.guestModeEnabled).credential
            return owner.accountMID==mid && owner.version==version && owner.isLoggedIn && owner.isPurposeEnabled
        }
        let authorization=MPVVideoOpenRangeHandoff.Authorization(networkGeneration:scope.networkGeneration,
            reusableUntil:expiration,isCurrent:{
                currentSecurityOwner() && (measured || foregroundGrant?.permits(bvid: playbackBVID, cid: cid) == true) &&
                    MPVVideoOpenRangeHandoff.permitsPath(scope:scope,selection:network) &&
                    SharedDeclaredPlaybackNetworkSelection.current()==network
            },isSecurityOwnerCurrent:currentSecurityOwner)
        return .init(bvid:detail.bvid,cid:cid,tapID:measured ? tap?.id : nil,foregroundGrant:measured ? nil : foregroundGrant,video:video,selectedURL:selectedURL,
            dynamicRange:variant.dynamicRange,accountScope:context.accountScope,scope:scope,selection:network,
            authorization:authorization,isSecurityOwnerCurrent:currentSecurityOwner)
    }
    func configureStablePlayerStartupCallbacks(
        _ playerViewModel: PlayerStateViewModel,
        startupProvenance: StartupPlayerLaunchProvenance? = nil
    ) {
        playerViewModel.setBackgroundPlaybackEnabled(libraryStore.backgroundPlaybackEnabled)
        playerViewModel.setAutomaticPictureInPictureFromInlineAllowed(libraryStore.pictureInPictureEnabled)
        playerViewModel.setPictureInPictureEnabled(
            libraryStore.allowsPictureInPictureController && !playerViewModel.isAudioOnlyPlayback)
        playerViewModel.onExplicitPlaybackStartRequested = { [weak self, weak playerViewModel] in
            guard let self, let playerViewModel, self.stablePlayerViewModel === playerViewModel else { return }
            self.isAwaitingInitialManualPlayback = false
            self.isAwaitingRelatedVideoReturnPlayback = false
        }
        playerViewModel.resolveAirPlayDirectStream = { [weak self,weak playerViewModel] preferredQuality in
            if let self,self.isMacReferenceRoute {
                guard let playerViewModel,self.stablePlayerViewModel===playerViewModel else{throw CatalogError.changedScope}
                return try await playerViewModel.resolveReferenceCastProjection(preferredQuality:preferredQuality)
            }
            guard let self,
                  let cid = self.selectedCID ?? self.detail.cid,
                  cid > 0
            else {
                throw BiliAPIError.emptyPlayURL
            }
            return try await self.api.fetchCastPlayURL(
                bvid: self.detail.bvid,
                aid: self.detail.aid,
                cid: cid,
                pgcEpisodeID: self.detail.pgcEpisodeID,
                title: self.detail.title,
                preferredQuality: preferredQuality ?? self.selectedPlayVariant?.quality,
                cdnPreference: self.libraryStore.effectivePlaybackCDNPreference
            )
        }
        playerViewModel.restoreUserInterfaceForPictureInPictureStop = { [weak self, weak playerViewModel] in
            guard let self, let playerViewModel, self.stablePlayerViewModel === playerViewModel else { return false }
            guard !self.canActivatePlaybackAfterNavigation else { return true }
            return await PictureInPictureRestoreCoordinator.shared.restorePlaybackUI(for: self.detail)
        }
        playerViewModel.onExplicitReferenceReconnectReopen = {[weak self,weak playerViewModel] target in
            guard let self,let playerViewModel,self.stablePlayerViewModel===playerViewModel,self.isMacReferenceRoute,
                  !self.isPlaybackInvalidatedForNavigation,!self.isPlaybackTerminatedForNavigation,
                  self.referenceRetryAllowed,self.isRouteVisibleForPlaybackReturn?() != false,
                  let context=playerViewModel.referencePlaybackContext,
                  context.receipt.id==self.macReferenceReceipt?.id,context.receipt.cid==self.selectedCID,
                  context.receipt.movie.bvid==self.detail.bvid,
                  context.ownsReconnectPresentation(ownerID:playerViewModel.referencePlaybackOwnerID) else{return false}
            let owner=context.receipt.id,cid=context.receipt.cid,rate=playerViewModel.playbackRate
            let pauseGeneration=playerViewModel.explicitPauseGeneration,seekGeneration=playerViewModel.explicitSeekGeneration
            Task{@MainActor [weak self,weak playerViewModel] in
                guard let self,let playerViewModel,self.stablePlayerViewModel===playerViewModel,
                      self.macReferenceReceipt?.id==owner,self.selectedCID==cid,!self.isPlaybackInvalidatedForNavigation,!self.isPlaybackTerminatedForNavigation,
                      playerViewModel.explicitPauseGeneration==pauseGeneration,playerViewModel.explicitSeekGeneration==seekGeneration,
                      playerViewModel.referencePlaybackContext?.ownsReconnectPresentation(ownerID:playerViewModel.referencePlaybackOwnerID)==true else{return}
                await self.reloadMacReferencePlayback(entry:.recovery,target:target,wantsPlaybackOverride:true,rateOverride:rate)
            }
            return true
        }
        playerViewModel.onAcceptedLocalAudioSeekRetired = { [weak self, weak playerViewModel] target, shouldPlay in
            guard let self, let playerViewModel, self.stablePlayerViewModel === playerViewModel,
                  self.isMacReferenceRoute,
                  !self.isPlaybackInvalidatedForNavigation, !self.isPlaybackTerminatedForNavigation,
                  !self.state.isLoading, !self.playURLState.isLoading, self.referenceContentSwitchTask == nil,
                  self.referenceRetryAllowed, self.isRouteVisibleForPlaybackReturn?() != false,
                  target.isFinite, target >= 0
            else { return false }
            let expectedBVID = self.detail.bvid
            let expectedCID = self.selectedCID
            let rate = playerViewModel.playbackRate
            let pauseGeneration = playerViewModel.explicitPauseGeneration
            Task { @MainActor [weak self, weak playerViewModel] in
                guard let self, let playerViewModel, self.stablePlayerViewModel === playerViewModel,
                      self.detail.bvid == expectedBVID, self.selectedCID == expectedCID,
                      !self.isPlaybackInvalidatedForNavigation, !self.isPlaybackTerminatedForNavigation
                else { return }
                let wantsPlay = shouldPlay && (playerViewModel.explicitPauseGeneration == pauseGeneration)
                await self.reloadMacReferencePlayback(
                    entry: .recovery,
                    target: target,
                    wantsPlaybackOverride: wantsPlay,
                    rateOverride: rate)
            }
            return true
        }
        playerViewModel.onExplicitRetryRequested = { [weak self, weak playerViewModel] in
            guard let self, let playerViewModel, self.stablePlayerViewModel === playerViewModel else { return }
            self.resetPlaybackRecoveryBudgetsForExplicitUserRetry()
        }
        playerViewModel.onPlaybackFailureWithReason = { [weak self, weak playerViewModel, startupProvenance] message, reason in
            guard let self, let playerViewModel, self.stablePlayerViewModel === playerViewModel,
                let variant = self.selectedPlayVariant
            else { return }
            let preservedIntent = playerViewModel.consumeFailurePlaybackIntent()
            self.finishPlaybackStartupWaiters(with: .failed)
            if self.isMacReferenceRoute {self.isSwitchingVideoListenMode=false;return}
            if self.restoreCompatibleVideoListenAudioAfterFailure(message) { return }
            if self.restoreVideoAfterVideoListenFailure(message) { return }
            let beforePlayerGen = self.startupPlayerGeneration
            let beforePlayURLGen = self.startupPlayURLGeneration
            let beforeRecoveryAttempts = self.playbackRecoveryAttemptCount
            self.handlePlaybackError(
                message ?? PlayerEngineError.unsupportedMedia.localizedDescription, reason: reason, for: variant,
                preservedPlaybackIntent: preservedIntent)
            let didTriggerRecovery = self.startupPlayerGeneration != beforePlayerGen
                || self.startupPlayURLGeneration != beforePlayURLGen
                || self.playbackRecoveryAttemptCount != beforeRecoveryAttempts
                || self.playVariantSwitchTask != nil
                || self.playbackRecoveryReloadTask != nil
                || self.hasPendingOfflineStartupRecovery
                || self.playURLState.isLoading
            if !didTriggerRecovery,
               let provenance = startupProvenance,
               self.acceptsStartupCallback(provenance: provenance)
            {
                StartupTapMeasurementLedger.shared.recordLaunchFailure(
                    provenance.playerTap,
                    bvid: provenance.playerBVID,
                    cid: provenance.playerCID,
                    reason: message ?? PlayerEngineError.unsupportedMedia.localizedDescription)
            }
        }
        playerViewModel.onBufferingPressure = { [weak self, weak playerViewModel] count in
            guard let self, let playerViewModel, self.stablePlayerViewModel === playerViewModel else { return }
            self.handleBufferingPressure(count)
        }
        playerViewModel.onFirstFramePresented = { [weak self, weak playerViewModel, startupProvenance] in
            guard let self, let playerViewModel, self.stablePlayerViewModel === playerViewModel else { return }
            if let provenance = startupProvenance, self.acceptsStartupCallback(provenance: provenance) {
                let resolvedEngine = self.resolvedStartupEngineMarker(for: playerViewModel)
                let effectiveEngine = resolvedEngine != .unknown ? resolvedEngine : provenance.engine
                if effectiveEngine == .avplayer {
                    StartupTapMeasurementLedger.shared.recordEngineFirstFrameMarker(
                        provenance.playerTap,
                        bvid: provenance.playerBVID,
                        cid: provenance.playerCID,
                        engine: .avplayer,
                        at: CACurrentMediaTime())
                }
            }
            self.isSwitchingVideoListenMode = false
            self.finishPlaybackStartupWaiters(with: .firstFrame)
            if let msg = self.playbackFallbackMessage,
                msg.hasPrefix("当前线路播放失败") || msg.hasPrefix("杜比视界当前不可播放") || msg.hasPrefix("HDR 当前不可播放")
            {
                self.playbackFallbackMessage = nil
            }
            self.releasePlaybackTransitionPlayer(after: Self.playbackTransitionReleaseDelayNanoseconds)
            self.updateVideoListenRemoteNavigationAvailability(for: playerViewModel)
            self.scheduleVideoListenContinuationPreload()
        }
        playerViewModel.onPlaybackEnded = { [weak self, weak playerViewModel] in
            guard let self, let playerViewModel, self.stablePlayerViewModel === playerViewModel else { return }
            self.handlePlaybackEnded()
        }
        playerViewModel.onNextTrackRequested = { [weak self, weak playerViewModel] in
            guard let self, let playerViewModel, self.stablePlayerViewModel === playerViewModel else { return }
            self.advanceVideoListenPlayback(direction: .next, reason: .systemControl)
        }
        playerViewModel.onPreviousTrackRequested = { [weak self, weak playerViewModel] in
            guard let self, let playerViewModel, self.stablePlayerViewModel === playerViewModel else { return }
            if playerViewModel.currentTime > 5 {
                playerViewModel.seek(to: 0)
                playerViewModel.play()
                return
            }
            self.advanceVideoListenPlayback(direction: .previous, reason: .systemControl)
        }
        updateVideoListenRemoteNavigationAvailability(for: playerViewModel)
    }
    func adoptRetainedMiniPlayerSession(
        _ session: SystemMiniPlayerCoordinator.RetainedSession,
        fromInAppMiniPlayer: Bool = false
    ) {
        let playerViewModel = session.playerViewModel
        let retainedContext=session.currentReferenceContext
        let offlineRoute=playbackOptions.explicitOfflineRetainedRoute
        if playerViewModel.explicitOfflineProgressEntryID != nil || offlineRoute != nil {
            guard let offlineRoute,playbackOptions.explicitOfflineCID==offlineRoute.cid,
                  SystemMiniPlayerCoordinator.matchesExplicitOffline(session:session,route:offlineRoute) else {
                playerViewModel.stop(reason:.navigation)
                state = .failed("本地小窗播放上下文已失效")
                playURLState = .failed("本地小窗播放上下文已失效")
                return
            }
            lastPlayURLSource="offline"
        }else if playerViewModel.referencePlaybackContext != nil || MacReferencePlaybackMode.isEnabled {
            guard let retainedContext else {
                playerViewModel.stop(reason:.navigation)
                state = .failed("小窗播放上下文已失效")
                return
            }
            adoptCurrentReferenceRetainedContext(retainedContext)
        }
        hasSwitchedCIDFromInitialLaunch = true
        legacySessionBoundCID = nil
        if let intent = startupTapIntent {
            StartupTapMeasurementLedger.shared.invalidate(intent, reason: "miniPlayerAdopted")
        }
        clearStartupDiagnosticsLaunchBinding(clearLedgerSnapshot: true)
        detail = session.video
        selectedCID = session.selectedCID
        if let retainedContext {
            let plan=retainedContext.currentPlan
            playVariants=[plan.variant]
            selectedPlayVariant=plan.variant
            currentPlayURLData=plan.manualManifest?.data
            currentPlayURLContextScope=currentPlaybackSourceContextScope()
        }else{
            playVariants = session.playVariants
            selectedPlayVariant = session.selectedPlayVariant
            currentPlayURLData = session.currentPlayURLData
            if let data = session.currentPlayURLData { applyVideoListenAudioVariants(from: data) }
        }
        isDanmakuEnabled = session.isDanmakuEnabled
        hasResolvedDetailMetadata = session.hasResolvedDetailMetadata
        stablePlayerIdentity = retainedContext.map { playerIdentity(for:$0.currentPlan.variant) } ?? session.stablePlayerIdentity
        isAwaitingInitialManualPlayback = false
        isAwaitingRelatedVideoReturnPlayback = false
        state = .loaded
        playURLState = .loaded
        playerViewModel.clearHybridMiniPlayerHandoffTarget()
        configureStablePlayerStartupCallbacks(playerViewModel)
        playerViewModel.setAutomaticPictureInPictureFromInlineAllowed(libraryStore.pictureInPictureEnabled)
        playerViewModel.setPictureInPictureEnabled(libraryStore.allowsPictureInPictureController)
        playerViewModel.beginSurfaceMigrationHold()
        let wasAlreadyStablePlayer = (stablePlayerViewModel === playerViewModel)
        stablePlayerViewModel = playerViewModel
        if let retainedContext {
            retainedContext.onPlanCommitted={[weak self,weak playerViewModel,weak retainedContext] plan in
                guard let self,let playerViewModel,let retainedContext,self.stablePlayerViewModel===playerViewModel,
                      retainedContext.owns(ownerID:playerViewModel.referencePlaybackOwnerID),
                      self.macReferenceReceipt?.id==retainedContext.receipt.id else{return}
                self.activeMacReferencePlan=plan
                self.currentPlayURLData=plan.manualManifest?.data
                self.selectedPlayVariant=plan.variant
                self.playVariants=[plan.variant]
                self.stablePlayerIdentity=self.playerIdentity(for:plan.variant)
                self.syncPlayerIdentityRenderStore();self.syncPlaybackRenderStore()
            }
            if let plan=activeMacReferencePlan { scheduleMacReferenceRenditionOptions(plan,receipt:retainedContext.receipt) }
        }
        syncCommentsRenderStore()
        syncPlayerIdentityRenderStore()
        if let variant = selectedPlayVariant { observePlaybackErrors(playerViewModel, variant: variant) }
        if offlineRoute==nil {
            applySponsorBlockSegmentsToPlayer()
            scheduleSponsorBlockSegmentsAfterFirstFrame()
        }
        if fromInAppMiniPlayer, wasAlreadyStablePlayer, playerViewModel.isCurrentPlaybackSurfaceReadyForDisplay {
            InAppMiniPlayerCoordinator.shared.completeRestoreToDetail(for: playerViewModel)
        }
        if !fromInAppMiniPlayer, !session.isRestoringUserInterface {
            Task { @MainActor [weak playerViewModel] in
                await Task.yield()
                playerViewModel?.stopPictureInPictureIfNeeded()
            }
        }
        #if canImport(Libmpv)
            let shouldRestoreMPVAfterMiniPlayer =
                !fromInAppMiniPlayer && offlineRoute==nil
                && libraryStore.playbackEnginePreference == .mpv
                && playbackContentMode == .video
                && !DLNACastSessionManager.shared.isAirPlayRouteActive
                && playerViewModel.engineCanHandOffToSystemPictureInPicture
                && selectedPlayVariant?.isPlayable == true
            if shouldRestoreMPVAfterMiniPlayer {
                scheduleReturnToMPVAfterMiniPlayerAdoption(
                    adoptedPlayerViewModel: playerViewModel,
                    waitsForPictureInPictureStop: session.isRestoringUserInterface || playerViewModel.isPictureInPictureActive)
            }
        #endif
    }
    #if canImport(Libmpv)
        private func scheduleReturnToMPVAfterMiniPlayerAdoption(
            adoptedPlayerViewModel: PlayerStateViewModel, waitsForPictureInPictureStop: Bool
        ) {
            if waitsForPictureInPictureStop {
                let previousOnStop = adoptedPlayerViewModel.onPictureInPictureDidStop
                adoptedPlayerViewModel.onPictureInPictureDidStop = { [weak self, weak adoptedPlayerViewModel] in
                    previousOnStop?()
                    guard let self, let adoptedPlayerViewModel else { return }
                    adoptedPlayerViewModel.onPictureInPictureDidStop = previousOnStop
                    Task { @MainActor [weak self, weak adoptedPlayerViewModel] in
                        try? await Task.sleep(nanoseconds: 120_000_000)
                        guard let self, let adoptedPlayerViewModel else { return }
                        self.swapAdoptedMiniPlayerBackToMPVIfNeeded(from: adoptedPlayerViewModel)
                    }
                }
                Task { @MainActor [weak self, weak adoptedPlayerViewModel] in
                    try? await Task.sleep(nanoseconds: 450_000_000)
                    guard let self, let adoptedPlayerViewModel, !adoptedPlayerViewModel.isPictureInPictureActive else {
                        return
                    }
                    self.swapAdoptedMiniPlayerBackToMPVIfNeeded(from: adoptedPlayerViewModel)
                }
            } else {
                Task { @MainActor [weak self, weak adoptedPlayerViewModel] in
                    await Task.yield()
                    try? await Task.sleep(nanoseconds: 120_000_000)
                    guard let self, let adoptedPlayerViewModel else { return }
                    self.swapAdoptedMiniPlayerBackToMPVIfNeeded(from: adoptedPlayerViewModel)
                }
            }
        }
        func swapAdoptedMiniPlayerBackToMPVIfNeeded(from adoptedPlayerViewModel: PlayerStateViewModel) {
            guard !isPlaybackInvalidatedForNavigation,
                stablePlayerViewModel === adoptedPlayerViewModel,
                !adoptedPlayerViewModel.isTerminated,
                !adoptedPlayerViewModel.isPictureInPictureActive,
                libraryStore.playbackEnginePreference == .mpv,
                playbackContentMode == .video,
                !DLNACastSessionManager.shared.isAirPlayRouteActive,
                adoptedPlayerViewModel.engineCanHandOffToSystemPictureInPicture,
                let variant = selectedPlayVariant, variant.isPlayable
            else { return }
            let currentPos = max(currentPlaybackResumeTime(), adoptedPlayerViewModel.currentTime)
            let resumeTime = (currentPos > 0.25 || adoptedPlayerViewModel.hasPresentedPlayback)
                ? currentPos
                : max(currentPos, adoptedPlayerViewModel.configuredResumeTime)
            let shouldAutoplay = currentPlaybackIntent()
            let playbackRate = adoptedPlayerViewModel.playbackRate
            let lockedSpeed = adoptedPlayerViewModel.speedBoostModel.lockedStateSnapshot
            let volume = adoptedPlayerViewModel.volume
            let isMuted = adoptedPlayerViewModel.isMuted

            beginPlaybackTransition(from: adoptedPlayerViewModel, keepsPlaybackActive: false)
            if playbackTransitionPlayerViewModel !== adoptedPlayerViewModel {
                adoptedPlayerViewModel.stop(reason: .replacedByAnotherPlayer)
            }
            stablePlayerIdentity = playerIdentity(for: variant)
            stablePlayerErrorCancellable = nil
            stablePlayerFirstFrameCancellable = nil

            let mpvPlayerViewModel = makeStablePlayerViewModel(
                variant: variant,
                alternateVideoRenditions: [],
                resumeTime: resumeTime,
                forcedEngine: MPVPlayerRenderingEngine(),
                allowsStartupMeasurement: false).playerViewModel
            mpvPlayerViewModel.setVolume(volume)
            mpvPlayerViewModel.setMuted(isMuted)

            let resumeCandidate = PlaybackResumeCandidate(
                time: resumeTime,
                sourceTitle: "小窗返回 MPV",
                reason: "miniPlayerReturnToMPV",
                cid: selectedCID)

            installStablePlayerViewModel(
                mpvPlayerViewModel,
                variant: variant,
                resumeCandidate: resumeCandidate,
                resumeTime: resumeTime,
                playbackRate: playbackRate,
                shouldAutoplay: shouldAutoplay,
                playbackHandoffSource: nil)

            if let lockedSpeed {
                mpvPlayerViewModel.speedBoostModel.restoreLockedState(
                    restoredRate: lockedSpeed.restoredRate,
                    activeBoostRate: lockedSpeed.activeBoostRate,
                    playerViewModel: mpvPlayerViewModel)
                mpvPlayerViewModel.commitLockedPlaybackRate(lockedSpeed.activeBoostRate)
            }
        }
    #endif
    func beginPlaybackTransition(from player: PlayerStateViewModel?, keepsPlaybackActive: Bool = false) {
        guard !isPlaybackInvalidatedForNavigation else {
            clearPlaybackTransitionPlayer()
            return
        }
        guard let player, player.hasPresentedPlayback, !player.isTerminated else {
            if playbackTransitionPlayerViewModel == nil { clearPlaybackTransitionPlayer() }
            return
        }
        if let transitionPlayer = playbackTransitionPlayerViewModel, transitionPlayer !== player {
            clearPlaybackTransitionPlayer()
        } else {
            cancelPlaybackTransitionReleaseTask()
        }
        let snapshot = player.makePlaybackTransitionSnapshot()
        let fallbackCoverURL = isPortraitFeedPresentationActive ? nil : playbackTransitionCoverURL()
        if !keepsPlaybackActive { player.prepareForVisualPlaybackTransition() }
        playbackTransitionPlayerViewModel = player
        playbackTransitionSnapshot = snapshot
        playbackTransitionFallbackCoverURL = fallbackCoverURL
        playbackTransitionOpacity = (snapshot != nil || fallbackCoverURL != nil) ? 1 : 0
        releasePlaybackTransitionPlayer(after: Self.playbackTransitionMaximumRetainNanoseconds)
    }
    func clearPlaybackTransitionPlayer() {
        cancelPlaybackTransitionReleaseTask()
        let transitionPlayer = playbackTransitionPlayerViewModel
        playbackTransitionPlayerViewModel = nil
        playbackTransitionSnapshot = nil
        playbackTransitionFallbackCoverURL = nil
        playbackTransitionOpacity = 0
        VideoDetailRotationWindowMask.remove()
        if let transitionPlayer, stablePlayerViewModel !== transitionPlayer {
            transitionPlayer.stop(reason: .replacedByAnotherPlayer)
        }
    }
    func playbackTransitionCoverURL() -> URL? {
        VideoDetailTransitionCoverResolver.resolvedTransitionCoverURL(
            for: detail.pic,
            prefersConservativePlayback: PlaybackEnvironment.current.shouldPreferConservativePlayback)
    }
    func releasePlaybackTransitionPlayer(after delay: UInt64, fadeDuration: UInt64? = nil) {
        guard !isPlaybackInvalidatedForNavigation, let transitionPlayer = playbackTransitionPlayerViewModel else {
            return
        }
        cancelPlaybackTransitionReleaseTask(advancesGeneration: false)
        playbackTransitionReleaseGeneration += 1
        let releaseGeneration = playbackTransitionReleaseGeneration
        let resolvedFade = fadeDuration ?? Self.playbackTransitionFadeDurationNanoseconds
        playbackTransitionReleaseTask = Task { @MainActor [weak self, weak transitionPlayer] in
            try? await Task.sleep(nanoseconds: delay)
            guard let self, !Task.isCancelled, !self.isPlaybackInvalidatedForNavigation, let transitionPlayer,
                self.playbackTransitionReleaseGeneration == releaseGeneration,
                self.playbackTransitionPlayerViewModel === transitionPlayer
            else { return }
            self.playbackTransitionOpacity = 0
            VideoDetailRotationWindowMask.release(after: 0, fadeDuration: resolvedFade)
            try? await Task.sleep(nanoseconds: resolvedFade)
            guard !Task.isCancelled, !self.isPlaybackInvalidatedForNavigation,
                self.playbackTransitionReleaseGeneration == releaseGeneration,
                self.playbackTransitionPlayerViewModel === transitionPlayer
            else { return }
            self.playbackTransitionReleaseTask = nil
            self.playbackTransitionPlayerViewModel = nil
            self.playbackTransitionSnapshot = nil
            self.playbackTransitionFallbackCoverURL = nil
            self.playbackTransitionOpacity = 0
            VideoDetailRotationWindowMask.remove()
            if self.stablePlayerViewModel !== transitionPlayer {
                transitionPlayer.stop(reason: .replacedByAnotherPlayer)
            }
        }
    }
    func cancelPlaybackTransitionReleaseTask(advancesGeneration: Bool = true) {
        playbackTransitionReleaseTask?.cancel()
        playbackTransitionReleaseTask = nil
        if advancesGeneration { playbackTransitionReleaseGeneration += 1 }
    }
    func cancelSupplementalWork() {
        cancelBackgroundTasks()
        pageLoadingTask?.cancel()
        pageLoadingTask = nil
        pageLoadingToken = nil
        detailLoadingTask?.cancel()
        detailLoadingTask = nil
        detailLoadingToken = nil
        cancelStartupPlayURLTask()
        cancelHLSRenditionPrebuildTask()
        cancelPlayVariantSwitchTask()
        cancelRelatedPreloadTask()
        cancelRelatedArtworkPrefetchTask()
        cancelRelatedRefreshTask()
        cancelUploaderInteractionTask()
        uploaderInteractionLoadIdentity = nil
        finishPlaybackStartupWaiters(with: nil)
    }
    nonisolated static func cancelMediaWarmupsPreservingCache() {
        Task(priority: .utility) { await VideoPreloadCenter.shared.cancelMediaWarmups(clearCache: false) }
    }
    @discardableResult func discardTerminatedStablePlayerIfNeeded() -> Bool {
        guard stablePlayerViewModel?.isTerminated == true else { return false }
        finishPlaybackStartupWaiters(with: nil)
        stopAndClearStablePlayer(stopsActivePlayer: false)
        return true
    }
    func cancelRelatedLoad() {
        cancelRelatedLoadingTask()
        cancelRelatedRefreshTask()
        cancelRelatedArtworkPrefetchTask()
        if related.isEmpty, relatedState.isLoading { relatedState = .idle }
    }
    var canActivatePlaybackAfterNavigation: Bool {
        !isPlaybackTerminatedForNavigation && !isPlaybackInvalidatedForNavigation
    }
    var canAutomaticallyActivatePlaybackForRoute: Bool {
        canActivatePlaybackAfterNavigation && !isExitingVideoDetailRoute
    }
    static let surfaceBindingEligibilityDidChangeNotification = Notification.Name(
        "VideoDetailViewModel.surfaceBindingEligibilityDidChange")
    var isSurfaceBindingSuppressedForExit: Bool {
        didTransferToSystemMiniPlayer || isPlaybackStopPending
            || (isPlaybackTerminatedForNavigation && !isAwaitingRelatedVideoReturnPlayback)
    }
    func markRelatedVideoNavigation() {
        if !isAwaitingRelatedVideoReturnPlayback { navigationLifecycleGeneration &+= 1 }
        isAwaitingRelatedVideoReturnPlayback = true
    }
    func markExitingVideoDetailRoute(expectedGeneration: UInt64? = nil) {
        if let expectedGeneration {
            guard expectedGeneration == navigationLifecycleGeneration else { return }
        } else if !isExitingVideoDetailRoute { navigationLifecycleGeneration &+= 1 }
        isExitingVideoDetailRoute = true
    }
    func clearExitingVideoDetailRoute() {
        // A confirmed new appearance invalidates all prior transition completions.
        navigationLifecycleGeneration &+= 1
        isExitingVideoDetailRoute = false
        hasCompletedNavigationExitTransition = false
        NotificationCenter.default.post(name: Self.surfaceBindingEligibilityDidChangeNotification, object: self)
    }
    nonisolated static func resolveNavigationReturnPlaybackIntent(
        isAwaitingRelatedVideoReturnPlayback: Bool,
        shouldResumePlaybackAfterCancelledNavigation: Bool,
        hasPendingNavigationInterruption: Bool
    ) -> Bool? {
        if shouldResumePlaybackAfterCancelledNavigation { return true }
        if hasPendingNavigationInterruption || isAwaitingRelatedVideoReturnPlayback { return false }
        return nil
    }
    nonisolated static func resolveNavigationExitResumeTime(
        currentResumeTime: TimeInterval,
        currentPositionIsKnown: Bool,
        suspendedResumeTime: TimeInterval?,
        suspendedShouldResumePlayback: Bool?
    ) -> TimeInterval? {
        let current = currentResumeTime.isFinite ? max(currentResumeTime, 0) : 0
        let suspended = (suspendedResumeTime?.isFinite == true) ? max(suspendedResumeTime ?? 0, 0) : 0
        let best = (suspendedShouldResumePlayback == false && currentPositionIsKnown) ? current : max(current, suspended)
        if best > 0.25 { return best }
        return currentPositionIsKnown ? 0 : nil
    }
    var hasEvictedNavigationPage: Bool {
        guard let intent = evictedNavigationIntent else { return false }
        return intent.bvid == detail.bvid && intent.cid == selectedCID
    }
    var currentEvictedNavigationIntent: EvictedNavigationPlaybackIntent? {
        guard let intent = evictedNavigationIntent,
              intent.matchesPage(bvid: detail.bvid, cid: selectedCID, scope: currentPlaybackSourceContextScope())
        else { return nil }
        return intent
    }
    var currentEvictedRenditionIntent: EvictedNavigationPlaybackIntent? {
        guard let intent = currentEvictedNavigationIntent, intent.scope == currentPlaybackSourceContextScope() else { return nil }
        return intent
    }
    func consumePendingNavigationReturnState() -> (resumeTime: TimeInterval?, shouldResumePlayback: Bool?, playbackRate: BiliPlaybackRate?) {
        let intent = currentEvictedNavigationIntent
        let acceptsResume = evictedNavigationIntent == nil || intent != nil
        let resumeTime = acceptsResume ? pendingNavigationResumeTime : nil
        let shouldResume = Self.resolveNavigationReturnPlaybackIntent(
            isAwaitingRelatedVideoReturnPlayback: isAwaitingRelatedVideoReturnPlayback,
            shouldResumePlaybackAfterCancelledNavigation: shouldResumePlaybackAfterCancelledNavigation,
            hasPendingNavigationInterruption: hasPendingNavigationInterruption)
        pendingNavigationResumeTime = nil
        evictedNavigationIntent = nil
        shouldResumePlaybackAfterCancelledNavigation = false
        hasPendingNavigationInterruption = false
        return (resumeTime, acceptsResume ? shouldResume : nil, intent?.rate)
    }
    func resumePlaybackAfterCoveredNavigationIfNeeded(expectedGeneration: UInt64? = nil) async {
        guard expectedGeneration == nil || expectedGeneration == navigationLifecycleGeneration,
            !Task.isCancelled, !isExitingVideoDetailRoute, !didTransferToSystemMiniPlayer,
            isRouteVisibleForPlaybackReturn?() != false,
            (isRouteVisibleForPlaybackReturn?() == true || isRouteRemovedFromNavigationStack?() != true),
            isPlaybackInvalidatedForNavigation || isPlaybackTerminatedForNavigation else { return }
        // Do not revive a retained signed rendition from a changed account/network scope,
        // or a Mac-reference player whose foreground owner authority was retired while covered
        // (e.g. a pushed related video took ownership of MobileMacReferenceCoordinator).
        if let player = stablePlayerViewModel, selectedPlayVariant?.videoURL?.isFileURL != true {
            let scopeChanged = isAwaitingRelatedVideoReturnPlayback
                && currentPlayURLContextScope.map { $0 != currentPlaybackSourceContextScope() } == true
            let referenceOwnershipLost = player.referencePlaybackContext.map {
                !$0.owns(ownerID: player.referencePlaybackOwnerID)
            } ?? false
            if scopeChanged || referenceOwnershipLost {
                if isAwaitingRelatedVideoReturnPlayback {
                    evictSuspendedPlayerForDeepNavigationStack()
                } else {
                    if pendingNavigationResumeTime == nil {
                        let resumeTime = currentPlaybackResumeTime()
                        if resumeTime > 0.25 { pendingNavigationResumeTime = resumeTime }
                    }
                    stopAndClearStablePlayer()
                    currentPlayURLData = nil
                    clearVideoListenAudioVariants()
                    selectedPlayVariant = nil
                    playVariants = []
                    playURLState = .idle
                }
            }
        }
        navigationLifecycleGeneration &+= 1
        RelatedVideoSuspendedPlaybackRegistry.shared.unregister(self)
        isPlaybackStopPending = false
        hasCompletedNavigationExitTransition = false
        isPlaybackInvalidatedForNavigation = false
        isPlaybackTerminatedForNavigation = false
        isAwaitingRelatedVideoReturnPlayback = false
        NotificationCenter.default.post(name: Self.surfaceBindingEligibilityDidChangeNotification, object: self)
        discardTerminatedStablePlayerIfNeeded()
        if let player = stablePlayerViewModel {
            let suspendedState = player.pendingNavigationResumeState()
            let pendingResume = pendingNavigationResumeTime ?? suspendedState?.resumeTime
            let expectedShouldResume =
                suspendedState?.shouldResumePlayback ?? shouldResumePlaybackAfterCancelledNavigation
            player.setRelatedVideoReturnPlaybackPrompt(false)
            let restored = player.restoreAudioAfterCancelledNavigation(deferUntilSurfaceAttach: true)
            let deferred = !restored && player.pendingNavigationResumeState() != nil
            _ = consumePendingNavigationReturnState()
            let resumeText = pendingResume.map { String(format: "%.2fs", $0) } ?? "none"
            PlayerMetricsLog.record(
                .resumeDecision, metricsID: detail.bvid, title: detail.title,
                message:
                    "coveredReturn path=suspended restored=\(restored) deferred=\(deferred) shouldResume=\(expectedShouldResume) resumeTime=\(resumeText)"
            )
            return
        }
        let hasPlayableVariant = selectedPlayVariant?.isPlayable == true
        let resumeText = pendingNavigationResumeTime.map { String(format: "%.2fs", $0) } ?? "none"
        PlayerMetricsLog.record(
            .resumeDecision, metricsID: detail.bvid, title: detail.title,
            message:
                "coveredReturn path=\(hasPlayableVariant ? "evictedRebuild" : "reloadPlayURL") shouldResume=\(shouldResumePlaybackAfterCancelledNavigation) hasInterruption=\(hasPendingNavigationInterruption) resumeTime=\(resumeText)"
        )
        if isMacReferenceRoute {
            let navigationReturn=consumePendingNavigationReturnState()
            await reloadMacReferencePlayback(entry:.evictedReturn,target:navigationReturn.resumeTime,
                wantsPlaybackOverride:navigationReturn.shouldResumePlayback,rateOverride:navigationReturn.playbackRate)
        }else{await load()}
    }
    @discardableResult func handoffToInAppMiniPlayer() -> Bool {
        guard !isPlaybackInvalidatedForNavigation, !didTransferToSystemMiniPlayer,
            playbackOptions != .performanceTest, playbackContentMode == .video,
            let playerViewModel = stablePlayerViewModel,
            !playerViewModel.isTerminated,
            playerViewModel.isPlaying || playerViewModel.hasPresentedPlayback
        else { return false }

        if let context=playerViewModel.referencePlaybackContext {
            guard context.owns(ownerID:playerViewModel.referencePlaybackOwnerID),
                  context.currentPlan.manualManifest?.bvid==detail.bvid,
                  context.currentPlan.manualManifest?.cid==selectedCID else{return false}
        }
        let outgoingSnapshot = playerViewModel.makeCachedPlaybackTransitionSnapshot()
        let session = SystemMiniPlayerCoordinator.RetainedSession(
            video: detail, selectedCID: selectedCID, playVariants: playVariants,
            selectedPlayVariant: selectedPlayVariant, currentPlayURLData: currentPlayURLData,
            isDanmakuEnabled: isDanmakuEnabled, hasResolvedDetailMetadata: hasResolvedDetailMetadata,
            stablePlayerIdentity: stablePlayerIdentity, playerViewModel: playerViewModel,
            recordsPlaybackHistory: playbackOptions.recordsPlaybackHistory, api: api, libraryStore: libraryStore)
        if playbackOptions.explicitOfflineCID != nil,session.currentExplicitOfflineRoute==nil{return false}
        playerViewModel.beginSurfaceMigrationHold()
        guard InAppMiniPlayerCoordinator.shared.begin(with: session) else {
            playerViewModel.endSurfaceMigrationHold()
            return false
        }

        if let systemSession = SystemMiniPlayerCoordinator.shared.activeSession,
            systemSession.playerViewModel !== playerViewModel
        {
            SystemMiniPlayerCoordinator.shared.stopActiveMiniPlayer()
        } else if SystemMiniPlayerCoordinator.shared.activeSession == nil {
            SystemMiniPlayerCoordinator.shared.stopActiveMiniPlayer()
        }

        relinquishReferenceToRetainedPlayer(playerViewModel)
        didTransferToSystemMiniPlayer = true
        isPlaybackInvalidatedForNavigation = true
        isPlaybackTerminatedForNavigation = true
        isPlaybackStopPending = false
        clearPlaybackTransitionPlayer()
        playbackTransitionSnapshot = outgoingSnapshot
        playbackTransitionFallbackCoverURL = playbackTransitionCoverURL()
        playbackTransitionOpacity = 1
        stopAndClearStablePlayer(stopsActivePlayer: false, clearsTransition: false)
        cancelPlaybackWorkForNavigation()
        resetPlaybackRecoveryStateForNavigation()
        return true
    }
    @discardableResult func handoffToSystemMiniPlayerIfEligible(
        preferredFrameInWindow: CGRect? = nil, preferredWindow: UIWindow? = nil
    ) -> Bool {
        guard !isPlaybackInvalidatedForNavigation, !didTransferToSystemMiniPlayer else { return false }
        if !isExitingVideoDetailRoute, isRouteRemovedFromNavigationStack?() == true { isExitingVideoDetailRoute = true }
        guard isExitingVideoDetailRoute, !isAwaitingRelatedVideoReturnPlayback,
            libraryStore.autoPictureInPictureOnExitEnabled, playbackOptions != .performanceTest,
            playbackContentMode == .video, let playerViewModel = stablePlayerViewModel,
            ActivePlaybackCoordinator.shared.isActive(playerViewModel)
        else { return false }

        if UIApplication.shared.applicationState != .background,
            !playerViewModel.isTerminated,
            playerViewModel.isPlaying || playerViewModel.hasPresentedPlayback,
            handoffToInAppMiniPlayer()
        {
            return true
        }

        let handoffPlayerViewModel: PlayerStateViewModel
        let didCreateHybridPlayer: Bool
        if SystemMiniPlayerCoordinator.shared.canStartMiniPlayer(for: playerViewModel) {
            handoffPlayerViewModel = playerViewModel
            didCreateHybridPlayer = false
        } else if playerViewModel.referencePlaybackContext == nil,
            playerViewModel.isEligibleForHybridMiniPlayerHandoff,
            SystemMiniPlayerCoordinator.shared.supportsPictureInPicture(),
            let variant = selectedPlayVariant, variant.isPlayable
        {
            let resumeTime = currentPlaybackResumeTime()
            let rate = playerViewModel.playbackRate
            let lockedSpeed = playerViewModel.speedBoostModel.lockedStateSnapshot
            let isMuted = playerViewModel.isMuted
            let volume = playerViewModel.volume

            let avPlayerVM = makeStablePlayerViewModel(
                variant: variant,
                alternateVideoRenditions: [],
                resumeTime: resumeTime,
                forcedEngine: AVPlayerHLSBridgeEngine(),
                allowsStartupMeasurement: false).playerViewModel
            if playbackOptions.explicitOfflineCID != nil {
                guard let cid=selectedCID,let entryID=playerViewModel.explicitOfflineProgressEntryID,
                      let (entry,verified)=OfflineVideoCacheStore.shared.verifiedExplicitLocalPlayback(bvid:detail.bvid,cid:cid),
                      entry.id==entryID,playerViewModel.videoStreamURL==verified.videoURL,
                      playerViewModel.audioStreamURL==verified.audioURL,
                      avPlayerVM.videoStreamURL==verified.videoURL,avPlayerVM.audioStreamURL==verified.audioURL else {
                    avPlayerVM.stop(reason:.navigation);return false
                }
                avPlayerVM.explicitOfflineProgressEntryID=entryID
            }
            avPlayerVM.markAsHybridMiniPlayerHandoffTarget()
            avPlayerVM.setBackgroundPlaybackEnabled(libraryStore.backgroundPlaybackEnabled)
            avPlayerVM.setAutomaticPictureInPictureFromInlineAllowed(libraryStore.pictureInPictureEnabled)
            avPlayerVM.setPictureInPictureEnabled(true)
            avPlayerVM.setVolume(volume)
            avPlayerVM.setMuted(isMuted)
            avPlayerVM.setPlaybackRate(rate)
            if let lockedSpeed {
                avPlayerVM.speedBoostModel.restoreLockedState(
                    restoredRate: lockedSpeed.restoredRate,
                    activeBoostRate: lockedSpeed.activeBoostRate,
                    playerViewModel: avPlayerVM)
                avPlayerVM.commitLockedPlaybackRate(lockedSpeed.activeBoostRate)
            }
            avPlayerVM.setPlaybackIntent(true)
            avPlayerVM.play()
            handoffPlayerViewModel = avPlayerVM
            didCreateHybridPlayer = true
        } else {
            return false
        }

        let providedGeometry =
            (preferredFrameInWindow == nil || preferredWindow == nil) ? playerWindowFrameProvider?() : nil
        let outgoingSnapshot = playerViewModel.makePlaybackTransitionSnapshot()
        let session = SystemMiniPlayerCoordinator.RetainedSession(
            video: detail, selectedCID: selectedCID, playVariants: playVariants,
            selectedPlayVariant: selectedPlayVariant, currentPlayURLData: currentPlayURLData,
            isDanmakuEnabled: isDanmakuEnabled, hasResolvedDetailMetadata: hasResolvedDetailMetadata,
            stablePlayerIdentity: stablePlayerIdentity, playerViewModel: handoffPlayerViewModel,
            recordsPlaybackHistory: playbackOptions.recordsPlaybackHistory, api: api, libraryStore: libraryStore)
        if playbackOptions.explicitOfflineCID != nil,session.currentExplicitOfflineRoute==nil {
            if didCreateHybridPlayer{handoffPlayerViewModel.stop(reason:.navigation)}
            return false
        }
        if didCreateHybridPlayer {
            playerViewModel.deactivateStandbyPictureInPictureAnchor()
        }
        guard
            SystemMiniPlayerCoordinator.shared.beginMiniPlayer(
                with: session, preferredFrameInWindow: preferredFrameInWindow ?? providedGeometry?.frame,
                preferredWindow: preferredWindow ?? providedGeometry?.window)
        else {
            if didCreateHybridPlayer {
                handoffPlayerViewModel.stop(reason: .navigation)
                playerViewModel.syncStandbyPictureInPictureAnchorIfNeeded()
            }
            return false
        }
        if didCreateHybridPlayer {
            playerViewModel.stop(reason: .replacedByAnotherPlayer)
        }
        relinquishReferenceToRetainedPlayer(handoffPlayerViewModel)
        didTransferToSystemMiniPlayer = true
        isPlaybackInvalidatedForNavigation = true
        isPlaybackTerminatedForNavigation = true
        isPlaybackStopPending = false
        clearPlaybackTransitionPlayer()
        if let outgoingSnapshot {
            playbackTransitionSnapshot = outgoingSnapshot
            playbackTransitionFallbackCoverURL = playbackTransitionCoverURL()
            playbackTransitionOpacity = 1
        }
        stopAndClearStablePlayer(stopsActivePlayer: false, clearsTransition: false)
        cancelPlaybackWorkForNavigation()
        resetPlaybackRecoveryStateForNavigation()
        return true
    }
    func stopPlaybackForNavigation() {
        guard !isPlaybackInvalidatedForNavigation else { return }
        // A late SwiftUI disappearance of a previously covered host must not
        // suspend the route that UIKit has already confirmed visible again.
        guard isExitingVideoDetailRoute || isAwaitingRelatedVideoReturnPlayback
            || isRouteVisibleForPlaybackReturn?() != true else { return }
        if handoffToSystemMiniPlayerIfEligible() { return }
        let resumeTime = currentPlaybackResumeTime()
        let currentPositionIsKnown: Bool = {
            guard let player = stablePlayerViewModel else { return pendingRecoveryResumeTime != nil }
            if player.lastUserSeekAt != nil {
                return player.isUserSeeking ? player.lastExplicitSeekTarget != nil : player.currentTime.isFinite
            }
            if let snapshotTime = player.playbackSnapshot().currentTime, snapshotTime.isFinite {
                return snapshotTime > 0 || (player.hasPresentedPlayback && pendingRecoveryResumeTime == nil)
            }
            return (player.currentTime.isFinite && player.currentTime > 0) || pendingRecoveryResumeTime != nil
        }()
        let suspendedState = stablePlayerViewModel?.pendingNavigationResumeState()
        pendingNavigationResumeTime = Self.resolveNavigationExitResumeTime(
            currentResumeTime: resumeTime,
            currentPositionIsKnown: currentPositionIsKnown,
            suspendedResumeTime: suspendedState?.resumeTime,
            suspendedShouldResumePlayback: suspendedState?.shouldResumePlayback)
        shouldResumePlaybackAfterCancelledNavigation = suspendedState?.shouldResumePlayback ?? currentPlaybackIntent()
        videoListenPlaybackSessionStore.removeState(for: detail)
        pendingVideoListenPlaybackSessionState = nil
        hasPendingNavigationInterruption = true
        if isMacReferenceRoute {
            if let player=stablePlayerViewModel {
                _=player.saveReferenceHistoryProgress(resumeTime,duration:player.duration,closing:true)
            }
        }else if playbackOptions.recordsPlaybackHistory {
            Self.flushPlaybackHistoryProgress(
                video: detail, cid: selectedCID ?? detail.cid, resumeTime: resumeTime, libraryStore: libraryStore,
                api: api)
        }
        if let tap = startupTapIntent, let cid = selectedCID, cid > 0,
           tap.bvid == detail.bvid {
            StartupTapMeasurementLedger.shared.invalidateResumeLaunchForNavigation(tap,
                owner:startupDiagnosticsOwnerID,cid:cid)
        }
        isPlaybackTerminatedForNavigation = true
        isPlaybackInvalidatedForNavigation = true
        if isAwaitingRelatedVideoReturnPlayback {
            stablePlayerViewModel?.stopPictureInPictureIfNeeded()
            stablePlayerViewModel?.pauseForNavigation()
            RelatedVideoSuspendedPlaybackRegistry.shared.registerSuspended(self)
            return
        }
        RelatedVideoSuspendedPlaybackRegistry.shared.unregister(self)
        stablePlayerViewModel?.pauseForNavigation()
        isPlaybackStopPending = true
        if hasCompletedNavigationExitTransition { finishPlaybackStopAfterNavigationTransition() }
    }
    static func flushPlaybackHistoryProgress(
        video: VideoItem, cid: Int?, resumeTime: TimeInterval, libraryStore: LibraryStore, api: BiliAPIClient
    ) {
        guard BiliSharedHistoryPolicy.isEligible(progress: resumeTime,
            threshold: libraryStore.playbackHistorySyncThresholdSeconds,
            incognito: libraryStore.incognitoModeEnabled) else { return }
        let duration = video.duration.map(TimeInterval.init)
        libraryStore.recordPlaybackProgress(video: video, cid: cid, progress: resumeTime, duration: duration)
        guard let owner = api.playbackHistoryWriteOwner() else { return }
        let report = SharedPlaybackHistoryReport(aid: video.aid, cid: cid, progress: resumeTime, duration: duration,
            bvid: video.bvid, pgcSeasonID: video.pgcSeasonID, pgcEpisodeID: video.pgcEpisodeID)
        Task { try? await api.reportVideoHistory(report, owner: owner) }
    }
    func finishPlaybackStopAfterNavigationTransition(expectedGeneration: UInt64? = nil) {
        guard expectedGeneration == nil || expectedGeneration == navigationLifecycleGeneration else { return }
        // UIKit calls transition completion for a covering push as well as a pop.
        // A covered related page still owns its suspended slot until it returns,
        // is evicted, or really leaves the hierarchy.
        if isAwaitingRelatedVideoReturnPlayback {
            guard isExitingVideoDetailRoute else { return }
            isAwaitingRelatedVideoReturnPlayback = false
            if isPlaybackInvalidatedForNavigation { isPlaybackStopPending = true }
        }
        RelatedVideoSuspendedPlaybackRegistry.shared.unregister(self)
        guard isPlaybackStopPending else {
            guard !didTransferToSystemMiniPlayer else { return }
            hasCompletedNavigationExitTransition = true
            if isExitingVideoDetailRoute {
                if !isPlaybackInvalidatedForNavigation {
                    stopPlaybackForNavigation()
                } else if stablePlayerViewModel != nil {
                    stopAndClearStablePlayer()
                }
            }
            return
        }
        isPlaybackStopPending = false
        hasCompletedNavigationExitTransition = false
        cancelPlaybackWorkForNavigation()
        currentPlayURLData = nil
        currentPlayURLContextScope = nil
        evictedNavigationIntent = nil
        clearVideoListenAudioVariants()
        selectedPlayVariant = nil
        if state.isLoading { state = .idle }
        finishPlaybackStartupWaiters(with: nil)
        playURLState = .idle
        stopAndClearStablePlayer()
        resetPlaybackRecoveryStateForNavigation()
    }
    func evictSuspendedPlayerForDeepNavigationStack() {
        guard isAwaitingRelatedVideoReturnPlayback, !didTransferToSystemMiniPlayer else { return }
        if pendingNavigationResumeTime == nil {
            let resumeTime = currentPlaybackResumeTime()
            if resumeTime > 0.25 { pendingNavigationResumeTime = resumeTime }
        }
        let variant = selectedPlayVariant
        if evictedNavigationIntent == nil {
            evictedNavigationIntent = .init(bvid: detail.bvid, cid: selectedCID,
                scope: currentPlayURLContextScope ?? currentPlaybackSourceContextScope(),
                rate: stablePlayerViewModel?.playbackRateForCrossVideoCarryOver, quality: variant?.quality, codec: variant?.codec,
                dynamicRange: variant?.dynamicRange, resolution: variant?.resolution, frameRate: variant?.frameRate)
        }
        stopAndClearStablePlayer()
        // An old selected URL is not a cache receipt. Return through the existing
        // identity- and expiry-checked startup broker; preserve global caches and
        // page metadata. A local offline variant has no signed URL to renew.
        if variant?.videoURL?.isFileURL != true {
            currentPlayURLData = nil
            clearVideoListenAudioVariants()
            selectedPlayVariant = nil
            playVariants = []
            playURLState = .idle
        }
    }
    func stopPlaybackForDeallocation() {
        RelatedVideoSuspendedPlaybackRegistry.shared.unregister(self)
        guard !didTransferToSystemMiniPlayer else { return }
        isAwaitingRelatedVideoReturnPlayback = false
        if !isPlaybackInvalidatedForNavigation { stopPlaybackForNavigation() }
        isPlaybackStopPending = true
        finishPlaybackStopAfterNavigationTransition()
    }
    func stopAndClearStablePlayer(stopsActivePlayer: Bool = true, clearsTransition: Bool = true) {
        if stopsActivePlayer { stablePlayerViewModel?.stop() }
        stablePlayerViewModel = nil
        if clearsTransition { clearPlaybackTransitionPlayer() }
        stablePlayerIdentity = nil
        stablePlayerErrorCancellable = nil
        stablePlayerFirstFrameCancellable = nil
        stablePlayerEndedResetCancellables.removeAll()
        endedOverlayController.reset()
        syncPlayerIdentityRenderStore()
    }
    private func cancelPlaybackWorkForNavigation() {
        cancelVideoListenQueueTasks(resetSession: false)
        cancelSupplementalWork()
        Self.cancelMediaWarmupsPreservingCache()
        cancelRelatedLoad()
        cancelCommentsLoadingTask()
        clearCommentThreadLoads()
        resetDanmakuLoad(clearItems: true, clearMask: true)
        detailLoadingTask?.cancel()
        detailLoadingTask = nil
        detailLoadingToken = nil
        cancelSponsorBlockTask()
        sponsorBlockSegments = []
        sponsorBlockRemoteSegments = []
        sponsorBlockViewPoints = []
        sponsorBlockLocalSubtitleCues = []
        sponsorBlockSubtitleCueCID = nil
        sponsorBlockIdentity = nil
        renderStoreSyncTask?.cancel()
        renderStoreSyncTask = nil
        pendingRenderStoreSyncs = []
        renderStoreSyncGeneration += 1
    }
    func resetPlaybackRecoveryBudgetsForExplicitUserRetry() {
        playbackRecoveryAttemptCount = 0
        playbackRecoveryCoordinator.reset()
        failedPlayVariantIDs.removeAll()
        sameRepresentationRouteRetryBudget.resetForExplicitUserChange()
        noDeclaredCandidatesAttemptOwner.resetForExplicitUserRetry()
        chainFailedVideoURLMemory.clear()
    }
    private func resetPlaybackRecoveryStateForNavigation() {
        pendingVideoListenPlaybackIntent = nil
        pendingPageSwitchPlaybackIntent = nil
        cancelVideoListenSleepTimer()
        playbackFallbackMessage = nil
        clearManualPlayVariantSelection()
        failedPlayVariantIDs.removeAll()
        sameRepresentationRouteRetryBudget.resetForExplicitUserChange()
        chainFailedVideoURLMemory.clear()
        noDeclaredCandidatesAttemptOwner.invalidate()
        playbackRecoveryAttemptCount = 0
        playbackRecoveryCoordinator.reset()
        lastBufferingCDNRefreshCount = 0
        cancelPlaybackRecoveryReloadTask()
        cancelBufferingCDNRefreshTask()
        lastUserSeekAt = nil
        resumeDiagnostics = .none
    }
    func handlePlaybackEnded() {
        guard !isPlaybackInvalidatedForNavigation, !isPlaybackTerminatedForNavigation else { return }
        if playbackContentMode == .audioOnly {
            handleVideoListenPlaybackEnded()
        } else {
            handleStandardVideoPlaybackEnded()
        }
    }
    func handleStandardVideoPlaybackEnded() {
        guard playbackContentMode == .video, !isPlaybackInvalidatedForNavigation, !isPlaybackTerminatedForNavigation
        else { return }
        recordAutoPlayVisitedKey(for: detail)
        let cachedSeason =
            (detail.isPGCEpisode && videoListenPgcSeasonID == detail.pgcSeasonID) ? videoListenPgcSeasonInfo : nil
        if videoListenSleepTimerOption == .endOfCurrent {
            cancelVideoListenSleepTimer()
            stablePlayerViewModel?.pause()
            showEndedRecommendations(caption: "已按定时关闭暂停", pgcSeasonInfo: cachedSeason)
            PlayerMetricsLog.record(
                .playbackRecovery, metricsID: detail.bvid, title: detail.title,
                message: "sleepTimer action=pauseAtEndOfCurrent mode=video")
            return
        }
        // 播完自动切到下一条 replaces the playback order in the portrait player; never both.
        if handlePortraitFeedPlaybackEndIfNeeded() { return }
        let order = libraryStore.videoPlaybackOrder
        switch order {
        case .pause:
            showEndedRecommendations(caption: nil, pgcSeasonInfo: cachedSeason)
            return
        case .singleCycle:
            replayCurrentVideoFromBeginning()
            return
        case .listOrder, .listCycle, .autoPlayRelated: break
        }
        let (sourceBVID, sourceCID) = (detail.bvid, selectedCID)
        let needsPgcSeasonLoad = detail.isPGCEpisode && cachedSeason == nil
        let currentAction = VideoPlaybackCompletionResolver.resolve(
            order: order, detail: detail, selectedCID: selectedCID, pgcSeasonInfo: cachedSeason,
            relatedVideos: playbackRelatedRecommendations,
            visitedRelatedKeys: autoPlayRelatedVisitedKeys)
        let needsRelatedLoad =
            order == .autoPlayRelated && !detail.isPGCEpisode && currentAction == .pause && related.isEmpty
            && relatedState == .idle
        if !needsPgcSeasonLoad && !needsRelatedLoad {
            performStandardPlaybackCompletionAction(currentAction, pgcSeasonInfo: cachedSeason)
            return
        }
        playbackCompletionTask?.cancel()
        let token = UUID()
        playbackCompletionTaskToken = token
        playbackCompletionTask = Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            defer {
                if self.playbackCompletionTaskToken == token {
                    self.playbackCompletionTask = nil
                    self.playbackCompletionTaskToken = nil
                }
            }
            let pgcSeason = needsPgcSeasonLoad ? await self.resolvedPgcSeasonInfoIfNeeded() : cachedSeason
            if needsRelatedLoad { await self.loadRelated(forceRefresh: false) }
            guard !Task.isCancelled, self.playbackCompletionTaskToken == token, self.playbackContentMode == .video,
                !self.isPlaybackInvalidatedForNavigation, !self.isPlaybackTerminatedForNavigation,
                self.isCurrentPlaybackContext(bvid: sourceBVID, cid: sourceCID)
            else { return }
            let resolvedAction = VideoPlaybackCompletionResolver.resolve(
                order: self.libraryStore.videoPlaybackOrder, detail: self.detail, selectedCID: self.selectedCID,
                pgcSeasonInfo: pgcSeason, relatedVideos: self.playbackRelatedRecommendations,
                visitedRelatedKeys: self.autoPlayRelatedVisitedKeys)
            self.performStandardPlaybackCompletionAction(
                resolvedAction, pgcSeasonInfo: pgcSeason, alreadyAttemptedDataLoad: true)
        }
    }
    private func recordAutoPlayVisitedKey(for video: VideoItem) {
        let key = VideoListenQueueBuilder.contentKey(for: video)
        if !key.isEmpty { autoPlayRelatedVisitedKeys.insert(key) }
    }
    func replayCurrentVideoFromBeginning() {
        endedOverlayController.reset()
        isAwaitingInitialManualPlayback = false
        isAwaitingRelatedVideoReturnPlayback = false
        stablePlayerViewModel?.seek(to: 0)
        stablePlayerViewModel?.play()
        PlayerMetricsLog.record(
            .playbackRecovery, metricsID: detail.bvid, title: detail.title,
            message: "playbackOrder action=replayCurrent order=\(libraryStore.videoPlaybackOrder.rawValue)")
    }
    func performEndedOverlayCandidate(_ candidate: PlayerEndedOverlayCandidate) {
        endedOverlayController.reset()
        switch candidate.target {
        case .page(let cid, let pageNumber, let part, let duration):
            let targetPage = detail.pages?.first(where: { $0.cid == cid })
                ?? VideoPage(cid: cid, page: pageNumber, part: part, duration: duration, dimension: nil)
            prepareAutomaticCompletionAdvance(
                logAction: "endedOverlay.selectPage target=p\(targetPage.page ?? 0)", visitedVideo: nil)
            selectPage(targetPage, cancelsCompletionTask: true)
        case .ugcSeasonEpisode(let video):
            prepareAutomaticCompletionAdvance(
                logAction: "endedOverlay.selectUgcSeason target=\(video.bvid)", visitedVideo: video)
            selectUgcSeasonEpisode(video, startsFromBeginning: true)
        case .pgcEpisode(let video):
            prepareAutomaticCompletionAdvance(
                logAction: "endedOverlay.selectPgcEpisode target=ep\(video.pgcEpisodeID ?? 0)", visitedVideo: video)
            selectPgcEpisode(video, startsFromBeginning: true)
        case .relatedVideo(let video):
            selectRelatedVideoInPlace(video)
        }
    }
    func refreshEndedOverlayCandidatesIfVisible(pgcSeasonInfo: PgcSeasonInfo? = nil, isLoading: Bool = false) {
        guard endedOverlayController.mode.isVisible else { return }
        let resolvedSeason = pgcSeasonInfo
            ?? ((detail.isPGCEpisode && videoListenPgcSeasonID == detail.pgcSeasonID) ? videoListenPgcSeasonInfo : nil)
        let nextAction: VideoPlaybackCompletionAction? = {
            if case .autoAdvanceCountdown(let target, _, _, _) = endedOverlayController.mode {
                switch target.target {
                case .relatedVideo(let video): return .selectRelatedVideo(video)
                case .ugcSeasonEpisode(let video): return .selectUgcSeasonEpisode(video)
                case .pgcEpisode(let video): return .selectPgcEpisode(video)
                case .page(let cid, let pageNumber, let part, let duration):
                    let page = detail.pages?.first(where: { $0.cid == cid })
                        ?? VideoPage(cid: cid, page: pageNumber, part: part, duration: duration, dimension: nil)
                    return .selectPage(page)
                }
            }
            return nil
        }()
        let candidates = PlayerEndedOverlayCandidateBuilder.build(
            detail: detail,
            selectedCID: selectedCID,
            pgcSeasonInfo: resolvedSeason,
            relatedVideos: playbackRelatedRecommendations,
            visitedKeys: autoPlayRelatedVisitedKeys,
            nextAction: nextAction)
        endedOverlayController.updateCandidates(candidates, isLoading: isLoading)
    }
    private func showEndedRecommendations(
        caption: String?,
        pgcSeasonInfo: PgcSeasonInfo?,
        alreadyAttemptedDataLoad: Bool = false
    ) {
        let needsRelatedLoad = !alreadyAttemptedDataLoad && !detail.isPGCEpisode && related.isEmpty && relatedState == .idle
        let needsPgcSeasonLoad = !alreadyAttemptedDataLoad && detail.isPGCEpisode && pgcSeasonInfo == nil
        let initialCandidates = PlayerEndedOverlayCandidateBuilder.build(
            detail: detail,
            selectedCID: selectedCID,
            pgcSeasonInfo: pgcSeasonInfo,
            relatedVideos: playbackRelatedRecommendations,
            visitedKeys: autoPlayRelatedVisitedKeys,
            nextAction: nil)
        endedOverlayController.showRecommendations(
            candidates: initialCandidates,
            caption: caption,
            isLoading: needsRelatedLoad || needsPgcSeasonLoad)
        guard needsRelatedLoad || needsPgcSeasonLoad else { return }
        let (sourceBVID, sourceCID) = (detail.bvid, selectedCID)
        Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let loadedSeason = needsPgcSeasonLoad ? await self.resolvedPgcSeasonInfoIfNeeded() : pgcSeasonInfo
            if needsRelatedLoad { await self.loadRelated(forceRefresh: false) }
            guard !Task.isCancelled, self.playbackContentMode == .video,
                !self.isPlaybackInvalidatedForNavigation, !self.isPlaybackTerminatedForNavigation,
                self.isCurrentPlaybackContext(bvid: sourceBVID, cid: sourceCID)
            else { return }
            self.refreshEndedOverlayCandidatesIfVisible(pgcSeasonInfo: loadedSeason, isLoading: false)
        }
    }
    private func performStandardPlaybackCompletionAction(
        _ action: VideoPlaybackCompletionAction,
        pgcSeasonInfo: PgcSeasonInfo? = nil,
        alreadyAttemptedDataLoad: Bool = false
    ) {
        let orderRaw = libraryStore.videoPlaybackOrder.rawValue
        switch action {
        case .pause:
            showEndedRecommendations(
                caption: nil, pgcSeasonInfo: pgcSeasonInfo, alreadyAttemptedDataLoad: alreadyAttemptedDataLoad)
        case .replayCurrent: replayCurrentVideoFromBeginning()
        case .selectPage(let page):
            prepareAutomaticCompletionAdvance(
                logAction: "selectPage target=p\(page.page ?? 0) order=\(orderRaw)", visitedVideo: nil)
            selectPage(page, cancelsCompletionTask: false)
        case .selectUgcSeasonEpisode(let video):
            prepareAutomaticCompletionAdvance(
                logAction: "selectUgcSeason target=\(video.bvid) order=\(orderRaw)", visitedVideo: video)
            selectUgcSeasonEpisode(video, startsFromBeginning: true)
        case .selectPgcEpisode(let video):
            prepareAutomaticCompletionAdvance(
                logAction: "selectPgcEpisode target=ep\(video.pgcEpisodeID ?? 0) order=\(orderRaw)", visitedVideo: video
            )
            selectPgcEpisode(video, startsFromBeginning: true)
        case .selectRelatedVideo(let video):
            let candidates = PlayerEndedOverlayCandidateBuilder.build(
                detail: detail,
                selectedCID: selectedCID,
                pgcSeasonInfo: pgcSeasonInfo,
                relatedVideos: playbackRelatedRecommendations,
                visitedKeys: autoPlayRelatedVisitedKeys,
                nextAction: .selectRelatedVideo(video))
            if let target = candidates.first(where: {
                if case .relatedVideo(let candidateVideo) = $0.target {
                    return VideoListenQueueBuilder.representsSameVideo(candidateVideo, video)
                }
                return false
            }) ?? PlayerEndedOverlayCandidateBuilder.candidate(for: .selectRelatedVideo(video), detail: detail) {
                endedOverlayController.startCountdown(
                    target: target,
                    candidates: candidates,
                    totalSeconds: PlayerEndedOverlayPolicy.defaultCountdownSeconds
                ) { [weak self] in
                    self?.selectRelatedVideoInPlace(video)
                }
            } else {
                selectRelatedVideoInPlace(video)
            }
        }
    }
    private func prepareAutomaticCompletionAdvance(logAction: String, visitedVideo: VideoItem?) {
        isAwaitingInitialManualPlayback = false
        isAwaitingRelatedVideoReturnPlayback = false
        pendingAutomaticPlaybackIntent = true
        if let visitedVideo { recordAutoPlayVisitedKey(for: visitedVideo) }
        PlayerMetricsLog.record(
            .playbackRecovery, metricsID: detail.bvid, title: detail.title, message: "playbackOrder action=\(logAction)"
        )
    }
    func selectRelatedVideoInPlace(_ video: VideoItem) {
        if isMacReferenceRoute{
            guard !VideoListenQueueBuilder.representsSameVideo(video,detail) else{return}
            recordAutoPlayVisitedKey(for:video)
            switchMacReferenceContent(to:video,preferredCID:nil)
            return
        }
        guard playbackContentMode == .video, !isPlaybackInvalidatedForNavigation, !isPlaybackTerminatedForNavigation,
            !VideoListenQueueBuilder.representsSameVideo(video, detail)
        else { return }
        let (sourceBVID, sourceCID, identity) = (detail.bvid, selectedCID, videoLoadIdentity(for: video))
        recordAutoPlayVisitedKey(for: video)
        playbackCompletionTask?.cancel()
        let token = UUID()
        playbackCompletionTaskToken = token
        playbackCompletionTask = Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            defer {
                if self.playbackCompletionTaskToken == token {
                    self.playbackCompletionTask = nil
                    self.playbackCompletionTaskToken = nil
                }
            }
            do {
                let fullDetail = try await self.fetchFullDetail(identity: identity, priority: .userInitiated)
                guard !Task.isCancelled, self.playbackCompletionTaskToken == token, self.playbackContentMode == .video,
                    !self.isPlaybackInvalidatedForNavigation, !self.isPlaybackTerminatedForNavigation,
                    self.isCurrentPlaybackContext(bvid: sourceBVID, cid: sourceCID)
                else { return }
                self.applyRelatedVideoInPlaceSwitch(fullDetail)
            } catch {
                guard !Task.isCancelled else { return }
                PlayerMetricsLog.record(
                    .network, metricsID: self.detail.bvid, title: self.detail.title,
                    message:
                        "playbackOrder relatedSwitchFailure target=\(video.bvid) error=\(error.localizedDescription)")
            }
        }
    }
    private func applyRelatedVideoInPlaceSwitch(_ video: VideoItem) {
        guard !isMacReferenceRoute else{return}
        guard playbackContentMode == .video, !isPlaybackInvalidatedForNavigation, !isPlaybackTerminatedForNavigation
        else { return }
        saveCurrentPlaybackProgressBeforeContentSwitch()
        isPlaybackInvalidatedForNavigation = false
        cancelBackgroundTasks()
        cancelCommentsLoadingTask()
        detailLoadingTask?.cancel()
        detailLoadingTask = nil
        detailLoadingToken = nil
        cancelUploaderInteractionTask()
        uploaderInteractionLoadIdentity = nil
        recordAutoPlayVisitedKey(for: video)
        if playbackOptions.recordsPlaybackHistory { libraryStore.recordSessionWatchedVideo(bvid: video.bvid) }
        detail = video
        selectedCID = video.pages?.first?.cid ?? video.cid
        hasResolvedDetailMetadata = true
        manuallySelectedPageCID = nil
        didResolveCloudHistoryResume = true
        pendingPlaybackHistoryResumeTime = nil
        pendingPlaybackHistoryResumeCID = nil
        resumeDiagnostics = .none
        isAwaitingInitialManualPlayback = false
        isAwaitingRelatedVideoReturnPlayback = false
        pendingAutomaticPlaybackIntent = true
        resetPlaybackStateForSelectedPage()
        resetInlineStateForContentSwitch()
        state = .loaded
        syncCommentsRenderStore()
        syncRelatedRenderStore()
        scheduleRelatedLoadIfNeeded()
        scheduleUploaderAndInteractionLoadIfNeeded()
        beginInitialCommentsLoadIfNeeded(waitForPlaybackStart: false)
        PlayerMetricsLog.record(
            .playbackRecovery, metricsID: video.bvid, title: video.title,
            message: "playbackOrder action=selectRelated target=\(video.bvid)")
        pageLoadingTask?.cancel()
        let token = UUID()
        pageLoadingToken = token
        let (targetBVID, targetCID) = (video.bvid, selectedCID)
        pageLoadingTask = Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            defer { self.clearPageLoadingTaskIfCurrent(token) }
            guard !Task.isCancelled, !self.isPlaybackInvalidatedForNavigation, self.pageLoadingToken == token,
                self.detail.bvid == targetBVID, self.selectedCID == targetCID
            else { return }
            await self.loadPlayURL()
        }
    }
    func resolvedPgcSeasonInfoIfNeeded() async -> PgcSeasonInfo? {
        let (seasonID, episodeID) = (detail.pgcSeasonID, detail.pgcEpisodeID)
        if let cached = videoListenPgcSeasonInfo, videoListenPgcSeasonID == seasonID { return cached }
        guard seasonID != nil || episodeID != nil else { return nil }
        do {
            let season = try await api.fetchPgcSeasonInfo(seasonID: seasonID, epID: episodeID)
            guard !Task.isCancelled, detail.pgcSeasonID == seasonID else { return nil }
            videoListenPgcSeasonInfo = season
            videoListenPgcSeasonID = seasonID
            if playbackContentMode == .audioOnly { updateVideoListenRemoteNavigationAvailability() }
            return season
        } catch {
            PlayerMetricsLog.record(
                .network, metricsID: detail.bvid, title: detail.title,
                message: "pgcSeasonLoad failure=\(error.localizedDescription)")
            return nil
        }
    }
    func scheduleSponsorBlockSegmentsAfterFirstFrame() {
        guard !isPlaybackInvalidatedForNavigation else { return }
        let config = libraryStore.sponsorBlockConfig
        guard config.isEnabled, let cid = selectedCID else {
            resetSponsorBlockSegments()
            return
        }
        let bvid = detail.bvid
        let serverIdentity = config.usesAutoServerRouting ? "auto" : "pinned:\(config.resolvedServerURL.absoluteString)"
        let identity =
            "\(bvid)-\(cid)-\(config.dataSourceMode.rawValue)-\(serverIdentity)-\(config.sortedEnabledCategoryRawValues.joined(separator: ","))"
        if sponsorBlockIdentity == identity {
            recomputeAndApplySponsorBlockSegments(preservesSkippedIDs: true)
            return
        }
        cancelSponsorBlockTask(advancesGeneration: false)
        sponsorBlockGeneration += 1
        let generation = sponsorBlockGeneration
        sponsorBlockTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            defer { if self.sponsorBlockGeneration == generation { self.sponsorBlockTask = nil } }
            let isStillCurrent = {
                !Task.isCancelled && !self.isPlaybackInvalidatedForNavigation
                    && self.sponsorBlockGeneration == generation && self.selectedCID == cid
                    && "\(self.detail.bvid)-\(cid)" == "\(bvid)-\(cid)"
            }
            guard isStillCurrent(), await self.waitForFirstFrameOrFailure(), isStillCurrent() else { return }
            if config.dataSourceMode != .remoteOnly {
                self.recomputeAndApplySponsorBlockSegments(preservesSkippedIDs: true)
            }
            if config.dataSourceMode == .localOnly {
                self.sponsorBlockIdentity = identity
                self.sponsorBlockRemoteSegments = []
                self.recomputeAndApplySponsorBlockSegments(preservesSkippedIDs: true)
            } else {
                do {
                    let targetServerURL: URL? = config.usesAutoServerRouting ? nil : config.resolvedServerURL
                    let remote = try await self.sponsorBlockService.fetchSkipSegments(
                        bvid: bvid, cid: cid, categories: config.sortedEnabledCategoryRawValues,
                        serverURL: targetServerURL)
                    guard isStillCurrent() else { return }
                    self.sponsorBlockIdentity = identity
                    self.sponsorBlockRemoteSegments = remote
                    self.recomputeAndApplySponsorBlockSegments(preservesSkippedIDs: true)
                } catch {
                    guard isStillCurrent() else { return }
                    self.sponsorBlockIdentity = nil
                    self.sponsorBlockRemoteSegments = []
                    self.recomputeAndApplySponsorBlockSegments(preservesSkippedIDs: true)
                }
            }
            if config.dataSourceMode != .remoteOnly && config.localSubtitlesEnabled
                && self.sponsorBlockRemoteSegments.isEmpty
            {
                self.scheduleLocalSponsorSubtitleFetchIfNeeded(cid: cid)
            }
        }
    }
    func resetSponsorBlockSegments() {
        VideoDetailSponsorBlockComputeState.table.object(forKey: self)?.reset()
        cancelSponsorBlockTask()
        sponsorBlockSegments = []
        sponsorBlockRemoteSegments = []
        sponsorBlockViewPoints = []
        sponsorBlockLocalSubtitleCues = []
        sponsorBlockSubtitleCueCID = nil
        sponsorBlockIdentity = nil
        stablePlayerViewModel?.setSponsorBlockSegments([], isEnabled: false)
    }
    func applySponsorBlockSegmentsToPlayer(preservesSkippedIDs: Bool = false) {
        guard !isPlaybackInvalidatedForNavigation else { return }
        stablePlayerViewModel?.setSponsorBlockSegments(
            sponsorBlockSegments, isEnabled: libraryStore.sponsorBlockEnabled,
            preservesSkippedIDs: preservesSkippedIDs
        ) { [sponsorBlockService] event in
            guard event.segment.source == .remote else { return }
            await sponsorBlockService.reportViewed(
                uuid: event.segment.uuid, serverBaseURL: event.segment.remoteServerBaseURL)
        }
    }
    func cancelSponsorBlockTask(advancesGeneration: Bool = true) {
        sponsorBlockTask?.cancel()
        sponsorBlockTask = nil
        sponsorBlockSubtitleFetchTask?.cancel()
        sponsorBlockSubtitleFetchTask = nil
        if advancesGeneration {
            sponsorBlockGeneration += 1
            VideoDetailSponsorBlockComputeState.table.object(forKey: self)?.cancelPendingCompute()
        }
    }
    func updateSponsorBlockViewPoints(_ viewPoints: [VideoViewPoint], forCID cid: Int) {
        guard selectedCID == cid else { return }
        sponsorBlockViewPoints = viewPoints
        refreshLocalSponsorBlockSegmentsIfNeeded()
    }
    func refreshLocalSponsorBlockSegmentsIfNeeded() {
        guard !isPlaybackInvalidatedForNavigation else { return }
        let config = libraryStore.sponsorBlockConfig
        guard config.isEnabled, config.dataSourceMode != .remoteOnly else { return }
        recomputeAndApplySponsorBlockSegments(preservesSkippedIDs: true)
    }
    func recomputeAndApplySponsorBlockSegments(preservesSkippedIDs: Bool) {
        let config = libraryStore.sponsorBlockConfig
        let computeState = VideoDetailSponsorBlockComputeState.forViewModel(self)
        guard config.isEnabled else {
            computeState.cancelPendingCompute()
            if !sponsorBlockSegments.isEmpty {
                sponsorBlockSegments = []
                applySponsorBlockSegmentsToPlayer(preservesSkippedIDs: false)
            }
            return
        }
        if config.dataSourceMode == .remoteOnly {
            computeState.cancelPendingCompute()
            let merged = LocalSponsorBlockDetector.mergeSegments(
                remote: sponsorBlockRemoteSegments, local: [], enabledCategories: config.enabledCategories)
            guard merged != sponsorBlockSegments || !preservesSkippedIDs else { return }
            sponsorBlockSegments = merged
            applySponsorBlockSegmentsToPlayer(preservesSkippedIDs: preservesSkippedIDs)
            return
        }
        computeState.pendingPreservesSkippedIDs = computeState.pendingPreservesSkippedIDs && preservesSkippedIDs
        computeState.computeGeneration &+= 1
        computeState.computeTask?.cancel()
        let expectedComputeGen = computeState.computeGeneration
        let expectedSBGen = sponsorBlockGeneration
        let expectedCID = selectedCID
        let remoteSnapshot = (config.dataSourceMode == .localOnly) ? [] : sponsorBlockRemoteSegments
        let enabledCategories = config.enabledCategories
        let subtitleCues = subtitleRenderStore.primaryLoadedCuesForSponsorBlock
            ?? (sponsorBlockSubtitleCueCID == selectedCID ? sponsorBlockLocalSubtitleCues : [])
        let durationSec = Double(resolvedCommentTimestampDurationSeconds ?? detail.duration ?? 0)
        let input = LocalSponsorDetectionInput(
            viewPoints: sponsorBlockViewPoints, comments: comments, subtitleCues: subtitleCues,
            danmakuItems: danmakuItems, videoDurationSeconds: durationSec,
            enableChapters: config.localChaptersEnabled, enableComments: config.localCommentsEnabled,
            enableSubtitles: config.localSubtitlesEnabled, enableDanmaku: config.localDanmakuEnabled)
        let danmakuRevision = danmakuItemsRevision
        let previousCache = computeState.cache
        computeState.computeTask = Task.detached(priority: .utility) { [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            var nextCache = previousCache
            let local = nextCache.detect(input: input, danmakuRevision: danmakuRevision)
            let merged = LocalSponsorBlockDetector.mergeSegments(
                remote: remoteSnapshot, local: local, enabledCategories: enabledCategories)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, !self.isPlaybackInvalidatedForNavigation,
                    self.sponsorBlockGeneration == expectedSBGen,
                    self.selectedCID == expectedCID,
                    self.libraryStore.sponsorBlockConfig.isEnabled
                else { return }
                let state = VideoDetailSponsorBlockComputeState.forViewModel(self)
                guard state.computeGeneration == expectedComputeGen else { return }
                state.cache = nextCache
                state.computeTask = nil
                let effectivePreservesSkippedIDs = state.pendingPreservesSkippedIDs
                state.pendingPreservesSkippedIDs = true
                guard merged != self.sponsorBlockSegments || !effectivePreservesSkippedIDs else { return }
                self.sponsorBlockSegments = merged
                self.applySponsorBlockSegmentsToPlayer(preservesSkippedIDs: effectivePreservesSkippedIDs)
            }
        }
    }
    func scheduleLocalSponsorSubtitleFetchIfNeeded(cid: Int) {
        guard !isPlaybackInvalidatedForNavigation, selectedCID == cid else { return }
        let config = libraryStore.sponsorBlockConfig
        guard config.isEnabled, config.dataSourceMode != .remoteOnly, config.localSubtitlesEnabled else { return }
        guard sponsorBlockSubtitleCueCID != cid, subtitleRenderStore.primaryLoadedCuesForSponsorBlock == nil else { return }
        guard let track = subtitleRenderStore.tracks.first(where: { !$0.lan.hasPrefix("ai-") && ($0.subtitleURLV2 != nil || $0.subtitleURL != nil) })
            ?? subtitleRenderStore.tracks.first(where: { $0.subtitleURLV2 != nil || $0.subtitleURL != nil })
        else { return }
        let urlCandidates = [track.subtitleURLV2, track.subtitleURL].compactMap { $0 }.filter { !$0.isEmpty }
        guard let cueScope=subtitleRenderStore.subtitleCueScope,cueScope.cid==cid,!urlCandidates.isEmpty else { return }
        sponsorBlockSubtitleFetchTask?.cancel()
        sponsorBlockSubtitleFetchTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            for rawURL in urlCandidates {
                guard !Task.isCancelled, !self.isPlaybackInvalidatedForNavigation, self.selectedCID == cid else { return }
                if let cues = try? await self.api.fetchVideoSubtitleCues(subtitleURL:rawURL,declaredTrack:track,cid:cid,expectedScope:cueScope), !cues.isEmpty {
                    guard !Task.isCancelled, !self.isPlaybackInvalidatedForNavigation, self.selectedCID == cid
                    else { return }
                    self.sponsorBlockSubtitleCueCID = cid
                    self.sponsorBlockLocalSubtitleCues = cues
                    self.refreshLocalSponsorBlockSegmentsIfNeeded()
                    return
                }
            }
        }
    }
}

private nonisolated struct LocalSponsorSignalCache: Sendable {
    private struct ChaptersKey: Equatable, Sendable {
        let count: Int
        let durationBucket: Int
        let digest: Int
    }
    private struct CommentsKey: Equatable, Sendable {
        let count: Int
        let durationBucket: Int
        let digest: Int
    }
    private struct SubtitlesKey: Equatable, Sendable {
        let count: Int
        let durationBucket: Int
        let digest: Int
    }
    private struct DanmakuKey: Equatable, Sendable {
        let revision: Int
        let count: Int
        let durationBucket: Int
        let commentJumpHints: [LocalSponsorBlockDetector.CommentJumpHint]
    }

    private var chaptersKey: ChaptersKey?
    private var chapterSegments: [SponsorBlockSegment] = []
    private var commentsKey: CommentsKey?
    private var commentSegments: [SponsorBlockSegment] = []
    private var commentJumpHints: [LocalSponsorBlockDetector.CommentJumpHint] = []
    private var subtitlesKey: SubtitlesKey?
    private var subtitleSegments: [SponsorBlockSegment] = []
    private var danmakuKey: DanmakuKey?
    private var danmakuSegments: [SponsorBlockSegment] = []

    mutating func detect(input: LocalSponsorDetectionInput, danmakuRevision: Int) -> [SponsorBlockSegment] {
        let durationBucket = Int(input.videoDurationSeconds.rounded())
        let resolvedChapters: [SponsorBlockSegment]
        if input.enableChapters {
            let key = Self.makeChaptersKey(input.viewPoints, durationBucket: durationBucket)
            if chaptersKey != key {
                chapterSegments = LocalSponsorBlockDetector.detectFromViewPoints(
                    input.viewPoints, duration: input.videoDurationSeconds)
                chaptersKey = key
            }
            resolvedChapters = chapterSegments
        } else {
            resolvedChapters = []
        }

        let resolvedCommentSegments: [SponsorBlockSegment]
        let resolvedJumpHints: [LocalSponsorBlockDetector.CommentJumpHint]
        if input.enableComments {
            let key = Self.makeCommentsKey(input.comments, durationBucket: durationBucket)
            if commentsKey != key {
                let output = LocalSponsorBlockDetector.detectFromComments(
                    input.comments, duration: input.videoDurationSeconds)
                commentSegments = output.segments
                commentJumpHints = output.jumpHints
                commentsKey = key
            }
            resolvedCommentSegments = commentSegments
            resolvedJumpHints = commentJumpHints
        } else {
            resolvedCommentSegments = []
            resolvedJumpHints = []
        }

        let resolvedSubtitles: [SponsorBlockSegment]
        if input.enableSubtitles {
            let key = Self.makeSubtitlesKey(input.subtitleCues, durationBucket: durationBucket)
            if subtitlesKey != key {
                subtitleSegments = LocalSponsorBlockDetector.detectFromSubtitles(
                    input.subtitleCues, duration: input.videoDurationSeconds)
                subtitlesKey = key
            }
            resolvedSubtitles = subtitleSegments
        } else {
            resolvedSubtitles = []
        }

        let resolvedDanmaku: [SponsorBlockSegment]
        if input.enableDanmaku {
            let key = DanmakuKey(
                revision: danmakuRevision, count: input.danmakuItems.count,
                durationBucket: durationBucket, commentJumpHints: resolvedJumpHints)
            if danmakuKey != key {
                danmakuSegments = LocalSponsorBlockDetector.detectFromDanmaku(
                    input.danmakuItems, duration: input.videoDurationSeconds,
                    commentJumpHints: resolvedJumpHints)
                danmakuKey = key
            }
            resolvedDanmaku = danmakuSegments
        } else {
            resolvedDanmaku = []
        }

        let all = resolvedChapters + resolvedCommentSegments + resolvedSubtitles + resolvedDanmaku
        return LocalSponsorBlockDetector.corroborateLocalSegments(all)
    }

    private static func makeChaptersKey(_ viewPoints: [VideoViewPoint], durationBucket: Int) -> ChaptersKey {
        var hasher = Hasher()
        for vp in viewPoints {
            hasher.combine(Int((vp.from * 10).rounded()))
            hasher.combine(Int((vp.to * 10).rounded()))
            hasher.combine(vp.content)
        }
        return ChaptersKey(count: viewPoints.count, durationBucket: durationBucket, digest: hasher.finalize())
    }

    private static func makeCommentsKey(_ comments: [Comment], durationBucket: Int) -> CommentsKey {
        var hasher = Hasher()
        for comment in comments {
            hasher.combine(comment.rpid)
            hasher.combine(comment.like ?? 0)
            hasher.combine(comment.isPinned)
            hasher.combine(comment.isUpLiked)
            hasher.combine(comment.content?.message?.utf8.count ?? 0)
        }
        return CommentsKey(count: comments.count, durationBucket: durationBucket, digest: hasher.finalize())
    }

    private static func makeSubtitlesKey(_ cues: [VideoSubtitleCue], durationBucket: Int) -> SubtitlesKey {
        var hasher = Hasher()
        if let first = cues.first {
            hasher.combine(Int((first.from * 10).rounded()))
            hasher.combine(first.content)
        }
        if let last = cues.last {
            hasher.combine(Int((last.to * 10).rounded()))
            hasher.combine(last.content)
        }
        if cues.count > 2 {
            let mid = cues[cues.count / 2]
            hasher.combine(Int((mid.from * 10).rounded()))
            hasher.combine(mid.content)
        }
        return SubtitlesKey(count: cues.count, durationBucket: durationBucket, digest: hasher.finalize())
    }
}

@MainActor
private final class VideoDetailSponsorBlockComputeState {
    static let table = NSMapTable<AnyObject, VideoDetailSponsorBlockComputeState>.weakToStrongObjects()
    static func forViewModel(_ viewModel: VideoDetailViewModel) -> VideoDetailSponsorBlockComputeState {
        if let existing = table.object(forKey: viewModel) { return existing }
        let created = VideoDetailSponsorBlockComputeState()
        table.setObject(created, forKey: viewModel)
        return created
    }

    var computeGeneration: UInt64 = 0
    var computeTask: Task<Void, Never>?
    var pendingPreservesSkippedIDs = true
    var cache = LocalSponsorSignalCache()

    func cancelPendingCompute() {
        computeGeneration &+= 1
        computeTask?.cancel()
        computeTask = nil
    }

    func reset() {
        cancelPendingCompute()
        pendingPreservesSkippedIDs = true
        cache = LocalSponsorSignalCache()
    }
}
