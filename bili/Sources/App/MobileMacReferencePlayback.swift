#if os(iOS)
import Foundation
import os
import QuartzCore
import UIKit

/// The normal mobile playback entry uses the shared Mac reference backend.
/// Debug tests may explicitly exercise the old independent path for comparison.
nonisolated enum MacReferencePlaybackMode {
    static let enabledKey="cc.bili.referenceBackend.mac1158.v1"
    static var isEnabled:Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey:enabledKey)
        #else
        true
        #endif
    }
}

@MainActor final class MobileMacReferencePlaybackReceipt:Hashable {
    nonisolated let id:UUID
    nonisolated let referenceOwnerAuthority:SharedReferenceOwnerAuthority
    let movie:Movie
    let video:VideoItem
    let cid:Int
    private(set) var plan:MacDeclaredPlaybackPlan
    let details:DesktopCatalog.Details
    let entryIntent:PlaybackLoadEntryIntent
    let initialWantsPlayback:Bool
    let historyCoordinator:SharedReferenceHistoryCoordinator
    private let explicitHistoryRequest:CloudHistoryReadRequest?
    private(set) var initialResumeTarget:Double
    private(set) var initialHistorySourceCommitted=false
    let trace:DesktopCatalog.ReferenceTrace
    let confirmedAt:Double
    let driverEnteredAt:Double
    let searchReturnedAt:Double
    let streamRequestedAt:Double
    let offMainPreReturnAt:Double?
    let mainResumedAfterOffMainAt:Double?
    let isCardDemand:Bool
    let enginePreference:PlaybackEnginePreference
    private var key:DesktopCatalog.StartupWarmKey
    private let capturedAuth:BiliAccountCredentialSnapshot
    private var foregroundScope:SharedForegroundLinkScope?
    private let commit:DesktopCatalog.StartupCacheCommit?
    private weak var coordinator:MobileMacReferenceCoordinator?
    private var spent=false
    private var nativeSecurityEpoch=SharedReferenceOwnerAuthority(id:UUID())
    private var didCommit=false
    var earlyDASHReservation:SharedReferenceEarlyDASHReservation?

    init(ownerID:UUID,ownerAuthority:SharedReferenceOwnerAuthority,movie:Movie,video:VideoItem,cid:Int,plan:MacDeclaredPlaybackPlan,
        details:DesktopCatalog.Details,entryIntent:PlaybackLoadEntryIntent,initialWantsPlayback:Bool,historyCoordinator:SharedReferenceHistoryCoordinator,
        explicitHistoryRequest:CloudHistoryReadRequest?,explicitResumeTime:Double,trace:DesktopCatalog.ReferenceTrace,confirmedAt:Double,
        driverEnteredAt:Double,searchReturnedAt:Double,streamRequestedAt:Double,
        offMainPreReturnAt:Double?=nil,mainResumedAfterOffMainAt:Double?=nil,key:DesktopCatalog.StartupWarmKey,
        auth:BiliAccountCredentialSnapshot,foregroundScope:SharedForegroundLinkScope?,
        commit:DesktopCatalog.StartupCacheCommit?,coordinator:MobileMacReferenceCoordinator,isCardDemand:Bool,
        enginePreference:PlaybackEnginePreference,nativeSecurityEpoch:SharedReferenceOwnerAuthority?=nil) {
        id=ownerID;referenceOwnerAuthority=ownerAuthority;self.movie=movie;self.video=video;self.cid=cid;self.plan=plan
        self.details=details;self.entryIntent=entryIntent;self.initialWantsPlayback=initialWantsPlayback;self.historyCoordinator=historyCoordinator
        self.explicitHistoryRequest=explicitHistoryRequest
        initialResumeTarget=explicitResumeTime
        self.trace=trace;self.confirmedAt=confirmedAt;self.driverEnteredAt=driverEnteredAt
        self.searchReturnedAt=searchReturnedAt;self.streamRequestedAt=streamRequestedAt
        self.offMainPreReturnAt=offMainPreReturnAt;self.mainResumedAfterOffMainAt=mainResumedAfterOffMainAt
        self.isCardDemand=isCardDemand;self.enginePreference=enginePreference;self.key=key;capturedAuth=auth;self.foregroundScope=foregroundScope;self.commit=commit;self.coordinator=coordinator
        if let nativeSecurityEpoch { self.nativeSecurityEpoch=nativeSecurityEpoch }
    }
    nonisolated static func ==(lhs:MobileMacReferencePlaybackReceipt,rhs:MobileMacReferencePlaybackReceipt)->Bool{lhs.id==rhs.id}
    nonisolated func hash(into hasher:inout Hasher){hasher.combine(id)}
    /// The queue and early producer use precisely the same captured Catalog
    /// key/credential scope as the admitting receipt. No MainActor hop, no
    /// reconstruction from mutable individual decoder/quality settings.
    func makeNativeSecurityOwner(api:BiliAPIClient)->@Sendable ()->Bool {
        let owner=referenceOwnerAuthority,nativeEpoch=nativeSecurityEpoch,expectedKey=key,expectedAuth=capturedAuth
        let expectedForeground=foregroundScope,bvid=movie.bvid,expectedEngine=enginePreference
        let authority=api.libraryStore.sharedMacReferenceCatalogAuthority()
        return {[weak api] in
            guard let api,owner.isLive,nativeEpoch.isLive,PlaybackEnginePreference.stored(in:authority.defaults)==expectedEngine else{return false}
            if let expectedForeground,api.foregroundLinkScope() != expectedForeground {return false}
            let policy=authority.accountPolicy()
            let currentAuth=api.sessionStore.requestAccountScope(for:.playback,
                multiAccountEnabled:policy.multiAccountEnabled,guestModeEnabled:policy.guestModeEnabled).credential
            return currentAuth==expectedAuth && DesktopCatalog.referenceStartupKeyIsCurrent(bvid:bvid,
                auth:currentAuth,key:expectedKey,authority:authority)
        }
    }
    func isCurrentScope()->Bool {
        guard referenceOwnerAuthority.isLive,let coordinator,coordinator.stillSupportsReference(id) else{return false}
        let catalog=coordinator.catalog
        return !Task.isCancelled && catalog.snapshot()==capturedAuth &&
            catalog.startupSpeculationIdentity(movie)==key && catalog.isCurrentSelection(plan) &&
            plan.manualManifest.map{$0.bvid==movie.bvid && $0.cid==cid}==true
    }
    /// The original route still owns presentation during an offline epoch;
    /// this is not a permission to open its old signed media or API request.
    func isReconnectPresentationCurrent()->Bool {
        guard spent,referenceOwnerAuthority.isLive,let coordinator,coordinator.stillSupportsReference(id) else{return false}
        return coordinator.catalog.snapshot()==capturedAuth
    }
    /// Caller already consumed the actual common reconnect result. Rotate the
    /// exact network-bound key and retire the old cold grant, without changing
    /// the logical media owner or restoring a spent cache receipt.
    func retireNativeSecurityForReconnect(){nativeSecurityEpoch.retire();earlyDASHReservation?.retire();earlyDASHReservation=nil}
    func rebindAfterReconnect(_ next:MacDeclaredPlaybackPlan)->(@Sendable ()->Bool)? {
        guard isReconnectPresentationCurrent(),let coordinator,
              coordinator.catalog.isCurrentSelection(next),next.manualManifest?.bvid==movie.bvid,next.manualManifest?.cid==cid,
              next.manualManifest.map({PlayURLMediaExpiration.isReusable(expirationDate:$0.expiresAt)})==true else{return nil}
        let newKey=coordinator.catalog.startupSpeculationIdentity(movie)
        earlyDASHReservation?.retire();earlyDASHReservation=nil
        nativeSecurityEpoch.retire();nativeSecurityEpoch=SharedReferenceOwnerAuthority(id:UUID())
        foregroundScope=nil;key=newKey;plan=next
        return makeNativeSecurityOwner(api:coordinator.reconnectPlaybackAPI)
    }
    func isCurrent()->Bool {
        isCurrentScope() && plan.manualManifest.map{PlayURLMediaExpiration.isReusable(expirationDate:$0.expiresAt)}==true
    }
    func setAutomaticInitialResumeTarget(_ target:Double) {
        guard !initialHistorySourceCommitted,isCurrentScope() else{return}
        initialResumeTarget=target
    }
    func pendingInitialResumeTarget()->Double {
        if let explicitHistoryRequest,catalogIfCurrent?.cloudHistoryReadRequest() != explicitHistoryRequest {
            initialResumeTarget=0
        }
        return initialResumeTarget
    }
    func commitInitialResumeTarget()->Double {
        if let explicitHistoryRequest,catalogIfCurrent?.cloudHistoryReadRequest() != explicitHistoryRequest {
            initialResumeTarget=0
        }
        initialHistorySourceCommitted=true
        return initialResumeTarget
    }
    /// Only a typed scoped account-history row carries this extra authority.
    /// A user-specified t= link is not a private account history read.
    func explicitResumeAuthorization()->(@Sendable ()->Bool)? {
        guard let explicitHistoryRequest else{return nil}
        guard let authorization=catalogIfCurrent?.cloudHistoryNativeAuthorization(explicitHistoryRequest) else{return {false}}
        let owner=referenceOwnerAuthority
        return {owner.isLive && authorization()}
    }
    var referenceStartupOwnerID:UUID{id}
    var referenceColdPrepareAuthorized:Bool {
        guard enginePreference == .mpv,isCurrent(),initialWantsPlayback,initialResumeTarget<=0.25,
              let foregroundScope,coordinator?.matchesColdScope(foregroundScope)==true,
              let proof=trace.coldStartupProof,
              proof.ownerID==id,proof.bvid==movie.bvid,proof.cid==cid,
              proof.requestedQuality==trace.requestedQuality,
              plan.manualManifest?.data.audioRecoveryLaneOrigin==proof.origin else{return false}
        return true
    }
    var referenceColdStartupAuthorized:Bool {spent && referenceColdPrepareAuthorized}
    /// Actual claimed READY metadata can authorize its first native transport
    /// without pretending its HTTP was issued after the click. The cold
    /// proof remains separate for measurement, recovery and health policy.
    var referenceReadyPrepareAuthorized:Bool {
        guard enginePreference == .mpv,isCurrent(),initialWantsPlayback,initialHistorySourceCommitted,
              initialResumeTarget==0,entryIntent == .newOpen,!movie.isPGC,
              let foregroundScope,coordinator?.matchesColdScope(foregroundScope)==true,
              trace.cacheDisposition=="ready",trace.coldStartupProof==nil,
              let proof=trace.readyStartupProof,let planProof=plan.confirmedReadyStartupProof,
              proof===planProof,proof.ownerID==id,proof.bvid==movie.bvid,proof.cid==cid,
              proof.key==key,proof.producerID==trace.producerOwnerID,proof.producerOrder==trace.producerOrder,
              proof.matches(ownerID:id,plan:plan) else{return false}
        return true
    }
    var referenceReadyStartupAuthorized:Bool {spent && referenceReadyPrepareAuthorized}
    /// Resume-aware transport optimization authority (EarlyDASHReservation,
    /// single-open localAudio with 650ms overlap, and MPVVideoOpenRangeHandoff
    /// with backup hedge). Decoupled from zero-start cold-start health/telemetry
    /// proofs so `resume > 0`, `.historyContinuation`, and READY plans receive
    /// fast transport without polluting `coldStartPosition` or native body health.
    var referenceTransportOptimizationPrepareAuthorized:Bool {
        guard enginePreference == .mpv,isCurrent(),initialWantsPlayback,!movie.isPGC,
              cid>0,
              let foregroundScope,coordinator?.matchesColdScope(foregroundScope)==true,
              trace.ownerID==id,trace.cid==cid,
              let manifest=plan.manualManifest,manifest.bvid==movie.bvid,manifest.cid==cid,
              PlayURLMediaExpiration.isReusable(expirationDate:manifest.expiresAt),
              plan.networkSelection.isAutomatic,
              entryIntent == .newOpen || entryIntent == .historyContinuation || entryIntent == .manualPage
        else{return false}
        if let proof=trace.coldStartupProof {
            return proof.ownerID==id && proof.bvid==movie.bvid && proof.cid==cid &&
                proof.requestedQuality==trace.requestedQuality &&
                manifest.data.audioRecoveryLaneOrigin==proof.origin
        }
        if let readyProof=trace.readyStartupProof,let planProof=plan.confirmedReadyStartupProof {
            return readyProof===planProof && readyProof.ownerID==id && readyProof.bvid==movie.bvid &&
                readyProof.cid==cid && readyProof.key==key && readyProof.matches(ownerID:id,plan:plan)
        }
        guard let origin=manifest.data.audioRecoveryLaneOrigin,
              foregroundScope.requestedQuality==trace.requestedQuality,
              foregroundScope.matches(origin.scope,bvid:movie.bvid,cid:cid),
              trace.origin == .wbi else{return false}
        return true
    }
    var referenceTransportOptimizationAuthorized:Bool {spent && referenceTransportOptimizationPrepareAuthorized}
    var catalogIfCurrent:DesktopCatalog? {
        // An expired original signed URL is a valid reason to refresh an
        // otherwise still-owned stream. Only the candidate needs fresh URLs.
        guard isCurrentScope() else{return nil}
        return coordinator?.catalog
    }
    func canAdoptRecoveredPlan(_ candidate:MacDeclaredPlaybackPlan)->Bool {
        guard let catalog=catalogIfCurrent,catalog.isCurrentSelection(candidate),
              let manifest=candidate.manualManifest,manifest.bvid==movie.bvid,manifest.cid==cid else{return false}
        return PlayURLMediaExpiration.isReusable(expirationDate:manifest.expiresAt)
    }
    func take(bvid:String,cid:Int)->MacDeclaredPlaybackPlan? {
        guard !spent else{return nil}
        spent=true
        guard bvid==movie.bvid,cid==self.cid,isCurrent() else{retire();return nil}
        return plan
    }
    /// Only the actual foreground assignment (spent route receipt) can
    /// adopt a preview prepared from the same immutable shared READY producer.
    /// A speculative candidate cannot mint or replace foreground authority.
    func matchesSpeculativeStandby(_ candidate:SharedSpeculativePlaybackPlanReceipt)->Bool {
        guard spent,enginePreference == .avPlayer,isCurrent(),initialHistorySourceCommitted,initialResumeTarget==0,
              candidate.key==key,candidate.cid==cid,candidate.movie.bvid==movie.bvid,
              let catalog=coordinator?.catalog else{return false}
        return catalog.matchesForegroundSpeculativeReceipt(candidate,plan:plan,trace:trace,ownerID:id)
    }
    /// Same shared Catalog cache-commit method as Desktop, after the current
    /// adapter assigns the exact authoritative plan. No raw response escapes
    /// a canceled old route or promotes the old mobile preload cache.
    func commitAssignedPlan() {
        guard spent,!didCommit,isCurrent(),let coordinator else{return}
        didCommit=true
        coordinator.catalog.commitOpenedStartup(commit,movie:movie,cid:cid)
    }
    func retire(){historyCoordinator.invalidate();coordinator?.retire(id)}
}

/// One confirmed demand owner, minted before the window animation. The
/// destination awaits this exact Task; it cannot create another Catalog flight.
@MainActor final class MobileMacReferencePending:Hashable {
    nonisolated let id:UUID
    let bvid:String?
    nonisolated let requestedCID:Int?
    let requestedPGCEpisodeID:Int?
    let requestedPGCSeasonID:Int?
    let confirmedAt:Double
    let returnedAt:Double
    let initialWantsPlayback:Bool
    fileprivate nonisolated let task:Task<MobileMacReferencePlaybackReceipt,Error>?
    private var directWork:(@MainActor @Sendable () async throws->MobileMacReferencePlaybackReceipt)?
    private nonisolated let cancelDirect:(@Sendable ()->Void)?
    nonisolated let ownerAuthority:SharedReferenceOwnerAuthority
    private nonisolated let retireOffMainFence:(@Sendable ()->Void)?
    fileprivate weak var coordinator:MobileMacReferenceCoordinator?
    private nonisolated let claimState=ClaimState()
    private nonisolated let retireUnclaimed:@Sendable ()->Void
    private let readmitBody:@MainActor (SharedPlaybackEntryDecision,Double?)->Result<MobileMacReferencePending,Error>
    private nonisolated final class ClaimState:@unchecked Sendable {
        private let lock=NSLock()
        private var unclaimed=true
        func take()->Bool{lock.withLock{guard unclaimed else{return false};unclaimed=false;return true}}
    }
    var usesDirectOffMainResolution:Bool { task == nil && directWork != nil }
    fileprivate func takeDirectWork()->(@MainActor @Sendable () async throws->MobileMacReferencePlaybackReceipt)? {
        defer { directWork = nil }
        return directWork
    }
    fileprivate init(id:UUID,bvid:String?,requestedCID:Int?,requestedPGCEpisodeID:Int?,requestedPGCSeasonID:Int?,
        confirmedAt:Double,initialWantsPlayback:Bool,task:Task<MobileMacReferencePlaybackReceipt,Error>?,
        directWork:(@MainActor @Sendable () async throws->MobileMacReferencePlaybackReceipt)?=nil,
        cancelDirect:(@Sendable ()->Void)?=nil,
        ownerAuthority:SharedReferenceOwnerAuthority,retireOffMainFence:(@Sendable ()->Void)?=nil,
        coordinator:MobileMacReferenceCoordinator,
        readmit:@escaping @MainActor (SharedPlaybackEntryDecision,Double?)->Result<MobileMacReferencePending,Error>) {
        self.readmitBody=readmit
        self.id=id;self.bvid=bvid;self.requestedCID=requestedCID;self.confirmedAt=confirmedAt;self.returnedAt=CACurrentMediaTime();self.initialWantsPlayback=initialWantsPlayback;self.task=task;self.directWork=directWork;self.cancelDirect=cancelDirect;self.coordinator=coordinator
        self.requestedPGCEpisodeID=requestedPGCEpisodeID;self.requestedPGCSeasonID=requestedPGCSeasonID
        self.ownerAuthority=ownerAuthority;self.retireOffMainFence=retireOffMainFence
        retireUnclaimed={[weak coordinator] in
            Task{@MainActor in coordinator?.retire(id)}
        }
    }
    deinit {
        // SwiftUI may drop a route before mounting the VM. That unclaimed
        // task must end, even if no navigation callback has ever existed.
        // A claimed current receipt is not affected by dropping this wrapper.
        if claimState.take(){ownerAuthority.retire();retireOffMainFence?();task?.cancel();cancelDirect?();retireUnclaimed()}
    }
    nonisolated static func ==(lhs:MobileMacReferencePending,rhs:MobileMacReferencePending)->Bool{lhs.id==rhs.id}
    nonisolated func hash(into hasher:inout Hasher){hasher.combine(id)}
    func matches(_ receipt:MobileMacReferencePlaybackReceipt)->Bool {
        guard receipt.id==id,requestedCID==nil || requestedCID==receipt.cid else{return false}
        if let requestedPGCEpisodeID {
            return receipt.movie.pgcEpisodeID==requestedPGCEpisodeID &&
                (requestedPGCSeasonID==nil || receipt.movie.pgcSeasonID==requestedPGCSeasonID)
        }
        if let requestedPGCSeasonID {return receipt.movie.pgcSeasonID==requestedPGCSeasonID}
        return bvid==nil || receipt.movie.bvid==bvid
    }
    func resolve() async throws->MobileMacReferencePlaybackReceipt {
        guard let coordinator,coordinator.owns(id),claimState.take() else{throw CatalogError.changedScope}
        return try await coordinator.finish(self)
    }
    /// Only a new explicit retry may readmit the exact original route. Never
    /// attempt a second take of a one-shot receipt or retire a foreign owner.
    func readmitAfterFailure(decision:SharedPlaybackEntryDecision,target:Double?) throws->MobileMacReferencePending {
        guard let coordinator,coordinator.canReadmitFailedOwner(id) else{throw CatalogError.changedScope}
        try Task.checkCancellation()
        return try readmitBody(decision,target).get()
    }
    func retire(){coordinator?.retire(id)}
}

@MainActor final class MobileMacReferenceCoordinator {
    /// Lock-protected lifetime and foreground-activity fence shared between
    /// the `@MainActor` coordinator and the off-`@MainActor` MISS pipeline.
    /// Ensures retirement, superseding, route drop, or `willResignActive`
    /// either suppresses early DASH launch or immediately tears down an
    /// already-launched reservation before `@MainActor` handoff.
    nonisolated final class OffMainStartupFence:@unchecked Sendable {
        private struct State {
            var ownerRetired=false
            var foregroundActive:Bool
            var earlyLaunch:SharedReferenceEarlyDASHReservation.OffMainLaunch?
            var foregroundObserver:NSObjectProtocol?
        }
        private let state:OSAllocatedUnfairLock<State>
        init(foregroundActive:Bool,foregroundRetirement:Notification.Name?) {
            state=OSAllocatedUnfairLock(initialState:State(foregroundActive:foregroundActive))
            if foregroundActive,let foregroundRetirement {
                let observer=NotificationCenter.default.addObserver(forName:foregroundRetirement,object:nil,queue:nil){[weak self] _ in
                    self?.markForegroundInactive()
                }
                let keep=state.withLockUnchecked { s -> Bool in
                    guard !s.ownerRetired,s.foregroundActive else{return false}
                    s.foregroundObserver=observer;return true
                }
                if !keep { NotificationCenter.default.removeObserver(observer) }
            }
        }
        deinit { retireOwner() }
        var isOwnerLive:Bool { state.withLockUnchecked { !$0.ownerRetired } }
        var permitsEarlyReservation:Bool { state.withLockUnchecked { !$0.ownerRetired && $0.foregroundActive } }
        func markForegroundInactive() {
            let tornDown:(SharedReferenceEarlyDASHReservation.OffMainLaunch?,NSObjectProtocol?)=state.withLockUnchecked { s in
                s.foregroundActive=false
                let launch=s.earlyLaunch;s.earlyLaunch=nil
                let obs=s.foregroundObserver;s.foregroundObserver=nil
                return (launch,obs)
            }
            if let obs=tornDown.1 { NotificationCenter.default.removeObserver(obs) }
            tornDown.0?.retire()
        }
        func retireOwner() {
            let tornDown:(SharedReferenceEarlyDASHReservation.OffMainLaunch?,NSObjectProtocol?)=state.withLockUnchecked { s in
                s.ownerRetired=true
                let launch=s.earlyLaunch;s.earlyLaunch=nil
                let obs=s.foregroundObserver;s.foregroundObserver=nil
                return (launch,obs)
            }
            if let obs=tornDown.1 { NotificationCenter.default.removeObserver(obs) }
            tornDown.0?.retire()
        }
        @discardableResult
        func launchEarlyDASHIfAllowed(_ build:()->SharedReferenceEarlyDASHReservation.OffMainLaunch?)->Bool {
            let allowed=state.withLockUnchecked { !$0.ownerRetired && $0.foregroundActive && $0.earlyLaunch == nil }
            guard allowed,let launch=build() else{return false}
            let stored=state.withLockUnchecked { s -> Bool in
                guard !s.ownerRetired,s.foregroundActive,s.earlyLaunch == nil else{return false}
                s.earlyLaunch=launch;return true
            }
            if !stored { launch.retire();return false }
            return true
        }
        func takeEarlyLaunchForAdoption()->(launch:SharedReferenceEarlyDASHReservation.OffMainLaunch?,permitsEarlyReservation:Bool) {
            let taken:(SharedReferenceEarlyDASHReservation.OffMainLaunch?,NSObjectProtocol?,Bool)=state.withLockUnchecked { s in
                let obs=s.foregroundObserver;s.foregroundObserver=nil
                let launch=s.earlyLaunch;s.earlyLaunch=nil
                let valid = !s.ownerRetired && s.foregroundActive
                return (launch,obs,valid)
            }
            if let obs=taken.1 { NotificationCenter.default.removeObserver(obs) }
            guard taken.2 else {
                taken.0?.retire()
                return (nil,false)
            }
            return (taken.0,true)
        }
    }

    let catalog:DesktopCatalog
    private unowned let api:BiliAPIClient
    private var activeOwner:UUID?
    private var activeEnginePreference:PlaybackEnginePreference?
    private var activeAuthority:SharedReferenceOwnerAuthority?
    private var activeOffMainFence:OffMainStartupFence?
    private var activeHistory:SharedReferenceHistoryCoordinator?
    private var activeEarlyDASHReservation:SharedReferenceEarlyDASHReservation?
    private let allowsEarlyDASHReservation:Bool
    #if DEBUG
    var debugAllowsEarlyDASHReservationOverride:Bool?
    var debugForegroundRetirementNotificationOverride:Notification.Name?
    var debugEarlyDASHConfigureSession:(@Sendable (URLSessionConfiguration)->Void)?
    var debugEarlyDASHRelayFactory:(@Sendable (MPVStableVideoRangeRelayScope,MPVVideoOpenRangeHandoff.Authorization?)throws->MPVStableVideoRangeRelay)?
    var debugOnOffMainEarlyDASHLaunched:(@Sendable (UUID)->Void)?
    #endif
    private var effectiveAllowsEarlyDASHReservation:Bool {
        #if DEBUG
        return debugAllowsEarlyDASHReservationOverride ?? allowsEarlyDASHReservation
        #else
        return allowsEarlyDASHReservation
        #endif
    }
    private var effectiveForegroundRetirementNotification:Notification.Name {
        #if DEBUG
        return debugForegroundRetirementNotificationOverride ?? UIApplication.willResignActiveNotification
        #else
        return UIApplication.willResignActiveNotification
        #endif
    }
    private struct Speculation:Equatable {
        let owner:UUID?
        let key:DesktopCatalog.StartupWarmKey
        let producerID:UUID?
    }
    private var speculativeOwner:Speculation?
    private var activeTask:Task<MobileMacReferencePlaybackReceipt,Error>?
    private var activeOffMainCancel:(@Sendable ()->Void)?
    init(api:BiliAPIClient,transportConfiguration:URLSessionConfiguration?=nil) {
        self.api=api
        // URLProtocol Catalog fixtures do not own actual media transport.
        allowsEarlyDASHReservation=transportConfiguration == nil
        // Same Mac reference HTTP transport configuration by default; tests
        // may inject only a URLProtocol transport. Real credential versions,
        // preferences and cooldowns still belong to the existing mobile app.
        let authority=api.libraryStore.sharedMacReferenceCatalogAuthority()
        catalog=DesktopCatalog(account:api.sessionStore,configuration:transportConfiguration,
            recommendationDefaults:authority.defaults,historyDefaults:authority.defaults,
            referenceAuthority:authority,risk:api.riskControl)
    }
    fileprivate var reconnectPlaybackAPI:BiliAPIClient{api}
    func owns(_ owner:UUID)->Bool {activeOwner==owner && activeAuthority?.id==owner && activeAuthority?.isLive==true}
    fileprivate func canReadmitFailedOwner(_ owner:UUID)->Bool {activeOwner==nil || activeOwner==owner}
    func stillSupportsReference(_ owner:UUID)->Bool {
        owns(owner) && activeEnginePreference == api.libraryStore.playbackEnginePreference &&
            SharedDeclaredPlaybackNetworkSelection.supportsMacSelection(api.libraryStore.playbackCDNPreference)
    }
    func matchesColdScope(_ scope:SharedForegroundLinkScope)->Bool {
        api.foregroundLinkScope()==scope
    }
    /// Actual platform signal adapter: same physical Mac Catalog broker,
    /// scope, request owner, budget and signed result. Never call the old
    /// mobile API/preload planner or start a second media producer here.
    @discardableResult func preloadSpeculative(_ video:VideoItem,preferredQuality:Int?,cdnPreference:PlaybackCDNPreference,
        expectedAccountScope:String?,intent:PlaybackEntryIntent,source:String,owner:UUID?=nil,sequential:Bool=false,
        expectedActiveMediaID:UUID?=nil,expectedActiveScope:DesktopCatalog.StartupWarmKey?=nil)->StartupSpeculativeAdmission {
        guard MacReferencePlaybackMode.isEnabled,intent.isSpeculative,!Task.isCancelled,
              UIApplication.shared.applicationState == .active,!video.isPGCEpisode,
              PlaybackAccountScopeIdentity.make(libraryStore:api.libraryStore,sessionStore:api.sessionStore)==expectedAccountScope,
              api.libraryStore.effectivePreferredVideoQuality==preferredQuality,
              api.libraryStore.effectivePlaybackCDNPreference.cacheKey==cdnPreference.cacheKey else{return .declined}
        let player=ActivePlaybackCoordinator.shared.currentActivePlayer()
        // Never compete with confirmed API/native first frame. A detail
        // neighbor is a real after-first-frame UI signal, not an alternate
        // foreground owner; normal Catalog environment/pressure gate remains.
        let neighborSignal=source.hasPrefix("related") || source.hasPrefix("portrait") || source.hasPrefix("listen")
        // Diagnostic source names never confer a focused-playback exemption.
        // Delayed neighbor signals must bring the actual originating media
        // owner's full captured Catalog scope, even if another video with
        // the same account/BVID is now playing.
        if neighborSignal || expectedActiveMediaID != nil || expectedActiveScope != nil {
            guard let expectedActiveMediaID,let expectedActiveScope,
                  activeOwner==expectedActiveMediaID,catalog.referenceStartupScopeIdentity()==expectedActiveScope
            else{return .declined}
        }
        var afterFirstFrameNeighbor=false
        if let activeOwner {
            guard let player,let context=player.referencePlaybackContext,context.receipt.id==activeOwner,
                  context.receipt.isCurrentScope(),player.hasPresentedPlayback,!player.isPreparing,!player.isBuffering
            else{return .declined}
            guard context.receipt.movie.bvid != video.bvid else{return .declined}
            afterFirstFrameNeighbor=expectedActiveMediaID==context.receipt.id &&
                expectedActiveScope==catalog.referenceStartupScopeIdentity()
        }
        let movie=Movie(video),key=catalog.startupSpeculationIdentity(movie)
        let coverage=catalog.visibleStartupCoverage()
        if sequential,!coverage.ready.contains(video.bvid),coverage.predictions.count>=StartupReadyRetentionClass.predictionCapacity {
            return .declined
        }
        let result=catalog.prewarmStartup(movie,intent:intent,
            activePlaybackBandwidthConstrained:player?.isPreparing==true || player?.isBuffering==true,
            isFocusedOtherPlayback:player?.isPlaying==true && !afterFirstFrameNeighbor,
            source:source,sequential:sequential || intent == .visibleCandidate)
        if result != .declined {
            speculativeOwner = .init(owner:owner,key:key,producerID:catalog.startupSpeculationProducerID(for:key))
        }
        return result
    }
    func awaitSpeculativeReady(_ video:VideoItem,owner:UUID,expectedAccountScope:String,
        preferredQuality:Int?,cdnPreference:PlaybackCDNPreference) async->Bool {
        let movie=Movie(video)
        guard let ticket=speculativeOwner,ticket.owner==owner,ticket.key==catalog.startupSpeculationIdentity(movie),
              PlaybackAccountScopeIdentity.make(libraryStore:api.libraryStore,sessionStore:api.sessionStore)==expectedAccountScope,
              api.libraryStore.effectivePreferredVideoQuality==preferredQuality,
              api.libraryStore.effectivePlaybackCDNPreference.cacheKey==cdnPreference.cacheKey else{return false}
        let completed=await catalog.awaitVisibleStartupReady(movie,identity:ticket.key)
        return completed && !Task.isCancelled && speculativeOwner==ticket &&
            catalog.startupSpeculationIdentity(movie)==ticket.key &&
            PlaybackAccountScopeIdentity.make(libraryStore:api.libraryStore,sessionStore:api.sessionStore)==expectedAccountScope
    }
    func cancelSpeculative(ownedBy owner:UUID,preserving bvid:String?=nil) {
        guard let ticket=speculativeOwner,ticket.owner==owner,ticket.key.bvid != bvid else{return}
        cancelSpeculative(for:ticket.key.bvid,owner:owner)
    }
    func cancelSpeculative(for bvid:String,owner:UUID?=nil) {
        guard let ticket=speculativeOwner,ticket.key.bvid==bvid,owner==nil || ticket.owner==owner else{return}
        speculativeOwner=nil
        if let producer=ticket.producerID{catalog.cancelExactStartupSpeculation(key:ticket.key,ownerID:producer)}
    }
    func retireEarlyDASHReservation(for owner:UUID,receipt:MobileMacReferencePlaybackReceipt?=nil) {
        guard owns(owner) else{return}
        activeEarlyDASHReservation?.retireBeforeNativeTransfer()
        activeEarlyDASHReservation=nil
        if let receipt,receipt.id==owner {
            receipt.earlyDASHReservation=nil
        }
    }
    func retire(_ owner:UUID) {
        guard activeOwner==owner,activeAuthority?.id==owner else{return}
        activeAuthority?.retire();activeAuthority=nil
        activeOffMainFence?.retireOwner();activeOffMainFence=nil
        activeEarlyDASHReservation?.retire();activeEarlyDASHReservation=nil
        activeHistory?.invalidate();activeHistory=nil
        activeOwner=nil;activeEnginePreference=nil;activeTask?.cancel();activeTask=nil
        activeOffMainCancel?();activeOffMainCancel=nil
    }
    func open(bvid:String?,aid:Int?,page:Int?,cid:Int?,sourceURL:URL?) async throws->MobileMacReferencePlaybackReceipt {
        try await beginLink(bvid:bvid,aid:aid,page:page,cid:cid,sourceURL:sourceURL).resolve()
    }
    func beginLink(bvid:String?,aid:Int?,page:Int?,cid:Int?,sourceURL:URL?) throws->MobileMacReferencePending {
        let resume=sourceURL.flatMap(BiliVideoLink.init(url:))?.resumeTime
        let explicit=resume.flatMap{$0.isFinite && $0>0.25 ? $0:nil}
        return try beginOwned(bvid:bvid,aid:aid,page:page,cid:cid,seed:nil,
            requestedEntry:explicit == nil ? nil:.historyContinuation,requestedResume:explicit)
    }
    func beginExplicitResume(video:VideoItem,target:Double,cid:Int) throws->MobileMacReferencePending {
        guard target.isFinite,target>0.25,cid>0,video.cid==cid || video.pages?.contains(where:{$0.cid==cid})==true else{throw CatalogError.rejected}
        if video.isPGCEpisode,let ep=video.pgcEpisodeID,ep>0 {
            let route=PgcSeasonRoute(episodeID:ep,seasonID:video.pgcSeasonID,title:video.title,cover:video.pic)
            return try beginOwned(bvid:nil,aid:nil,page:nil,cid:cid,seed:nil,pgcRoute:route,
                requestedEntry:.historyContinuation,requestedResume:target,isCardDemand:true)
        }
        return try beginOwned(bvid:video.bvid,aid:video.aid,page:nil,cid:cid,seed:Movie(video),
            requestedEntry:.historyContinuation,requestedResume:target,isCardDemand:true)
    }
    func openPGC(_ route:PgcSeasonRoute) async throws->MobileMacReferencePlaybackReceipt {
        try await beginOwned(bvid:nil,aid:nil,page:nil,cid:nil,seed:nil,pgcRoute:route,
            requestedEntry:.manualPage).resolve()
    }
    func openCard(video:VideoItem) async throws->MobileMacReferencePlaybackReceipt {
        try await beginCard(video:video).resolve()
    }
    func beginCard(video:VideoItem,entryDecision:SharedPlaybackEntryDecision?=nil) throws->MobileMacReferencePending {
        // A generic seed's old local history isn't account authority. Scoped
        // history row adapter and explicit user links use the dedicated entry.
        guard (video.historyResumeTime ?? 0)<=0.25 else{throw CatalogError.unsupported}
        if video.isPGCEpisode,let ep=video.pgcEpisodeID,ep>0 {
            let route=PgcSeasonRoute(episodeID:ep,seasonID:video.pgcSeasonID,title:video.title,cover:video.pic)
            return try beginOwned(bvid:nil,aid:nil,page:nil,cid:video.cid,seed:nil,pgcRoute:route,requestedEntry:.manualPage,isCardDemand:true,entryDecision:entryDecision)
        }
        if video.prefersPGCPlaceholder,let season=video.pgcSeasonID,season>0{
            let route=PgcSeasonRoute(seasonID:season,title:video.title,cover:video.pic)
            return try beginOwned(bvid:nil,aid:nil,page:nil,cid:nil,seed:nil,pgcRoute:route,requestedEntry:.manualPage,isCardDemand:true,entryDecision:entryDecision)
        }
        return try beginOwned(bvid:video.bvid,aid:video.aid,page:nil,cid:nil,seed:Movie(video),isCardDemand:true,entryDecision:entryDecision)
    }
    func beginPart(video:VideoItem,cid:Int,entryDecision:SharedPlaybackEntryDecision?=nil) throws->MobileMacReferencePending {
        guard cid>0,video.cid==cid || video.pages?.contains(where:{$0.cid==cid})==true else{throw CatalogError.rejected}
        if video.isPGCEpisode,let ep=video.pgcEpisodeID,ep>0 {
            let route=PgcSeasonRoute(episodeID:ep,seasonID:video.pgcSeasonID,title:video.title,cover:video.pic)
            return try beginOwned(bvid:nil,aid:nil,page:nil,cid:cid,seed:nil,pgcRoute:route,requestedEntry:.manualPage,entryDecision:entryDecision)
        }
        return try beginOwned(bvid:video.bvid,aid:video.aid,page:nil,cid:cid,seed:Movie(video),requestedEntry:.manualPage,entryDecision:entryDecision)
    }
    func beginReload(video:VideoItem,cid:Int?,decision:SharedPlaybackEntryDecision,target:Double?) throws->MobileMacReferencePending {
        guard decision.entry == .recovery || decision.entry == .evictedReturn,
              cid==nil || cid==video.cid || video.pages?.contains(where:{$0.cid==cid})==true else{throw CatalogError.rejected}
        if video.isPGCEpisode,let ep=video.pgcEpisodeID,ep>0 {
            let route=PgcSeasonRoute(episodeID:ep,seasonID:video.pgcSeasonID,title:video.title,cover:video.pic)
            return try beginOwned(bvid:nil,aid:nil,page:nil,cid:cid,seed:nil,pgcRoute:route,
                requestedEntry:decision.entry,requestedResume:target,entryDecision:decision)
        }
        if video.prefersPGCPlaceholder,let season=video.pgcSeasonID,season>0 {
            let route=PgcSeasonRoute(seasonID:season,title:video.title,cover:video.pic)
            return try beginOwned(bvid:nil,aid:nil,page:nil,cid:cid,seed:nil,pgcRoute:route,
                requestedEntry:decision.entry,requestedResume:target,entryDecision:decision)
        }
        return try beginOwned(bvid:video.bvid,aid:video.aid,page:nil,cid:cid,seed:Movie(video),
            requestedEntry:decision.entry,requestedResume:target,entryDecision:decision)
    }
    func beginHistory(video:VideoItem,cid:Int,target:Double,sourceRequest:CloudHistoryReadRequest) throws->MobileMacReferencePending {
        guard cid>0,target.isFinite,target>0.25,video.historyCID==cid || video.cid==cid,
              api.cloudHistoryReadRequest()==sourceRequest,
              let catalogRequest=catalog.cloudHistoryReadRequest(),
              sourceRequest.identity.accountMID==catalogRequest.identity.accountMID,
              sourceRequest.identity.credentialVersion==catalogRequest.identity.credentialVersion,
              sourceRequest.identity.multiAccountEnabled==catalogRequest.identity.multiAccountEnabled,
              sourceRequest.cookieHeader==catalogRequest.cookieHeader else{throw CatalogError.changedScope}
        if video.isPGCEpisode,let ep=video.pgcEpisodeID,ep>0 {
            let route=PgcSeasonRoute(episodeID:ep,seasonID:video.pgcSeasonID,title:video.title,cover:video.pic)
            return try beginOwned(bvid:nil,aid:nil,page:nil,cid:cid,seed:nil,pgcRoute:route,requestedEntry:.historyContinuation,
                requestedResume:target,sourceHistoryRequest:sourceRequest,catalogHistoryRequest:catalogRequest,isCardDemand:true)
        }
        return try beginOwned(bvid:video.bvid,aid:video.aid,page:nil,cid:cid,seed:Movie(video),requestedEntry:.historyContinuation,
            requestedResume:target,sourceHistoryRequest:sourceRequest,catalogHistoryRequest:catalogRequest,isCardDemand:true)
    }
    private func beginOwned(bvid:String?,aid:Int?,page:Int?,cid:Int?,seed:Movie?,
        pgcRoute:PgcSeasonRoute?=nil,requestedEntry:PlaybackLoadEntryIntent?=nil,requestedResume:Double?=nil,
        sourceHistoryRequest:CloudHistoryReadRequest?=nil,catalogHistoryRequest:CloudHistoryReadRequest?=nil,
        isCardDemand:Bool=false,entryDecision:SharedPlaybackEntryDecision?=nil) throws->MobileMacReferencePending {
        let enginePreference=api.libraryStore.playbackEnginePreference
        guard SharedDeclaredPlaybackNetworkSelection.supportsMacSelection(api.libraryStore.playbackCDNPreference) else {
            throw CatalogError.unsupported
        }
        // The Mac ordinary Catalog accepts the actual playback credential,
        // including guest/separate roles and paused opens. Matching main +
        // playback account is eligibility for the optional strict cold grant,
        // never permission to fetch ordinary playback.
        let foregroundScope=api.foregroundLinkScope()
        let wantsPlayback=entryDecision?.wantsPlayback ?? api.libraryStore.videoDetailAutoplayEnabled
        try Task.checkCancellation()
        // Exactly as Mac successor playback: revoke the prior closing POST
        // lease only after a new confirmed owner can actually be minted.
        catalog.referenceHistoryFinalization.retire()
        // Same Mac foreground demand fence: transfer the actual candidate
        // package for this video; other speculative owners stop immediately.
        // Old viewport cancellation can no longer touch this foreground.
        speculativeOwner=nil
        catalog.cancelPendingStartupWarmup(preserving:bvid)
        activeAuthority?.retire();activeOffMainFence?.retireOwner();activeOffMainFence=nil
        activeHistory?.invalidate();activeTask?.cancel();activeTask=nil
        activeOffMainCancel?();activeOffMainCancel=nil
        activeEarlyDASHReservation?.retire();activeEarlyDASHReservation=nil
        let owner=UUID(),confirmedAt=CACurrentMediaTime(),issuedAt=DispatchTime.now().uptimeNanoseconds
        let ownerAuthority=SharedReferenceOwnerAuthority(id:owner)
        let nativeSecurityEpoch=SharedReferenceOwnerAuthority(id:UUID())
        let admittedScope=catalog.referenceStartupScopeIdentity()
        let history=SharedReferenceHistoryCoordinator()
        let foregroundNotification=effectiveForegroundRetirementNotification
        let isAppActiveAtStart=UIApplication.shared.applicationState == .active
        if PlaybackAudioSession.shouldPrewarmForForegroundVideoOpen(
            wantsPlayback: wantsPlayback,
            isAppActive: isAppActiveAtStart,
            hasOtherActivePlayback: ActivePlaybackCoordinator.shared.currentActivePlayer()?.isPictureInPictureActive == true)
        {
            PlaybackAudioSession.shared.prewarmIfNeeded { [weak ownerAuthority] in
                ownerAuthority?.isLive == true && UIApplication.shared.applicationState == .active
            }
        }
        if isAppActiveAtStart {
            MPVRelaySharedSessionPool.preconnectObservedHealthyOrigins(scope: .current())
            MPVStandbyHandlePool.shared.warmIfNeeded(
                enginePreference: enginePreference,
                hasActivePlayer: ActivePlaybackCoordinator.shared.currentActivePlayer() != nil)
        }
        let offMainFence=OffMainStartupFence(foregroundActive:isAppActiveAtStart,
            foregroundRetirement:foregroundNotification)
        activeOwner=owner;activeEnginePreference=enginePreference;activeAuthority=ownerAuthority
        activeOffMainFence=offMainFence;activeHistory=history
        let confirmed=DesktopCatalog.ReferenceConfirmedDemand(ownerID:owner,bvid:bvid,aid:aid,page:page,cid:cid,
            confirmedAt:confirmedAt,issuedAt:issuedAt,scope:foregroundScope,startupScope:admittedScope.scope,
            ownerIsCurrent:{[weak self] in
                guard let self,self.stillSupportsReference(owner) else{return false}
                if let sourceHistoryRequest,
                   self.api.cloudHistoryReadRequest() != sourceHistoryRequest ||
                       self.catalog.cloudHistoryReadRequest() != catalogHistoryRequest{return false}
                return self.catalog.referenceStartupScopeIdentity()==admittedScope
            },wantsPlayback:wantsPlayback,coldScopeIsCurrent:{[weak self] in
                guard let self,let foregroundScope,enginePreference == .mpv else{return false}
                return self.stillSupportsReference(owner) && self.matchesColdScope(foregroundScope)
            })

        // Attempt to prepare a guaranteed startup-cache MISS pipeline that runs
        // /view decode, validation, WBI playurl, MacDeclaredPlaybackPlan, and
        // EarlyDASHReservation launch completely off @MainActor while SwiftUI
        // mounts the detail screen — for both cold opens and resume / history
        // opens. READY/JOINED hits and PGC remain on the existing @MainActor stream() path.
        let authAtStart=catalog.snapshot()
        let catalogAuthority=api.libraryStore.sharedMacReferenceCatalogAuthority()
        let offMainTask:Task<DesktopCatalog.OffMainMissResult,Error>?
        let offMainKey:DesktopCatalog.StartupWarmKey?
        var offMainDriverEnteredAt:Double?=nil
        var historyBegunAtStart=false
        if pgcRoute == nil {
            let historyIdentityCurrentOffMain:(@Sendable ()->Bool)?
            if let sourceHistoryRequest {
                if let catalogHistoryRequest,
                   let catalogHistoryAuth=catalog.cloudHistoryNativeAuthorization(catalogHistoryRequest) {
                    historyIdentityCurrentOffMain={[weak api] in
                        guard let api else{return false}
                        return api.cloudHistoryReadRequest()==sourceHistoryRequest && catalogHistoryAuth()
                    }
                } else {
                    historyIdentityCurrentOffMain={false}
                }
            } else {
                historyIdentityCurrentOffMain=nil
            }
            let coldScopeCurrentOffMain:@Sendable ()->Bool = {[weak api] in
                guard let api,let foregroundScope,enginePreference == .mpv,
                      ownerAuthority.isLive,nativeSecurityEpoch.isLive,offMainFence.isOwnerLive,
                      historyIdentityCurrentOffMain?() ?? true,
                      PlaybackEnginePreference.stored(in:catalogAuthority.defaults)==enginePreference,
                      SharedDeclaredPlaybackNetworkSelection.supportsMacSelection(
                          SharedDeclaredPlaybackNetworkSelection.current(defaults:catalogAuthority.defaults).preference)
                else{return false}
                return api.foregroundLinkScope()==foregroundScope
            }
            let extraOwnerCurrentOffMain:@Sendable ()->Bool = {
                ownerAuthority.isLive && offMainFence.isOwnerLive &&
                (historyIdentityCurrentOffMain?() ?? true) &&
                PlaybackEnginePreference.stored(in:catalogAuthority.defaults)==enginePreference &&
                SharedDeclaredPlaybackNetworkSelection.supportsMacSelection(
                    SharedDeclaredPlaybackNetworkSelection.current(defaults:catalogAuthority.defaults).preference)
            }
            let coldDemandOffMain=DesktopCatalog.OffMainColdDemandContext(
                ownerID:owner,bvid:bvid,aid:aid,page:page,cid:cid,
                confirmedAt:confirmedAt,issuedAt:issuedAt,scope:foregroundScope,
                startupScope:admittedScope.scope,wantsPlayback:wantsPlayback,
                coldScopeIsCurrent:coldScopeCurrentOffMain)
            if let prep=try? catalog.prepareOffMainMissStartup(
                bvid:bvid,aid:aid,page:page,cid:cid,seed:seed,
                requestedEntry:requestedEntry,entryDecision:entryDecision,
                requestedResume:requestedResume,wantsPlayback:wantsPlayback,
                expectedAuth:authAtStart,ownerAuthority:ownerAuthority,
                coldDemand:coldDemandOffMain,extraOwnerCurrent:extraOwnerCurrentOffMain) {
                offMainKey=prep.key
                // Start cloud history prefetch synchronously for known default-part
                // opens so automatic-resume eligibility is already known at t=0.
                if let seed {
                    let initialDecision=entryDecision ?? SharedPlaybackEntryDecision.resolve(
                        requestedEntry:requestedEntry,explicitResume:requestedResume != nil,
                        preferredCID:cid,previousBVID:nil,nextBVID:seed.bvid,
                        previousWantsPlayback:false,autoplay:wantsPlayback,playbackIntentOverride:nil)
                    history.begin(movie:seed,entryIntent:initialDecision.entry,selectedCID:cid,catalog:catalog)
                    historyBegunAtStart=true
                } else if cid == nil,page == nil,
                          (entryDecision?.entry ?? requestedEntry ?? .newOpen) == .newOpen {
                    history.begin(movie:Movie(bvid:prep.targetBVID,title:prep.targetBVID,pic:nil,owner:nil),
                        entryIntent:.newOpen,selectedCID:nil,catalog:catalog)
                    historyBegunAtStart=true
                }
                let allowsEarly=effectiveAllowsEarlyDASHReservation
                let canLaunchEarlyOffMain=allowsEarly && enginePreference == .mpv && wantsPlayback &&
                    foregroundScope != nil && prep.key.scope.networkSelection.isAutomatic && isAppActiveAtStart
                let expectedKey=prep.key,targetBVID=prep.targetBVID
                let nativeSecurityOwner:@Sendable ()->Bool = {[weak api] in
                    guard let api,ownerAuthority.isLive,nativeSecurityEpoch.isLive,
                          historyIdentityCurrentOffMain?() ?? true,
                          PlaybackEnginePreference.stored(in:catalogAuthority.defaults)==enginePreference else{return false}
                    if let foregroundScope,api.foregroundLinkScope() != foregroundScope {return false}
                    let policy=catalogAuthority.accountPolicy()
                    let currentAuth=api.sessionStore.requestAccountScope(for:.playback,
                        multiAccountEnabled:policy.multiAccountEnabled,guestModeEnabled:policy.guestModeEnabled).credential
                    return currentAuth==authAtStart && DesktopCatalog.referenceStartupKeyIsCurrent(bvid:targetBVID,
                        auth:currentAuth,key:expectedKey,authority:catalogAuthority)
                }
                #if DEBUG
                let debugConfigureSession=debugEarlyDASHConfigureSession
                let debugRelayFactory=debugEarlyDASHRelayFactory
                let debugOnLaunched=debugOnOffMainEarlyDASHLaunched
                #else
                let debugConfigureSession:(@Sendable (URLSessionConfiguration)->Void)?=nil
                let debugRelayFactory:(@Sendable (MPVStableVideoRangeRelayScope,MPVVideoOpenRangeHandoff.Authorization?)throws->MPVStableVideoRangeRelay)?=nil
                let debugOnLaunched:(@Sendable (UUID)->Void)?=nil
                #endif
                offMainDriverEnteredAt=CACurrentMediaTime()
                offMainTask=Task.detached(priority:.userInitiated) {
                    try await DesktopCatalog.executeOffMainMissStartup(prep) { plan,coldProof,movie,actualCID,entry,_ in
                        let transportAuthorized=coldProof != nil || (plan.manualManifest.map { manifest in
                            DesktopCatalog.permitsOffMainTransportOptimization(
                                demand:coldDemandOffMain,ownerCurrent:prep.ownerCurrentOffMain(),
                                movie:movie,cid:actualCID,raw:manifest.data,
                                completedAt:CACurrentMediaTime(),entryIntent:entry,
                                key:prep.key,quality:prep.key.preferredQuality ?? SharedPlaybackQualityPreference.defaultPreferred,
                                responseOrigin:.wbi)
                        } ?? false)
                        guard canLaunchEarlyOffMain,transportAuthorized,
                              plan.networkSelection.isAutomatic,!movie.isPGC,
                              plan.expectsExternalAudio,plan.variant.videoStream != nil,
                              prep.ownerCurrentOffMain(),coldScopeCurrentOffMain(),
                              offMainFence.permitsEarlyReservation else{return}
                        let launched=offMainFence.launchEarlyDASHIfAllowed {
                            SharedReferenceEarlyDASHReservation.OffMainLaunch.start(
                                plan:plan,mediaID:owner,foregroundProof:true,
                                securityOwner:nativeSecurityOwner,
                                ownerCurrent:{prep.ownerCurrentOffMain() && offMainFence.permitsEarlyReservation},
                                foregroundRetirement:foregroundNotification,
                                debugConfigureSession:debugConfigureSession,
                                debugRelayFactory:debugRelayFactory)
                        }
                        if launched { debugOnLaunched?(owner) }
                    }
                }
            }else{offMainTask=nil;offMainKey=nil}
        }else{offMainTask=nil;offMainKey=nil}
        let startedHistoryAtStart=historyBegunAtStart
        let capturedOffMainDriverEnteredAt=offMainDriverEnteredAt

        let work:@MainActor @Sendable () async throws->MobileMacReferencePlaybackReceipt={[self] in
            let driverEnteredAt=capturedOffMainDriverEnteredAt ?? CACurrentMediaTime()
            var adoptedOffMainLaunch=false
            defer{
                if !adoptedOffMainLaunch { offMainFence.retireOwner() }
                // Only clean up the same dropped/canceled pending owner;
                // never remove a newer route or a still-authorized receipt.
                if !ownerAuthority.isLive,activeOwner==owner {retire(owner)}
            }
            try Task.checkCancellation()
            guard confirmed.ownerIsCurrent() else{throw CatalogError.changedScope}

            // Fast path: off-@MainActor MISS pipeline completed without waiting
            // for @MainActor detail-page mount.
            var fallbackFromOffMain:DesktopCatalog.OffMainMissFallback?
            var offMainPreReturnAt:Double?
            var mainResumedAfterOffMainAt:Double?
            if let offMainTask,let offMainKey {
                let offMainResult=try await withTaskCancellationHandler {
                    try await offMainTask.value
                } onCancel: {
                    offMainFence.retireOwner()
                    offMainTask.cancel()
                }
                mainResumedAfterOffMainAt=CACurrentMediaTime()
                try Task.checkCancellation()
                guard confirmed.ownerIsCurrent(),catalog.snapshot()==authAtStart else{throw CatalogError.changedScope}
                switch offMainResult {
                case .ready(let completed):
                    offMainPreReturnAt=completed.offMainPreReturnAt
                    let (plan,details,actualCID,cacheCommit,trace)=try catalog.finalizeOffMainMissStartup(
                        completed,auth:authAtStart,key:offMainKey,referenceOwnerID:owner)
                    let movie=completed.movie,selected=completed.selectedCID
                    let decision=completed.decision,entry=decision.entry
                    if !startedHistoryAtStart {
                        history.begin(movie:movie,entryIntent:entry,selectedCID:selected,catalog:catalog)
                    }
                    guard confirmed.ownerIsCurrent(),catalog.snapshot()==authAtStart,
                          catalog.startupSpeculationIdentity(movie)==offMainKey,
                          catalog.isCurrentSelection(plan),
                          let manifest=plan.manualManifest,manifest.cid==actualCID,manifest.bvid==movie.bvid
                    else{throw CatalogError.changedScope}
                    let explicitTime=SharedReferenceHistoryCoordinator.explicitResumeTime(entryIntent:entry,
                        readsHistory:decision.readsHistory,preferredCID:selected ?? actualCID,actualCID:actualCID,
                        accountResume:requestedResume,savedCID:nil,savedElapsed:nil,
                        recoverySeconds:entry == .recovery ? requestedResume:nil) ?? 0
                    let video=VideoItem(bvid:movie.bvid,aid:details.aid ?? movie.aid,title:details.title ?? movie.title,
                        pic:movie.pic,desc:details.desc,duration:movie.duration,pubdate:movie.pubdate,owner:details.owner,
                        stat:details.stat,cid:actualCID,pages:details.pages,dimension:details.dimension,
                        pgcSeasonID:movie.pgcSeasonID,pgcEpisodeID:movie.pgcEpisodeID,ugcSeason:details.ugcSeason)
                    let receipt=MobileMacReferencePlaybackReceipt(ownerID:owner,ownerAuthority:ownerAuthority,movie:movie,video:video,cid:actualCID,
                        plan:plan,details:details,entryIntent:entry,initialWantsPlayback:wantsPlayback,historyCoordinator:history,
                        explicitHistoryRequest:catalogHistoryRequest,explicitResumeTime:explicitTime,
                        trace:trace,confirmedAt:confirmedAt,driverEnteredAt:driverEnteredAt,searchReturnedAt:completed.searchReturnedAt,
                        streamRequestedAt:completed.streamRequestedAt,offMainPreReturnAt:offMainPreReturnAt,
                        mainResumedAfterOffMainAt:mainResumedAfterOffMainAt,key:offMainKey,auth:authAtStart,foregroundScope:foregroundScope,commit:cacheCommit,
                        coordinator:self,isCardDemand:isCardDemand,enginePreference:enginePreference,nativeSecurityEpoch:nativeSecurityEpoch)
                    let takenEarly=offMainFence.takeEarlyLaunchForAdoption()
                    let canAdoptEarly=takenEarly.permitsEarlyReservation && effectiveAllowsEarlyDASHReservation &&
                        receipt.referenceTransportOptimizationPrepareAuthorized &&
                        plan.networkSelection.isAutomatic && !movie.isPGC &&
                        UIApplication.shared.applicationState == .active && confirmed.ownerIsCurrent()
                    if let offMainLaunch=takenEarly.launch {
                        if canAdoptEarly,
                           let reservation=SharedReferenceEarlyDASHReservation.adoptOffMainLaunch(
                               offMainLaunch,ownerCurrent:confirmed.ownerIsCurrent(),
                               foregroundRetirement:foregroundNotification,
                               onForegroundRetired:{[weak self,weak receipt] in self?.retireEarlyDASHReservation(for:owner,receipt:receipt)}) {
                            adoptedOffMainLaunch=true
                            receipt.earlyDASHReservation=reservation
                            activeEarlyDASHReservation=reservation
                        } else {
                            offMainLaunch.retire()
                        }
                    } else if canAdoptEarly {
                        #if DEBUG
                        let reservation=SharedReferenceEarlyDASHReservation.start(plan:plan,mediaID:owner,
                            foregroundProof:receipt.referenceTransportOptimizationPrepareAuthorized,securityOwner:receipt.makeNativeSecurityOwner(api:api),
                            ownerCurrent:confirmed.ownerIsCurrent(),foregroundRetirement:foregroundNotification,
                            onForegroundRetired:{[weak self,weak receipt] in self?.retireEarlyDASHReservation(for:owner,receipt:receipt)},
                            debugConfigureSession:debugEarlyDASHConfigureSession,debugRelayFactory:debugEarlyDASHRelayFactory)
                        #else
                        let reservation=SharedReferenceEarlyDASHReservation.start(plan:plan,mediaID:owner,
                            foregroundProof:receipt.referenceTransportOptimizationPrepareAuthorized,securityOwner:receipt.makeNativeSecurityOwner(api:api),
                            ownerCurrent:confirmed.ownerIsCurrent(),foregroundRetirement:foregroundNotification,
                            onForegroundRetired:{[weak self,weak receipt] in self?.retireEarlyDASHReservation(for:owner,receipt:receipt)})
                        #endif
                        receipt.earlyDASHReservation=reservation
                        activeEarlyDASHReservation=reservation
                    }
                    return receipt
                case .fallbackToMainActorStream(let fb):
                    offMainPreReturnAt=fb.offMainPreReturnAt
                    offMainFence.takeEarlyLaunchForAdoption().launch?.retire()
                    fallbackFromOffMain=fb
                }
            }

            let auth=catalog.snapshot()
            // Actual shared Mac resolveSearchVideo: explicit CID starts its
            // private raw overlap, default unknown CID defers to actual /view.
            let movie:Movie,selected:Int?,searchReceipt:DesktopCatalog.ResolvedSearchDetailReceipt?
            let searchReturnedAt:Double
            if let fb=fallbackFromOffMain {
                movie=fb.movie;selected=fb.selectedCID;searchReturnedAt=fb.searchReturnedAt
                if let details=fb.details,!movie.isPGC {
                    let key=catalog.startupSpeculationIdentity(movie)
                    searchReceipt=DesktopCatalog.ResolvedSearchDetailReceipt(details:details,key:key,account:auth,
                        requestedCID:selected,expiresAt:Date().addingTimeInterval(20),
                        preflightReservation:nil,completedOffMainWBI:fb.completedWBI,
                        viewNetworkWindow:fb.viewNetworkWindow)
                }else{
                    fb.completedWBI?.cancel()
                    searchReceipt=nil
                }
            }else if let pgcRoute {
                let resolved=try await catalog.resolveSearchPGC(route:pgcRoute,expectedAuth:auth)
                guard cid==nil || cid==resolved.1 else{throw CatalogError.rejected}
                movie=resolved.0;selected=resolved.1;searchReceipt=nil
                searchReturnedAt=CACurrentMediaTime()
            }else if let seed {
                // Same Mac ordinary card/explicit part: Catalog.stream
                // verifies the seed/part through the real authoritative /view.
                movie=seed;selected=cid;searchReceipt=nil
                searchReturnedAt=CACurrentMediaTime()
            }else{
                (movie,selected,searchReceipt)=try await catalog.resolveSearchVideo(
                    bvid:bvid,aid:aid,page:page,cid:cid,expectedAuth:auth,
                    permitsExplicitRawOverlap:requestedEntry == nil || requestedEntry == .newOpen || requestedEntry == .manualPage,
                    referenceOwner:ownerAuthority,referenceConfirmedAt:confirmedAt)
                searchReturnedAt=CACurrentMediaTime()
            }
            try Task.checkCancellation()
            guard confirmed.ownerIsCurrent(),catalog.snapshot()==auth else{throw CatalogError.changedScope}
            let decision=entryDecision ?? SharedPlaybackEntryDecision.resolve(requestedEntry:requestedEntry,
                explicitResume:requestedResume != nil,preferredCID:selected,previousBVID:nil,nextBVID:movie.bvid,
                previousWantsPlayback:false,autoplay:wantsPlayback,playbackIntentOverride:nil)
            let entry=decision.entry
            if !startedHistoryAtStart {
                history.begin(movie:movie,entryIntent:entry,selectedCID:selected,catalog:catalog)
            }
            let key=catalog.startupSpeculationIdentity(movie)
            let traceBox=ReferenceTraceBox()
            // Actual shared Mac stream: same cache claim, owner, WBI/full
            // fallback order, selection and signed plan. No BiliAPIClient
            // fetchStartupPlayURL or VideoPreloadCenter path is called here.
            let streamRequestedAt=CACurrentMediaTime()
            let (plan,details,actualCID,cacheCommit)=try await catalog.stream(movie,selectedCID:selected,
                entryIntent:entry,expectedAuth:auth,
                resolvedSearchReceipt:searchReceipt,referenceOwnerID:owner,referenceDemand:confirmed,
                onReferenceReady:{traceBox.trace=$0})
            try Task.checkCancellation()
            guard confirmed.ownerIsCurrent(),catalog.snapshot()==auth,catalog.startupSpeculationIdentity(movie)==key,
                  catalog.isCurrentSelection(plan),let trace=traceBox.trace,
                  let manifest=plan.manualManifest,manifest.cid==actualCID,manifest.bvid==movie.bvid
            else{throw CatalogError.changedScope}
            // The shared backend also supports the single integrated DURL
            // plan with its own direct native grant. Multipart/other formats
            // are not silently passed to the older mobile path.
            guard (plan.variant.videoStream != nil && plan.variant.audioStream != nil) ||
                    SharedReferenceDASHPreparation.isSingleProgressive(plan) else{throw CatalogError.unsupported}
            let explicitTime=SharedReferenceHistoryCoordinator.explicitResumeTime(entryIntent:entry,
                readsHistory:decision.readsHistory,preferredCID:selected ?? actualCID,actualCID:actualCID,
                accountResume:requestedResume,savedCID:nil,savedElapsed:nil,
                recoverySeconds:entry == .recovery ? requestedResume:nil) ?? 0
            let video=VideoItem(bvid:movie.bvid,aid:details.aid ?? movie.aid,title:details.title ?? movie.title,
                pic:movie.pic,desc:details.desc,duration:movie.duration,pubdate:movie.pubdate,owner:details.owner,
                stat:details.stat,cid:actualCID,pages:details.pages,dimension:details.dimension,
                pgcSeasonID:movie.pgcSeasonID,pgcEpisodeID:movie.pgcEpisodeID,ugcSeason:details.ugcSeason)
            let receipt=MobileMacReferencePlaybackReceipt(ownerID:owner,ownerAuthority:ownerAuthority,movie:movie,video:video,cid:actualCID,
                plan:plan,details:details,entryIntent:entry,initialWantsPlayback:wantsPlayback,historyCoordinator:history,
                explicitHistoryRequest:catalogHistoryRequest,explicitResumeTime:explicitTime,
                trace:trace,confirmedAt:confirmedAt,driverEnteredAt:driverEnteredAt,searchReturnedAt:searchReturnedAt,
                streamRequestedAt:streamRequestedAt,offMainPreReturnAt:offMainPreReturnAt,
                mainResumedAfterOffMainAt:mainResumedAfterOffMainAt,key:key,auth:auth,foregroundScope:foregroundScope,commit:cacheCommit,
                coordinator:self,isCardDemand:isCardDemand,enginePreference:enginePreference,nativeSecurityEpoch:nativeSecurityEpoch)
            // Start the early DASH transport transaction (`bytes=0-` relay + audio precheck)
            // after authoritative Catalog selection — target-position-independent, so both
            // cold (`resume == 0`) and resume (`resume > 0` / automatic history / READY) opens benefit.
            if effectiveAllowsEarlyDASHReservation,receipt.referenceTransportOptimizationPrepareAuthorized,
               plan.networkSelection.isAutomatic,!movie.isPGC,UIApplication.shared.applicationState == .active,
               confirmed.ownerIsCurrent() {
                #if DEBUG
                let reservation=SharedReferenceEarlyDASHReservation.start(plan:plan,mediaID:owner,
                    foregroundProof:receipt.referenceTransportOptimizationPrepareAuthorized,securityOwner:receipt.makeNativeSecurityOwner(api:api),
                    ownerCurrent:confirmed.ownerIsCurrent(),foregroundRetirement:foregroundNotification,
                    onForegroundRetired:{[weak self,weak receipt] in self?.retireEarlyDASHReservation(for:owner,receipt:receipt)},
                    debugConfigureSession:debugEarlyDASHConfigureSession,debugRelayFactory:debugEarlyDASHRelayFactory)
                #else
                let reservation=SharedReferenceEarlyDASHReservation.start(plan:plan,mediaID:owner,
                    foregroundProof:receipt.referenceTransportOptimizationPrepareAuthorized,securityOwner:receipt.makeNativeSecurityOwner(api:api),
                    ownerCurrent:confirmed.ownerIsCurrent(),foregroundRetirement:foregroundNotification,
                    onForegroundRetired:{[weak self,weak receipt] in self?.retireEarlyDASHReservation(for:owner,receipt:receipt)})
                #endif
                receipt.earlyDASHReservation=reservation
                activeEarlyDASHReservation=reservation
            }
            return receipt
        }
        let readmitClosure:@MainActor (SharedPlaybackEntryDecision,Double?)->Result<MobileMacReferencePending,Error> = {[weak self] decision,target in
            Result {
                guard let self else{throw CatalogError.changedScope}
                return try self.beginOwned(bvid:bvid,aid:aid,page:page,cid:cid,seed:seed,pgcRoute:pgcRoute,
                    requestedEntry:decision.entry,requestedResume:target,sourceHistoryRequest:sourceHistoryRequest,
                    catalogHistoryRequest:catalogHistoryRequest,isCardDemand:false,entryDecision:decision)
            }
        }
        // Off-main MISS fast path: `offMainTask` is already executing detached off
        // `@MainActor`. Store `work` directly on `MobileMacReferencePending` so the
        // caller of `pending.resolve()` awaits `offMainTask.value` and executes
        // `finalizeOffMainMissStartup` inline on `@MainActor` in ONE single turn
        // (eliminating the second `@MainActor` `Task.value` continuation hop).
        if let offMainTask, offMainKey != nil {
            let cancelOffMain:@Sendable ()->Void = {
                offMainFence.retireOwner()
                offMainTask.cancel()
            }
            activeTask=nil
            activeOffMainCancel=cancelOffMain
            return MobileMacReferencePending(id:owner,bvid:bvid,requestedCID:cid,requestedPGCEpisodeID:pgcRoute?.episodeID,
                requestedPGCSeasonID:pgcRoute?.seasonID,confirmedAt:confirmedAt,initialWantsPlayback:wantsPlayback,
                task:nil,directWork:work,cancelDirect:cancelOffMain,
                ownerAuthority:ownerAuthority,retireOffMainFence:{offMainFence.retireOwner()},coordinator:self,
                readmit:readmitClosure)
        }
        // Actual sole Catalog admission runs through its first suspension
        // before handing the pending route to SwiftUI (not another HTTP task).
        let task:Task<MobileMacReferencePlaybackReceipt,Error>
        if #available(iOS 26.0,*) {task=Task.immediate(priority:.userInitiated,operation:work)}
        else{task=Task(priority:.userInitiated,operation:work)}
        activeOffMainCancel=nil
        activeTask=task
        return MobileMacReferencePending(id:owner,bvid:bvid,requestedCID:cid,requestedPGCEpisodeID:pgcRoute?.episodeID,
            requestedPGCSeasonID:pgcRoute?.seasonID,confirmedAt:confirmedAt,initialWantsPlayback:wantsPlayback,task:task,
            ownerAuthority:ownerAuthority,retireOffMainFence:{offMainFence.retireOwner()},coordinator:self,
            readmit:readmitClosure)
    }
    fileprivate func finish(_ pending:MobileMacReferencePending) async throws->MobileMacReferencePlaybackReceipt {
        let owner=pending.id
        guard owns(owner) else{throw CatalogError.changedScope}
        defer{
            if owns(owner){
                activeTask=nil
                activeOffMainCancel=nil
            }
        }
        do {
            let result:MobileMacReferencePlaybackReceipt
            if let directWork=pending.takeDirectWork() {
                result=try await directWork()
            } else if let task=pending.task {
                result=try await withTaskCancellationHandler {try await task.value} onCancel:{task.cancel()}
            } else {
                throw CatalogError.changedScope
            }
            try Task.checkCancellation()
            guard owns(owner),pending.matches(result),result.isCurrent() else{throw CatalogError.changedScope}
            return result
        }catch{
            if owns(owner){retire(owner)}
            throw error
        }
    }
    @MainActor private final class ReferenceTraceBox {var trace:DesktopCatalog.ReferenceTrace?}
}
#endif
