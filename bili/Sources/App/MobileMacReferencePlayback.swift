#if os(iOS)
import Foundation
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
        driverEnteredAt:Double,searchReturnedAt:Double,streamRequestedAt:Double,key:DesktopCatalog.StartupWarmKey,
        auth:BiliAccountCredentialSnapshot,foregroundScope:SharedForegroundLinkScope?,
        commit:DesktopCatalog.StartupCacheCommit?,coordinator:MobileMacReferenceCoordinator,isCardDemand:Bool,
        enginePreference:PlaybackEnginePreference) {
        id=ownerID;referenceOwnerAuthority=ownerAuthority;self.movie=movie;self.video=video;self.cid=cid;self.plan=plan
        self.details=details;self.entryIntent=entryIntent;self.initialWantsPlayback=initialWantsPlayback;self.historyCoordinator=historyCoordinator
        self.explicitHistoryRequest=explicitHistoryRequest
        initialResumeTarget=explicitResumeTime
        self.trace=trace;self.confirmedAt=confirmedAt;self.driverEnteredAt=driverEnteredAt
        self.searchReturnedAt=searchReturnedAt;self.streamRequestedAt=streamRequestedAt
        self.isCardDemand=isCardDemand;self.enginePreference=enginePreference;self.key=key;capturedAuth=auth;self.foregroundScope=foregroundScope;self.commit=commit;self.coordinator=coordinator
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
    fileprivate nonisolated let task:Task<MobileMacReferencePlaybackReceipt,Error>
    nonisolated let ownerAuthority:SharedReferenceOwnerAuthority
    fileprivate weak var coordinator:MobileMacReferenceCoordinator?
    private nonisolated let claimState=ClaimState()
    private nonisolated let retireUnclaimed:@Sendable ()->Void
    private let readmitBody:@MainActor (SharedPlaybackEntryDecision,Double?)->Result<MobileMacReferencePending,Error>
    private nonisolated final class ClaimState:@unchecked Sendable {
        private let lock=NSLock()
        private var unclaimed=true
        func take()->Bool{lock.withLock{guard unclaimed else{return false};unclaimed=false;return true}}
    }
    fileprivate init(id:UUID,bvid:String?,requestedCID:Int?,requestedPGCEpisodeID:Int?,requestedPGCSeasonID:Int?,
        confirmedAt:Double,initialWantsPlayback:Bool,task:Task<MobileMacReferencePlaybackReceipt,Error>,
        ownerAuthority:SharedReferenceOwnerAuthority,coordinator:MobileMacReferenceCoordinator,
        readmit:@escaping @MainActor (SharedPlaybackEntryDecision,Double?)->Result<MobileMacReferencePending,Error>) {
        self.readmitBody=readmit
        self.id=id;self.bvid=bvid;self.requestedCID=requestedCID;self.confirmedAt=confirmedAt;self.returnedAt=CACurrentMediaTime();self.initialWantsPlayback=initialWantsPlayback;self.task=task;self.coordinator=coordinator
        self.requestedPGCEpisodeID=requestedPGCEpisodeID;self.requestedPGCSeasonID=requestedPGCSeasonID
        self.ownerAuthority=ownerAuthority
        retireUnclaimed={[weak coordinator] in
            Task{@MainActor in coordinator?.retire(id)}
        }
    }
    deinit {
        // SwiftUI may drop a route before mounting the VM. That unclaimed
        // task must end, even if no navigation callback has ever existed.
        // A claimed current receipt is not affected by dropping this wrapper.
        if claimState.take(){ownerAuthority.retire();task.cancel();retireUnclaimed()}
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
    let catalog:DesktopCatalog
    private unowned let api:BiliAPIClient
    private var activeOwner:UUID?
    private var activeEnginePreference:PlaybackEnginePreference?
    private var activeAuthority:SharedReferenceOwnerAuthority?
    private var activeHistory:SharedReferenceHistoryCoordinator?
    private var activeEarlyDASHReservation:SharedReferenceEarlyDASHReservation?
    private let allowsEarlyDASHReservation:Bool
    private struct Speculation:Equatable {
        let owner:UUID?
        let key:DesktopCatalog.StartupWarmKey
        let producerID:UUID?
    }
    private var speculativeOwner:Speculation?
    private var activeTask:Task<MobileMacReferencePlaybackReceipt,Error>?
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
        activeEarlyDASHReservation?.retire();activeEarlyDASHReservation=nil
        activeHistory?.invalidate();activeHistory=nil
        activeOwner=nil;activeEnginePreference=nil;activeTask?.cancel();activeTask=nil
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
        activeAuthority?.retire();activeHistory?.invalidate();activeTask?.cancel()
        activeEarlyDASHReservation?.retire();activeEarlyDASHReservation=nil
        let owner=UUID(),confirmedAt=CACurrentMediaTime(),issuedAt=DispatchTime.now().uptimeNanoseconds
        let ownerAuthority=SharedReferenceOwnerAuthority(id:owner)
        let admittedScope=catalog.referenceStartupScopeIdentity()
        let history=SharedReferenceHistoryCoordinator()
        activeOwner=owner;activeEnginePreference=enginePreference;activeAuthority=ownerAuthority;activeHistory=history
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
        let work:@MainActor @Sendable () async throws->MobileMacReferencePlaybackReceipt={[self] in
            let driverEnteredAt=CACurrentMediaTime()
            defer{
                // Only clean up the same dropped/canceled pending owner;
                // never remove a newer route or a still-authorized receipt.
                if !ownerAuthority.isLive,activeOwner==owner {retire(owner)}
            }
            try Task.checkCancellation()
            guard confirmed.ownerIsCurrent() else{throw CatalogError.changedScope}
            let auth=catalog.snapshot()
            // Actual shared Mac resolveSearchVideo: explicit CID starts its
            // private raw overlap, default unknown CID defers to actual /view.
            let movie:Movie,selected:Int?,searchReceipt:DesktopCatalog.ResolvedSearchDetailReceipt?
            if let pgcRoute {
                let resolved=try await catalog.resolveSearchPGC(route:pgcRoute,expectedAuth:auth)
                guard cid==nil || cid==resolved.1 else{throw CatalogError.rejected}
                movie=resolved.0;selected=resolved.1;searchReceipt=nil
            }else if let seed {
                // Same Mac ordinary card/explicit part: Catalog.stream
                // verifies the seed/part through the real authoritative /view.
                movie=seed;selected=cid;searchReceipt=nil
            }else{
                (movie,selected,searchReceipt)=try await catalog.resolveSearchVideo(
                    bvid:bvid,aid:aid,page:page,cid:cid,expectedAuth:auth,
                    permitsExplicitRawOverlap:requestedEntry == nil || requestedEntry == .newOpen || requestedEntry == .manualPage,
                    referenceOwner:ownerAuthority,referenceConfirmedAt:confirmedAt)
            }
            let searchReturnedAt=CACurrentMediaTime()
            try Task.checkCancellation()
            guard confirmed.ownerIsCurrent(),catalog.snapshot()==auth else{throw CatalogError.changedScope}
            let decision=entryDecision ?? SharedPlaybackEntryDecision.resolve(requestedEntry:requestedEntry,
                explicitResume:requestedResume != nil,preferredCID:selected,previousBVID:nil,nextBVID:movie.bvid,
                previousWantsPlayback:false,autoplay:wantsPlayback,playbackIntentOverride:nil)
            let entry=decision.entry
            history.begin(movie:movie,entryIntent:entry,selectedCID:selected,catalog:catalog)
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
                streamRequestedAt:streamRequestedAt,key:key,auth:auth,foregroundScope:foregroundScope,commit:cacheCommit,
                coordinator:self,isCardDemand:isCardDemand,enginePreference:enginePreference)
            // Start only the actual cold transport transaction after authoritative
            // Catalog selection. Automatic history that may still choose an
            // initial nonzero target waits for its existing shared resume decision.
            // Native presentation still claims the exact reservation once.
            if allowsEarlyDASHReservation,receipt.referenceColdPrepareAuthorized,!history.hasAutomaticResumeAdmission,
               plan.networkSelection.isAutomatic,!movie.isPGC,UIApplication.shared.applicationState == .active,
               confirmed.ownerIsCurrent() {
                let reservation=SharedReferenceEarlyDASHReservation.start(plan:plan,mediaID:owner,
                    foregroundProof:receipt.referenceColdPrepareAuthorized,securityOwner:receipt.makeNativeSecurityOwner(api:api),
                    ownerCurrent:confirmed.ownerIsCurrent(),foregroundRetirement:UIApplication.willResignActiveNotification,
                    onForegroundRetired:{[weak self,weak receipt] in self?.retireEarlyDASHReservation(for:owner,receipt:receipt)})
                receipt.earlyDASHReservation=reservation
                activeEarlyDASHReservation=reservation
            }
            return receipt
        }
        // Actual sole Catalog admission runs through its first suspension
        // before handing the pending route to SwiftUI (not another HTTP task).
        let task:Task<MobileMacReferencePlaybackReceipt,Error>
        if #available(iOS 26.0,*) {task=Task.immediate(priority:.userInitiated,operation:work)}
        else{task=Task(priority:.userInitiated,operation:work)}
        activeTask=task
        return MobileMacReferencePending(id:owner,bvid:bvid,requestedCID:cid,requestedPGCEpisodeID:pgcRoute?.episodeID,
            requestedPGCSeasonID:pgcRoute?.seasonID,confirmedAt:confirmedAt,initialWantsPlayback:wantsPlayback,task:task,
            ownerAuthority:ownerAuthority,coordinator:self,readmit:{[weak self] decision,target in
                Result {
                    guard let self else{throw CatalogError.changedScope}
                    return try self.beginOwned(bvid:bvid,aid:aid,page:page,cid:cid,seed:seed,pgcRoute:pgcRoute,
                        requestedEntry:decision.entry,requestedResume:target,sourceHistoryRequest:sourceHistoryRequest,
                        catalogHistoryRequest:catalogHistoryRequest,isCardDemand:false,entryDecision:decision)
                }
            })
    }
    fileprivate func finish(_ pending:MobileMacReferencePending) async throws->MobileMacReferencePlaybackReceipt {
        let owner=pending.id,task=pending.task
        guard owns(owner) else{throw CatalogError.changedScope}
        defer{if owns(owner){activeTask=nil}}
        do {
            let result=try await withTaskCancellationHandler {try await task.value} onCancel:{task.cancel()}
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
