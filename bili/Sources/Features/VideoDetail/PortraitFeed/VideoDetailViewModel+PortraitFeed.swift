import AVFoundation
import Combine
import Foundation
import UIKit

#if DEBUG
    @MainActor enum PortraitFeedStandbyTestHooks {
        static var airPlayRouteActiveOverride: Bool?
    }
#endif

/// 播完自动切到下一条 (Issue #78): what a natural end of the current video does in the portrait player.
nonisolated enum PortraitFeedAutoAdvancePolicy {
    enum Decision: Equatable, Sendable {
        /// The setting is off or the portrait player is not on screen: the playback order applies as before.
        case keepPlaybackOrder
        /// Page to the next video of the portrait feed instead of the playback order.
        case advance
        /// Neither pages nor runs the playback order (in the background, or after a drag to the end).
        case stayAtEnd
    }
    /// A seek this close before the end means the user's drag, not the video, reached the end.
    static let recentUserSeekInterval: TimeInterval = 1.5
    static func decision(
        isEnabled: Bool, isPresentationActive: Bool, isApplicationActive: Bool, isPortraitPlayerOnScreen: Bool,
        isUserSeeking: Bool, secondsSinceUserSeek: TimeInterval?
    ) -> Decision {
        guard isEnabled, isPresentationActive else { return .keepPlaybackOrder }
        guard isApplicationActive else { return .stayAtEnd }
        guard isPortraitPlayerOnScreen else { return .keepPlaybackOrder }
        if isUserSeeking { return .stayAtEnd }
        if let secondsSinceUserSeek, secondsSinceUserSeek >= 0, secondsSinceUserSeek < recentUserSeekInterval {
            return .stayAtEnd
        }
        return .advance
    }
}

/// Pure UI decision; never waits on playback, changes media or grants audio.
nonisolated enum ReferencePortraitStandbyVisualHandoffPolicy {
    enum Decision:Equatable,Sendable {case promoted,holdPreview,cover}
    static let deadlineNanoseconds:UInt64=350_000_000
    static func decide(promoted:Bool,exactPending:Bool,deadlineElapsed:Bool)->Decision {
        if promoted{return .promoted}
        return exactPending && !deadlineElapsed ? .holdPreview:.cover
    }
}

@MainActor struct PortraitFeedStandbyEntry {
    let bvid: String
    let cid: Int
    let playURLData: PlayURLData
    let playVariants: [PlayVariant]
    let selectedVariant: PlayVariant
    let playerViewModel: PlayerStateViewModel
    // Nil when the standby cannot enter the automatic DASH audio planner.
    var backupAudioPreferenceSnapshot: Bool? = nil
    // Pure speculative common READY proof; no foreground receipt/permission
    // is minted until an actual confirmed swipe claims the same producer.
    var referenceReceipt:SharedSpeculativePlaybackPlanReceipt?=nil
    var referenceSource:PlayerStreamSource?=nil
    var referenceOriginID:UUID?=nil
    /// Revocable preview-only owner, deliberately not a foreground receipt.
    /// Actual remote range admission cannot rely solely on the UI actor.
    var referencePreviewAuthority:SharedReferenceOwnerAuthority?=nil
}

/// Portrait player behavior of the detail view model (Issue #78). Swiping reuses the in-place content switch
/// that 合集 episodes use, so the page, its player session, danmaku, history and settings stay the same objects.
extension VideoDetailViewModel {
    var isPortraitFeedPresentationActive: Bool { portraitFeed?.isPresentationActive == true }
    /// Late pagination can outlive the visible page. Never let it take focus from a newly opened player.
    func canPreloadPortraitNeighbors(for bvid: String) -> Bool {
        isPortraitFeedPresentationActive && !isExitingVideoDetailRoute && !isPlaybackTerminatedForNavigation
            && !isPlaybackStopPending && isCurrentVideoContext(bvid: bvid)
    }
    var allowsPortraitFeedPaging: Bool {
        isPortraitFeedPresentationActive && portraitFeed?.allowsVerticalPaging == true
            && playbackContentMode == .video && !isPlaybackInvalidatedForNavigation
            && !isPlaybackTerminatedForNavigation && stablePlayerViewModel?.isFullscreenScreenLocked != true
    }
    nonisolated static func isPortraitFeedStandbyEngineEligible(
        libraryPreference: PlaybackEnginePreference,
        settingsPreference: PlaybackEnginePreference,
        isAirPlayRouteActive: Bool
    ) -> Bool {
        if isAirPlayRouteActive { return false }
        return libraryPreference != .mpv && settingsPreference != .mpv
    }
    var isPortraitFeedStandbyEngineEligible: Bool {
        #if DEBUG
            let isAirPlayRouteActive =
                PortraitFeedStandbyTestHooks.airPlayRouteActiveOverride
                ?? DLNACastSessionManager.shared.isAirPlayRouteActive
        #else
            let isAirPlayRouteActive = DLNACastSessionManager.shared.isAirPlayRouteActive
        #endif
        return Self.isPortraitFeedStandbyEngineEligible(
            libraryPreference: libraryStore.playbackEnginePreference,
            settingsPreference: PlayerSettings.shared.playbackEnginePreference,
            isAirPlayRouteActive: isAirPlayRouteActive)
    }
    private func portraitStandbyBackupAudioPreference(for variant: PlayVariant) -> Bool? {
        guard libraryStore.effectivePlaybackCDNPreference == .automatic, variant.audioStream != nil else {
            return nil
        }
        return libraryStore.prefersBackupAudioURL
    }
    private func isPortraitFeedStandbyEntryUsable(_ entry: PortraitFeedStandbyEntry, bvid: String, cid: Int) -> Bool {
        if let candidate=entry.referenceReceipt {
            guard isMacReferenceRoute,isPortraitFeedStandbyEngineEligible,
                  libraryStore.playbackEnginePreference == .avPlayer,
                  let origin=macReferenceReceipt,origin.id==entry.referenceOriginID,origin.isCurrentScope(),
                  entry.bvid==bvid,entry.cid==cid,entry.referenceSource != nil,
                  entry.referencePreviewAuthority?.isLive==true,
                  !entry.playerViewModel.isTerminated,!entry.playerViewModel.isStandbyPrewarmFailed,
                  let catalog=origin.catalogIfCurrent,catalog.isCurrentSpeculativeReceipt(candidate)
            else{return false}
            return true
        }
        // An old independently-selected standby must never enter a shared route.
        guard !isMacReferenceRoute else{return false}
        return isPortraitFeedStandbyEngineEligible
            && entry.bvid == bvid
            && entry.cid == cid
            && entry.backupAudioPreferenceSnapshot == portraitStandbyBackupAudioPreference(for: entry.selectedVariant)
            && !entry.playerViewModel.isTerminated
            && !entry.playerViewModel.isStandbyPrewarmFailed
    }
    func canBeginPortraitFeedLiveStandbyHandoff(for video: VideoItem, previewPlayer: AVPlayer?) -> Bool {
        guard let previewPlayer,
            let targetCID = Self.portraitPlaybackCID(for: video),
            let entry = portraitFeedStandbyEntry,
            isPortraitFeedStandbyEntryUsable(entry, bvid: video.bvid, cid: targetCID)
        else { return false }
        // A completed paused preview may be held visually while the actual
        // confirmed Catalog owner resolves. This is not native promotion.
        if entry.referenceReceipt != nil && !entry.playerViewModel.isStandbyReady{return false}
        return entry.playerViewModel.standbyPreviewAVPlayer === previewPlayer
    }
    func hasPendingReferencePortraitLiveHandoff(for video:VideoItem,previewPlayer:AVPlayer?)->Bool {
        guard let previewPlayer,let entry=pendingReferencePortraitStandby,
              detail.bvid==video.bvid,entry.bvid==video.bvid,
              pendingReferencePortraitStandbyScopeIsCurrent(),
              entry.playerViewModel.standbyPreviewAVPlayer===previewPlayer else{return false}
        return true
    }
    private func pendingReferencePortraitStandbyScopeIsCurrent()->Bool {
        guard let entry=pendingReferencePortraitStandby,let candidate=entry.referenceReceipt,
              let routeID=pendingReferencePortraitStandbyOwnerID,
              let pending=activeMacReferencePending,pending.id==routeID,pending.ownerAuthority.isLive,
              pending.bvid==entry.bvid,detail.bvid==entry.bvid,
              !isPlaybackInvalidatedForNavigation,!isPlaybackTerminatedForNavigation,
              UIApplication.shared.applicationState == .active,isPortraitFeedStandbyEngineEligible,
              libraryStore.playbackEnginePreference == .avPlayer,
              !entry.playerViewModel.isTerminated,!entry.playerViewModel.isStandbyPrewarmFailed,
              PlayURLMediaExpiration.isReusable(expirationDate:candidate.expiresAt),
              api.macReferenceCoordinator.catalog.startupSpeculationIdentity(candidate.movie)==candidate.key else{return false}
        // Confirmed claim may already have detached the unopened READY
        // package. The speculative broker is not a valid current-demand
        // predicate here; exact actual foreground receipt still gates bind.
        return true
    }
    func observePendingReferencePortraitStandbyScope() {
        guard let pendingID=pendingReferencePortraitStandbyOwnerID,pendingReferencePortraitStandby != nil else{return}
        pendingReferenceStandbyCancellables.removeAll()
        let retireIfInvalid:@MainActor @Sendable ()->Void={[weak self] in
            guard let self,self.pendingReferencePortraitStandbyOwnerID==pendingID else{return}
            if !self.pendingReferencePortraitStandbyScopeIsCurrent(){
                self.clearPendingReferencePortraitStandby()
                self.portraitFeed?.pagingPresenter?.portraitFeedUpdateStandbyPreview(for:nil,player:nil)
            }
        }
        let notifications=NotificationCenter.default
        Publishers.Merge(notifications.publisher(for:.biliPlaybackNetworkClassDidChange),
            notifications.publisher(for:.biliPlaybackConnectivityDidChange))
            .sink{_ in Task{@MainActor in retireIfInvalid()}}.store(in:&pendingReferenceStandbyCancellables)
        sessionStore.$accountConfigurationVersion.dropFirst()
            .sink{_ in Task{@MainActor in retireIfInvalid()}}.store(in:&pendingReferenceStandbyCancellables)
        libraryStore.objectWillChange
            .sink{_ in Task{@MainActor in retireIfInvalid()}}.store(in:&pendingReferenceStandbyCancellables)
        notifications.publisher(for:UIApplication.willResignActiveNotification)
            .sink{[weak self] _ in Task{@MainActor in
                guard let self,self.pendingReferencePortraitStandbyOwnerID==pendingID else{return}
                self.clearPendingReferencePortraitStandby()
                self.portraitFeed?.pagingPresenter?.portraitFeedUpdateStandbyPreview(for:nil,player:nil)
            }}.store(in:&pendingReferenceStandbyCancellables)
    }
    func clearPendingReferencePortraitStandby(stopsPending:Bool=true) {
        let entry=pendingReferencePortraitStandby
        pendingReferenceStandbyCancellables.removeAll()
        pendingReferencePortraitStandby=nil;pendingReferencePortraitStandbyOwnerID=nil
        entry?.referencePreviewAuthority?.retire()
        if stopsPending,let entry,stablePlayerViewModel !== entry.playerViewModel {
            entry.playerViewModel.stop(reason:.replacedByAnotherPlayer)
        }
    }
    func clearPortraitFeedStandby() {
        clearPendingReferencePortraitStandby()
        portraitFeedStandbyTask?.cancel()
        portraitFeedStandbyTask = nil
        referencePortraitStandbyCancellables.removeAll()
        portraitFeed?.pagingPresenter?.portraitFeedUpdateStandbyPreview(for: nil, player: nil)
        if let entry = portraitFeedStandbyEntry {
            portraitFeedStandbyEntry = nil
            entry.referencePreviewAuthority?.retire()
            entry.playerViewModel.stop(reason: .replacedByAnotherPlayer)
        }
    }
    func consumePortraitFeedStandby(for bvid: String, cid: Int) -> PortraitFeedStandbyEntry? {
        guard let entry = portraitFeedStandbyEntry,
            isPortraitFeedStandbyEntryUsable(entry, bvid: bvid, cid: cid)
        else {
            clearPortraitFeedStandby()
            return nil
        }
        // This is the actual confirmed swipe, not a press/hover. Pause
        // speculative admissions before the new Catalog claim removes READY.
        // Only a genuinely completed native standby may cross that boundary.
        if entry.referenceReceipt != nil {
            guard entry.playerViewModel.reserveReferenceStandbyForConfirmedTransfer() else {
                clearPortraitFeedStandby();return nil
            }
            // Native exclusive range gate has closed before retiring this
            // speculative lease. Real confirmed bind switches to its own
            // independent route authority; no old speculative HTTP may start.
            entry.referencePreviewAuthority?.retire()
        }
        portraitFeedStandbyTask?.cancel()
        portraitFeedStandbyTask = nil
        referencePortraitStandbyCancellables.removeAll()
        portraitFeedStandbyEntry = nil
        return entry
    }
    func preparePortraitFeedCommit(to video: VideoItem) {
        guard allowsPortraitFeedPaging, video.bvid != detail.bvid else { return }
        if isMacReferenceRoute {
            // Press is not confirmation; keep only an exact current preview,
            // never reserve or transfer its native ownership at this edge.
            if let entry=portraitFeedStandbyEntry,
               !isPortraitFeedStandbyEntryUsable(entry,bvid:video.bvid,cid:Self.portraitPlaybackCID(for:video) ?? entry.cid) {
                clearPortraitFeedStandby()
            }
            portraitFeed?.prepareReferencePortraitCommit(to:video);return
        }
        let api = self.api
        let preferredQuality = libraryStore.effectivePreferredVideoQuality
        let cdnPreference = libraryStore.effectivePlaybackCDNPreference
        let targetCID = Self.portraitPlaybackCID(for: video)
        let hasStandby: Bool
        if let entry = portraitFeedStandbyEntry, let targetCID,
            isPortraitFeedStandbyEntryUsable(entry, bvid: video.bvid, cid: targetCID)
        {
            hasStandby = true
        } else {
            if let entry = portraitFeedStandbyEntry,
                !isPortraitFeedStandbyEngineEligible
                    || entry.backupAudioPreferenceSnapshot != portraitStandbyBackupAudioPreference(for: entry.selectedVariant)
                    || entry.playerViewModel.isTerminated
                    || entry.playerViewModel.isStandbyPrewarmFailed
            {
                clearPortraitFeedStandby()
            }
            hasStandby = false
        }
        Task(priority: .userInitiated) {
            await VideoPreloadCenter.shared.prioritizePlayback(for: video)
            guard !hasStandby else { return }
            await VideoPreloadCenter.shared.preloadPlayInfo(
                video, api: api, preferredQuality: preferredQuality, cdnPreference: cdnPreference,
                priority: .userInitiated, warmsMedia: true, mediaWarmupMode: .full, mediaWarmupDelay: 0,
                preloadSource: "portraitFeedCommit")
        }
    }
    func preparePortraitFeedStandby(for nextVideo: VideoItem) {
        if isMacReferenceRoute {prepareReferencePortraitStandby(for:nextVideo);return}
        let nextCID = Self.portraitPlaybackCID(for: nextVideo)
        guard isPortraitFeedStandbyEngineEligible,
            PortraitFeedStandbyPolicy.shouldPrewarmStandby(
                allowsVerticalPaging: portraitFeed?.allowsVerticalPaging == true,
                isPresentationActive: isPortraitFeedPresentationActive,
                isAudioOnly: playbackContentMode == .audioOnly,
                isConservativeNetwork: PlaybackEnvironment.current.shouldPreferConservativePlayback,
                isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled,
                currentBVID: detail.bvid, nextBVID: nextVideo.bvid, nextCID: nextCID),
            let nextCID
        else {
            clearPortraitFeedStandby()
            return
        }
        if let existing = portraitFeedStandbyEntry,
            isPortraitFeedStandbyEntryUsable(existing, bvid: nextVideo.bvid, cid: nextCID)
        {
            portraitFeed?.pagingPresenter?.portraitFeedUpdateStandbyPreview(
                for: nextVideo, player: existing.playerViewModel.standbyPreviewAVPlayer)
            return
        }
        clearPortraitFeedStandby()
        let targetBVID = nextVideo.bvid
        let preferredQuality = adaptiveStartupPreferredQuality
        let cookieHeader = sessionStore.cookieHeader()
        let cdnPreference = libraryStore.effectivePlaybackCDNPreference
        portraitFeedStandbyTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            guard let data = await VideoPreloadCenter.shared.cachedOrPendingPlayURL(
                for: targetBVID, cid: nextCID, page: nil, waitsForPending: true,
                preferredQuality: preferredQuality, maximumPendingWait: 2_500_000_000)
            else { return }
            guard !Task.isCancelled, self.allowsPortraitFeedPaging,
                self.isPortraitFeedStandbyEngineEligible,
                self.libraryStore.effectivePlaybackCDNPreference == cdnPreference,
                let currentNext = self.portraitFeed?.neighbor(.next),
                currentNext.bvid == targetBVID,
                Self.portraitPlaybackCID(for: currentNext) == nextCID,
                self.detail.bvid != targetBVID
            else {
                if !self.isPortraitFeedStandbyEngineEligible { self.clearPortraitFeedStandby() }
                return
            }
            let variants = self.playVariants(from: data)
            guard let variant = self.preferredDefaultVariant(in: variants, preferredQuality: preferredQuality),
                variant.isPlayable
            else { return }
            #if DEBUG
                let fixtureEngine: PlayerRenderingEngine? =
                    UITestVideoDetailNetworkFixture.isEnabled ? UITestPlayerRenderingEngine() : nil
            #else
                let fixtureEngine: PlayerRenderingEngine? = nil
            #endif
            let backupAudioPreference = self.portraitStandbyBackupAudioPreference(for: variant)
            let standbyPlayer = PlayerStateViewModel(
                videoURL: variant.videoURL, audioURL: variant.audioURL,
                videoStream: variant.videoStream, audioStream: variant.audioStream, advertisedAudio: data.dash?.audio ?? [],
                alternateVideoRenditions: [], title: nextVideo.title,
                authorName: nextVideo.owner?.name, referer: "https://www.bilibili.com/video/\(targetBVID)",
                durationHint: nextVideo.duration.map(TimeInterval.init), resumeTime: 0,
                startupResumePolicy: .deferred, dynamicRange: variant.dynamicRange,
                cdnPreference: cdnPreference, metricsID: targetBVID,
                httpHeaders: BiliHLSManifestBuilder.httpHeaders(
                    referer: "https://www.bilibili.com/video/\(targetBVID)", cookieHeader: nil),
                artworkURL: nextVideo.portraitFeedCoverURL, playbackContentMode: .video, engine: fixtureEngine,
                prefersBackupAudioURL: backupAudioPreference ?? PlaybackAudioURLPolicy.defaultValue)
            standbyPlayer.prepareForStandbyPrewarm()
            guard !standbyPlayer.isStandbyPrewarmFailed, !standbyPlayer.isTerminated else {
                standbyPlayer.stop(reason: .replacedByAnotherPlayer)
                self.clearPortraitFeedStandby()
                return
            }
            self.portraitFeedStandbyEntry = PortraitFeedStandbyEntry(
                bvid: targetBVID, cid: nextCID, playURLData: data, playVariants: variants,
                selectedVariant: variant, playerViewModel: standbyPlayer,
                backupAudioPreferenceSnapshot: backupAudioPreference)
            self.portraitFeed?.pagingPresenter?.portraitFeedUpdateStandbyPreview(
                for: nextVideo, player: standbyPlayer.standbyPreviewAVPlayer)
        }
    }
    /// Actual AV native standby from the common speculative Ready receipt.
    /// The active foreground route remains untouched; no old PlayURL or
    /// independent rendition/audio planner is called. Only one visible
    /// next-neighbor standby can own the platform media resources.
    private func prepareReferencePortraitStandby(for nextVideo:VideoItem) {
        guard isPortraitFeedStandbyEngineEligible,libraryStore.playbackEnginePreference == .avPlayer,
              playbackContentMode == .video,let origin=macReferenceReceipt,origin.isCurrentScope(),
              let catalog=origin.catalogIfCurrent,stablePlayerViewModel?.hasPresentedPlayback==true,
              stablePlayerViewModel?.isPreparing==false,stablePlayerViewModel?.isBuffering==false,
              UIApplication.shared.applicationState == .active,
              PortraitFeedStandbyPolicy.shouldPrewarmStandby(
                allowsVerticalPaging:portraitFeed?.allowsVerticalPaging==true,isPresentationActive:isPortraitFeedPresentationActive,
                isAudioOnly:false,isConservativeNetwork:PlaybackEnvironment.current.shouldPreferConservativePlayback,
                isLowPowerModeEnabled:ProcessInfo.processInfo.isLowPowerModeEnabled,
                currentBVID:detail.bvid,nextBVID:nextVideo.bvid,nextCID:Self.portraitPlaybackCID(for:nextVideo)),
              let currentNext=portraitFeed?.neighbor(.next),currentNext.bvid==nextVideo.bvid,
              let candidate=catalog.speculativePlanReceipt(for:Movie(nextVideo),expectedCID:Self.portraitPlaybackCID(for:nextVideo)),
              let manifest=candidate.plan.manualManifest
        else{clearPortraitFeedStandby();return}
        if let entry=portraitFeedStandbyEntry,
           entry.referenceReceipt?.matchesExactSpeculativeReceipt(candidate)==true,
           isPortraitFeedStandbyEntryUsable(entry,bvid:candidate.movie.bvid,cid:candidate.cid) {
            portraitFeed?.pagingPresenter?.portraitFeedUpdateStandbyPreview(for:nextVideo,player:entry.playerViewModel.standbyPreviewAVPlayer)
            return
        }
        clearPortraitFeedStandby()
        let variant=candidate.plan.variant
        let base=PlayerStreamSource(metricsID:candidate.movie.bvid,videoURL:variant.videoURL,audioURL:variant.audioURL,
            videoStream:variant.videoStream,audioStream:variant.audioStream,alternateVideoRenditions:[],
            referer:"https://www.bilibili.com/",httpHeaders:SharedPlaybackTransport.playbackHeaders(referer:"https://www.bilibili.com/",cookieHeader:nil),
            title:candidate.details.title ?? nextVideo.title,durationHint:nextVideo.duration.map(TimeInterval.init),
            isLiveStream:false,isLiveHLS:false,liveHLSFormat:nil,resumeTime:0,dynamicRange:variant.dynamicRange,
            cdnPreference:candidate.plan.networkSelection.preference,requestedCDNPreference:candidate.plan.networkSelection.preference,
            playbackContentMode:.video,advertisedAudio:manifest.data.dash?.audio ?? [],prefersBackupAudioURL:manifest.backup)
        guard let source=ReferencePlaybackContext.speculativeAVSource(plan:candidate.plan,base:base),
              let scopeOwner=catalog.makeSpeculativeSecurityOwner(candidate) else{return}
        let previewAuthority=SharedReferenceOwnerAuthority(id:UUID()),originAuthority=origin.referenceOwnerAuthority
        let securityOwner:@Sendable ()->Bool={
            previewAuthority.isLive && originAuthority.isLive && scopeOwner()
        }
        let player=PlayerStateViewModel(videoURL:source.videoURL,audioURL:source.audioURL,videoStream:source.videoStream,
            audioStream:source.audioStream,advertisedAudio:source.advertisedAudio,alternateVideoRenditions:source.alternateVideoRenditions,
            title:source.title,authorName:candidate.details.owner?.name,referer:source.referer,durationHint:source.durationHint,
            resumeTime:0,startupResumePolicy:.deferred,dynamicRange:source.dynamicRange,cdnPreference:source.cdnPreference,
            requestedCDNPreference:source.requestedCDNPreference,metricsID:source.metricsID,httpHeaders:source.httpHeaders,
            artworkURL:nextVideo.portraitFeedCoverURL,playbackContentMode:.video,engine:AVPlayerHLSBridgeEngine(),
            prefersBackupAudioURL:source.prefersBackupAudioURL)
        portraitFeedStandbyEntry=PortraitFeedStandbyEntry(bvid:candidate.movie.bvid,cid:candidate.cid,
            playURLData:manifest.data,playVariants:[variant],selectedVariant:variant,playerViewModel:player,
            backupAudioPreferenceSnapshot:manifest.backup,referenceReceipt:candidate,referenceSource:source,
            referenceOriginID:origin.id,referencePreviewAuthority:previewAuthority)
        let owns:@MainActor @Sendable ()->Bool={[weak self,weak player,weak origin] in
            guard securityOwner(),let self,let player,let origin,self.macReferenceReceipt===origin,origin.isCurrentScope(),
                  self.portraitFeedStandbyEntry?.playerViewModel===player,
                  self.portraitFeedStandbyEntry?.referenceReceipt?.matchesExactSpeculativeReceipt(candidate)==true,
                  self.canPreloadPortraitNeighbors(for:origin.movie.bvid),self.isPortraitFeedStandbyEngineEligible,
                  self.libraryStore.playbackEnginePreference == .avPlayer,
                  (self.portraitFeed?.neighbor(.next)?.bvid==candidate.movie.bvid ||
                    // Actual PortraitFeedSession.commit updates the index
                    // before the synchronous switch adapter reserves READY.
                    (self.portraitFeed?.currentVideo?.bvid==candidate.movie.bvid && self.detail.bvid==origin.movie.bvid)),
                  UIApplication.shared.applicationState == .active,let catalog=origin.catalogIfCurrent
            else{return false}
            return catalog.isCurrentSpeculativeReceipt(candidate)
        }
        guard player.prepareForReferenceStandbyPrewarm(receipt:candidate,ownerCurrent:owns,securityOwner:securityOwner,catalog:catalog) else{
            clearPortraitFeedStandby();return
        }
        // Proactively retire even an already-buffered idle item on account,
        // network, app-state or relevant policy transitions. The exact
        // media admission closure remains the authority for every range.
        let retireIfInvalid:@MainActor @Sendable ()->Void={[weak self,weak player] in
            guard let self,let player,self.portraitFeedStandbyEntry?.playerViewModel===player else{return}
            if !owns(){self.clearPortraitFeedStandby()}
        }
        let notifications=NotificationCenter.default
        Publishers.Merge(notifications.publisher(for:.biliPlaybackNetworkClassDidChange),
            notifications.publisher(for:.biliPlaybackConnectivityDidChange))
            .sink{_ in Task{@MainActor in retireIfInvalid()}}.store(in:&referencePortraitStandbyCancellables)
        sessionStore.$accountConfigurationVersion.dropFirst()
            .sink{_ in Task{@MainActor in retireIfInvalid()}}.store(in:&referencePortraitStandbyCancellables)
        libraryStore.objectWillChange
            .sink{_ in Task{@MainActor in retireIfInvalid()}}.store(in:&referencePortraitStandbyCancellables)
        notifications.publisher(for:UIApplication.willResignActiveNotification)
            .sink{[weak self,weak player] _ in
                Task{@MainActor in
                    guard let self,let player,self.portraitFeedStandbyEntry?.playerViewModel===player else{return}
                    self.clearPortraitFeedStandby()
                }
            }.store(in:&referencePortraitStandbyCancellables)
        portraitFeed?.pagingPresenter?.portraitFeedUpdateStandbyPreview(for:nextVideo,player:player.standbyPreviewAVPlayer)
    }
    func retireMismatchedReferencePortraitStandby(next:VideoItem?) {
        guard let entry=portraitFeedStandbyEntry,entry.referenceReceipt != nil else{return}
        guard let next,isPortraitFeedStandbyEntryUsable(entry,bvid:next.bvid,
            cid:Self.portraitPlaybackCID(for:next) ?? entry.cid) else{clearPortraitFeedStandby();return}
    }
    /// Switches the page to `video` without leaving it. Only the current video plays, outputs audio and
    /// reports history; every pending request of the previous video is cancelled or ignored on arrival.
    /// `startsPlayback` is 播完自动切到下一条: the next video plays although the one before has stopped at its end.
    func switchToPortraitFeedVideo(_ video: VideoItem, startsPlayback: Bool = false) {
        guard allowsPortraitFeedPaging, !VideoListenQueueBuilder.representsSameVideo(video, detail) else { return }
        if isMacReferenceRoute {
            let targetCID=Self.portraitPlaybackCID(for:video)
            let standby:PortraitFeedStandbyEntry?
            if let targetCID,portraitFeedStandbyEntry?.referenceReceipt != nil {
                standby=consumePortraitFeedStandby(for:video.bvid,cid:targetCID)
            }else{clearPortraitFeedStandby();standby=nil}
            // Actual shared Catalog still admits and claims this confirmed
            // swipe. A warm native candidate can only attach afterwards.
            pendingAutomaticPlaybackIntent = startsPlayback ? true : nil
            portraitFeedNeedsInlineContentReload = true
            switchMacReferenceContent(to:video,preferredCID:targetCID,referenceStandby:standby)
            return
        }
        playbackCompletionTask?.cancel()
        playbackCompletionTask = nil
        playbackCompletionTaskToken = nil
        cancelSupplementalWork()
        cancelRelatedLoadingTask()
        isAwaitingInitialManualPlayback = !startsPlayback && !libraryStore.videoDetailAutoplayEnabled
        isAwaitingRelatedVideoReturnPlayback = false
        pendingAutomaticPlaybackIntent = startsPlayback ? true : nil
        if playbackOptions.recordsPlaybackHistory { libraryStore.recordSessionWatchedVideo(bvid: video.bvid) }
        let previousPlaybackRate = stablePlayerViewModel?.playbackRateForCrossVideoCarryOver ?? .x10
        let targetCID = Self.portraitPlaybackCID(for: video)
        let standbyHit: PortraitFeedStandbyEntry?
        if let targetCID {
            standbyHit = consumePortraitFeedStandby(for: video.bvid, cid: targetCID)
        } else {
            clearPortraitFeedStandby()
            standbyHit = nil
        }
        applySwitchedVideoContent(
            video, targetCID: targetCID, didResolveResume: !playbackOptions.resumesPlaybackHistory,
            reloadsInlineContent: false, setsLoadedState: true)
        portraitFeedNeedsInlineContentReload = true
        if portraitFeed?.activeStreamSource != .story {
            beginCloudHistoryResumeFetchIfNeeded()
        }
        let switchedBVID = video.bvid
        if let targetCID {
            if let standby = standbyHit {
                currentPlayURLData = standby.playURLData
                playVariants = standby.playVariants
                selectedPlayVariant = standby.selectedVariant
                playURLState = .loaded
                lastPlayURLSource = "portraitStandby"
                stablePlayerIdentity = playerIdentity(for: standby.selectedVariant)
                stablePlayerErrorCancellable = nil
                stablePlayerFirstFrameCancellable = nil
                configureStablePlayerStartupCallbacks(standby.playerViewModel)
                let shouldAutoplay = startsPlayback || libraryStore.videoDetailAutoplayEnabled
                standby.playerViewModel.setInitialManualPlaybackPrompt(
                    isAwaitingInitialManualPlayback && !shouldAutoplay)
                standby.playerViewModel.setRelatedVideoReturnPlaybackPrompt(false)
                stablePlayerViewModel = standby.playerViewModel
                syncPlayerIdentityRenderStore()
                observePlaybackErrors(standby.playerViewModel, variant: standby.selectedVariant)
                observeFirstFrameMetrics(
                    standby.playerViewModel, variant: standby.selectedVariant,
                    resumeCandidate: PlaybackResumeCandidate(
                        time: 0, sourceTitle: "视频流预解码", reason: "Standby 接管", cid: targetCID))
                applySponsorBlockSegmentsToPlayer()
                scheduleSponsorBlockSegmentsAfterFirstFrame()
                standby.playerViewModel.promoteFromStandbyPrewarm(
                    shouldAutoplay: shouldAutoplay, playbackRate: previousPlaybackRate)
                scheduleDanmakuLoadIfNeeded()
            } else {
                startPagePlayURLLoadTask { vm, token in
                    vm.pageLoadingToken == token && vm.detail.bvid == switchedBVID && vm.selectedCID == targetCID
                }
            }
            trackBackgroundTask(Task(priority: .utility) { [weak self] in
                guard let self, self.isCurrentVideoContext(bvid: switchedBVID) else { return }
                // Rapid multi-swipes cancel intermediate auxiliary requests before hitting network.
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled, self.isCurrentVideoContext(bvid: switchedBVID) else { return }
                if self.libraryStore.videoDetailAutoplayEnabled {
                    _ = await self.waitForPlaybackStartupRelease(acceptsFailure: true)
                }
                guard !Task.isCancelled, self.isCurrentVideoContext(bvid: switchedBVID) else { return }
                if Self.hasCompletePortraitFeedMetadata(video) {
                    await self.loadInteractionState(aid: video.aid, bvid: switchedBVID)
                } else {
                    await self.refreshDetailMetadata()
                }
            })
        } else {
            playURLState = .loading
            trackBackgroundTask(Task(priority: .userInitiated) { [weak self] in
                await self?.resolvePortraitFeedPlayback(for: switchedBVID)
            })
        }
        PlayerMetricsLog.record(
            .playbackRecovery, metricsID: video.bvid, title: video.title,
            message:
                "portraitFeed action=switch target=\(video.bvid) auto=\(startsPlayback ? 1 : 0) standby=\(standbyHit != nil ? 1 : 0)")
    }
    nonisolated static func portraitPlaybackCID(for video: VideoItem) -> Int? {
        if let cid = video.cid, cid > 0 { return cid }
        return video.pages?.first(where: { $0.cid > 0 })?.cid
    }
    /// Official Story feed items already include `aid`, `cid`, `owner`, `stat`, and `dimension`, so swiping
    /// can skip `fetchVideoDetail` (avoiding a second full-tree `detail` overwrite) and only load interaction state.
    nonisolated static func hasCompletePortraitFeedMetadata(_ video: VideoItem) -> Bool {
        guard portraitPlaybackCID(for: video) != nil,
            let aid = video.aid, aid > 0,
            let owner = video.owner, owner.mid > 0, owner.name.trimmedNil != nil,
            video.stat?.like != nil,
            video.dimension?.aspectRatio != nil
        else { return false }
        return true
    }
    /// Resolve missing playback metadata separately. A profile or interaction request must never block the stream.
    private func resolvePortraitFeedPlayback(for bvid: String) async {
        guard isCurrentVideoContext(bvid: bvid), !isPlaybackTerminatedForNavigation else { return }
        do {
            let resolved = try await fetchFullDetail(identity: detailLoadIdentity, priority: .userInitiated)
            guard isCurrentVideoContext(bvid: bvid), !isPlaybackTerminatedForNavigation else { return }
            guard let cid = Self.portraitPlaybackCID(for: resolved) else {
                playURLState = .failed("没有找到视频 CID，无法请求播放地址")
                return
            }
            detail = detail.mergingFilledValues(from: resolved)
            selectedCID = cid
            hasResolvedDetailMetadata = true
            state = .loaded
            syncCommentsRenderStore()
            beginCloudHistoryResumeFetchIfNeeded()
            scheduleUploaderAndInteractionLoadIfNeeded()
            await loadPlayURL()
        } catch {
            guard isCurrentVideoContext(bvid: bvid), !isPlaybackTerminatedForNavigation else { return }
            playURLState = .failed(error.localizedDescription)
        }
    }
    func retryPortraitFeedPlayback() async {
        guard allowsPortraitFeedPaging, !playURLState.isLoading else { return }
        if isMacReferenceRoute {
            clearPortraitFeedStandby()
            // A retry is a fresh explicit admission, never a second take of a
            // spent pending receipt or the independent legacy fetch chain.
            await reloadMacReferencePlayback()
            return
        }
        let bvid = detail.bvid
        state = .loaded
        playURLState = .loading
        let retry = Task(priority: .userInitiated) { [weak self] in
            guard let self, self.isCurrentVideoContext(bvid: bvid) else { return }
            if let cid = self.selectedCID, cid > 0 {
                await self.retryPlayURL()
            } else {
                await self.resolvePortraitFeedPlayback(for: bvid)
            }
            if self.isCurrentVideoContext(bvid: bvid) { self.portraitFeed?.preloadNeighbors() }
        }
        trackBackgroundTask(retry)
        await retry.value
    }
    /// The detail player's 竖屏 button applies: a regular video, shown as a regular detail page.
    var canEnterPortraitFeedPresentation: Bool {
        !isPortraitFeedPresentationActive && playbackContentMode == .video
            && HomePortraitPlaybackPolicy.isEligible(detail) && !isPlaybackInvalidatedForNavigation
            && !isPlaybackTerminatedForNavigation
    }
    /// A page that came from the portrait player goes back to it. Any other detail page opens single-video portrait
    /// playback (vertical swipe paging is exclusive to the home 「竖屏刷视频」 mode).
    func enterPortraitFeedPresentation() {
        guard canEnterPortraitFeedPresentation else { return }
        if let portraitFeed {
            portraitFeed.resumePresentation(showing: detail)
            return
        }
        let session = PortraitFeedSession(
            startVideo: detail, candidates: [detail], source: nil, allowsVerticalPaging: false)
        portraitFeed = session
        session.activate(owner: self)
    }
    /// Toggles vertical-only filtering inside 「竖屏刷视频」 mode, persisting preference and updating the live queue.
    func setPortraitFeedVerticalOnly(_ enabled: Bool) {
        libraryStore.setPortraitFeedVerticalOnlyEnabled(enabled)
        clearPortraitFeedStandby()
        portraitFeed?.setVerticalOnlyFilter(enabled)
        transientFeedbackToast = VideoDetailTransientToast(
            message: enabled ? "已开启：仅刷竖屏视频" : "已切换：全部推荐视频")
    }
    /// Like button of the portrait player: same toggle as the detail page, with feedback shown as a toast because
    /// the detail page's interaction message is hidden there.
    func togglePortraitFeedLike() {
        guard !isPlaybackInvalidatedForNavigation, !isMutatingLike, !isMutatingInteraction else { return }
        guard sessionStore.isLoggedIn else {
            transientFeedbackToast = VideoDetailTransientToast(message: "登录后才能点赞")
            return
        }
        let bvid = detail.bvid
        Task { @MainActor [weak self] in
            guard let self, self.detail.bvid == bvid else { return }
            let succeeded = await self.toggleLike()
            guard !succeeded, self.detail.bvid == bvid, let message = self.interactionMessage, !message.isEmpty else {
                return
            }
            self.transientFeedbackToast = VideoDetailTransientToast(message: message)
        }
    }
    /// The portrait player's comment button: the video's comments in a sheet over the playing video, the same sheet
    /// dynamic posts use.
    func showPortraitFeedComments() {
        guard !isPlaybackInvalidatedForNavigation else { return }
        guard let aid = detail.aid, aid > 0, let target = commentTarget else {
            transientFeedbackToast = VideoDetailTransientToast(message: "评论信息加载中，请稍后再试")
            return
        }
        portraitComments.subject = CommentsSheetSubject(
            id: "video:\(target.oid):\(target.type)", commentOID: target.oid, commentType: target.type,
            replyCount: detail.stat?.reply, ownerMID: detail.owner?.mid, ownerName: detail.owner?.name,
            ownerFace: detail.owner?.face, referer: "https://www.bilibili.com/video/\(detail.bvid)")
    }
    /// Follow button on the portrait player's uploader row: toggles between following and unfollowing.
    func followFromPortraitFeed() {
        guard !isPlaybackInvalidatedForNavigation, !isMutatingFollow else { return }
        guard sessionStore.isLoggedIn else {
            transientFeedbackToast = VideoDetailTransientToast(message: "登录后才能关注")
            return
        }
        let bvid = detail.bvid
        let wasFollowing = interactionState.isFollowing
        Task { @MainActor [weak self] in
            guard let self, self.isCurrentVideoContext(bvid: bvid), !self.isMutatingInteraction,
                self.sessionStore.isLoggedIn
            else { return }
            if await self.toggleFollow() {
                if !wasFollowing { Haptics.success() } else { Haptics.light() }
            } else if self.detail.bvid == bvid, let message = self.interactionMessage, !message.isEmpty {
                self.transientFeedbackToast = VideoDetailTransientToast(message: message)
            }
        }
    }
    /// 播完自动切到下一条: on a natural end in the portrait player, page to the next video instead of running the
    /// playback order. Returns true when the portrait feed handled the end, so the order never runs as well.
    func handlePortraitFeedPlaybackEndIfNeeded() -> Bool {
        guard let portraitFeed, portraitFeed.allowsVerticalPaging else { return false }
        let player = stablePlayerViewModel
        let window = UIApplication.shared.playbackDetailForegroundKeyWindow
        let isPortraitPlayerOnScreen: Bool = {
            guard let window else { return false }
            if window.bounds.height > window.bounds.width { return true }
            let idiom = window.traitCollection.userInterfaceIdiom
            return idiom == .pad
                || AdaptiveLayoutPolicy.isDuoUnfoldedInnerDisplay(
                    containerSize: window.bounds.size, userInterfaceIdiom: idiom)
        }()
        let decision = PortraitFeedAutoAdvancePolicy.decision(
            isEnabled: libraryStore.portraitFeedAutoAdvanceEnabled,
            isPresentationActive: portraitFeed.isPresentationActive,
            isApplicationActive: UIApplication.shared.applicationState == .active,
            isPortraitPlayerOnScreen: isPortraitPlayerOnScreen,
            isUserSeeking: player?.isUserSeeking == true,
            secondsSinceUserSeek: player?.lastUserSeekAt.map { Date().timeIntervalSince($0) })
        switch decision {
        case .keepPlaybackOrder: return false
        case .stayAtEnd:
            PlayerMetricsLog.record(
                .playbackRecovery, metricsID: detail.bvid, title: detail.title,
                message: "portraitFeed action=autoAdvanceHeld")
            return true
        case .advance:
            PlayerMetricsLog.record(
                .playbackRecovery, metricsID: detail.bvid, title: detail.title,
                message: "portraitFeed action=autoAdvance")
            portraitFeed.advanceAfterPlaybackEnded(bvid: detail.bvid)
            return true
        }
    }
    /// Collapsing to the regular detail page: paging stops and the inline content skipped while swiping loads.
    func endPortraitFeedPresentation() {
        clearPortraitFeedStandby()
        guard let portraitFeed, portraitFeed.isPresentationActive else { return }
        portraitFeed.endPresentation()
        guard portraitFeedNeedsInlineContentReload, !isPlaybackInvalidatedForNavigation else { return }
        portraitFeedNeedsInlineContentReload = false
        scheduleRelatedLoadIfNeeded()
        beginInitialCommentsLoadIfNeeded(waitForPlaybackStart: false)
    }
}

extension VideoDetailViewModel: PortraitFeedSessionHost {
    func showPortraitFeedNotice(_ message: String) {
        transientFeedbackToast = VideoDetailTransientToast(message: message)
    }
    func portraitFeedWatchedBVIDs() -> Set<String> { libraryStore.watchedVideoBVIDs() }
    /// A next page that arrives late only advances while the ended video is still shown, still at its end, the
    /// app is in front and the setting is still on. Replaying, leaving or swiping cancels it.
    func canFinishPortraitFeedAutoAdvance(from bvid: String) -> Bool {
        libraryStore.portraitFeedAutoAdvanceEnabled && isPortraitFeedPresentationActive
            && portraitFeed?.allowsVerticalPaging == true
            && isCurrentVideoContext(bvid: bvid) && !isPlaybackInvalidatedForNavigation
            && !isPlaybackTerminatedForNavigation && stablePlayerViewModel?.playbackPhase == .ended
            && UIApplication.shared.applicationState == .active
    }
}
