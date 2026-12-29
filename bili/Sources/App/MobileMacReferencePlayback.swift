#if os(iOS)
import Foundation
import QuartzCore

/// Dedicated reference development route; never silently falls back to the
/// separate old mobile backend after entering this route.
nonisolated enum MacReferencePlaybackMode {
    static let enabledKey="cc.bili.referenceBackend.mac1158.v1"
    static var isEnabled:Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey:enabledKey)
        #else
        false
        #endif
    }
}

@MainActor final class MobileMacReferencePlaybackReceipt:Hashable {
    nonisolated let id:UUID
    nonisolated let referenceOwnerAuthority:SharedReferenceOwnerAuthority
    let movie:Movie
    let video:VideoItem
    let cid:Int
    let plan:MacDeclaredPlaybackPlan
    let trace:DesktopCatalog.ReferenceTrace
    let confirmedAt:Double
    let isCardDemand:Bool
    private let key:DesktopCatalog.StartupWarmKey
    private let capturedAuth:BiliAccountCredentialSnapshot
    private let foregroundScope:SharedForegroundLinkScope
    private let commit:DesktopCatalog.StartupCacheCommit?
    private weak var coordinator:MobileMacReferenceCoordinator?
    private var spent=false
    private var didCommit=false

    init(ownerID:UUID,ownerAuthority:SharedReferenceOwnerAuthority,movie:Movie,video:VideoItem,cid:Int,plan:MacDeclaredPlaybackPlan,
        trace:DesktopCatalog.ReferenceTrace,confirmedAt:Double,key:DesktopCatalog.StartupWarmKey,
        auth:BiliAccountCredentialSnapshot,foregroundScope:SharedForegroundLinkScope,
        commit:DesktopCatalog.StartupCacheCommit?,coordinator:MobileMacReferenceCoordinator,isCardDemand:Bool) {
        id=ownerID;referenceOwnerAuthority=ownerAuthority;self.movie=movie;self.video=video;self.cid=cid;self.plan=plan
        self.trace=trace;self.confirmedAt=confirmedAt;self.isCardDemand=isCardDemand;self.key=key;capturedAuth=auth;self.foregroundScope=foregroundScope;self.commit=commit;self.coordinator=coordinator
    }
    nonisolated static func ==(lhs:MobileMacReferencePlaybackReceipt,rhs:MobileMacReferencePlaybackReceipt)->Bool{lhs.id==rhs.id}
    nonisolated func hash(into hasher:inout Hasher){hasher.combine(id)}
    func isCurrentScope()->Bool {
        guard referenceOwnerAuthority.isLive,let coordinator,coordinator.stillSupportsReference(id,expectedScope:foregroundScope) else{return false}
        let catalog=coordinator.catalog
        return !Task.isCancelled && catalog.snapshot()==capturedAuth &&
            catalog.startupSpeculationIdentity(movie)==key && catalog.isCurrentSelection(plan) &&
            plan.manualManifest.map{$0.bvid==movie.bvid && $0.cid==cid}==true
    }
    func isCurrent()->Bool {
        isCurrentScope() && plan.manualManifest.map{PlayURLMediaExpiration.isReusable(expirationDate:$0.expiresAt)}==true
    }
    var referenceStartupOwnerID:UUID{id}
    var referenceColdStartupAuthorized:Bool {
        guard spent,isCurrent(),let proof=trace.coldStartupProof,
              proof.ownerID==id,proof.bvid==movie.bvid,proof.cid==cid,
              proof.requestedQuality==trace.requestedQuality,
              plan.manualManifest?.data.audioRecoveryLaneOrigin==proof.origin else{return false}
        return true
    }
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
        guard bvid==movie.bvid,cid==self.cid,isCurrent() else{return nil}
        return plan
    }
    /// Same shared Catalog cache-commit method as Desktop, after the current
    /// adapter assigns the exact authoritative plan. No raw response escapes
    /// a canceled old route or promotes the old mobile preload cache.
    func commitAssignedPlan() {
        guard spent,!didCommit,isCurrent(),let coordinator else{return}
        didCommit=true
        coordinator.catalog.commitOpenedStartup(commit,movie:movie,cid:cid)
    }
    func retire(){coordinator?.retire(id)}
}

/// One confirmed demand owner, minted before the window animation. The
/// destination awaits this exact Task; it cannot create another Catalog flight.
@MainActor final class MobileMacReferencePending:Hashable {
    nonisolated let id:UUID
    let bvid:String?
    let confirmedAt:Double
    fileprivate let task:Task<MobileMacReferencePlaybackReceipt,Error>
    fileprivate weak var coordinator:MobileMacReferenceCoordinator?
    private var claimed=false
    fileprivate init(id:UUID,bvid:String?,confirmedAt:Double,task:Task<MobileMacReferencePlaybackReceipt,Error>,
        coordinator:MobileMacReferenceCoordinator) {
        self.id=id;self.bvid=bvid;self.confirmedAt=confirmedAt;self.task=task;self.coordinator=coordinator
    }
    nonisolated static func ==(lhs:MobileMacReferencePending,rhs:MobileMacReferencePending)->Bool{lhs.id==rhs.id}
    nonisolated func hash(into hasher:inout Hasher){hasher.combine(id)}
    func resolve() async throws->MobileMacReferencePlaybackReceipt {
        guard !claimed,let coordinator,coordinator.owns(id) else{throw CatalogError.changedScope}
        claimed=true
        return try await coordinator.finish(self)
    }
    func retire(){coordinator?.retire(id)}
}

@MainActor final class MobileMacReferenceCoordinator {
    let catalog:DesktopCatalog
    private unowned let api:BiliAPIClient
    private var activeOwner:UUID?
    private var activeAuthority:SharedReferenceOwnerAuthority?
    private var activeTask:Task<MobileMacReferencePlaybackReceipt,Error>?
    init(api:BiliAPIClient,transportConfiguration:URLSessionConfiguration?=nil) {
        self.api=api
        // Same Mac reference HTTP transport configuration by default; tests
        // may inject only a URLProtocol transport. Real credential versions,
        // preferences and cooldowns still belong to the existing mobile app.
        let authority=api.libraryStore.sharedMacReferenceCatalogAuthority()
        catalog=DesktopCatalog(account:api.sessionStore,configuration:transportConfiguration,
            recommendationDefaults:authority.defaults,historyDefaults:authority.defaults,
            referenceAuthority:authority,risk:api.riskControl)
    }
    func owns(_ owner:UUID)->Bool {activeOwner==owner && activeAuthority?.id==owner && activeAuthority?.isLive==true}
    func stillSupportsReference(_ owner:UUID,expectedScope:SharedForegroundLinkScope)->Bool {
        owns(owner) && api.libraryStore.videoDetailAutoplayEnabled &&
            api.libraryStore.playbackEnginePreference == .mpv && api.foregroundLinkScope()==expectedScope
    }
    func retire(_ owner:UUID) {
        guard activeOwner==owner else{return}
        activeAuthority?.retire();activeAuthority=nil
        activeOwner=nil;activeTask?.cancel();activeTask=nil
    }
    func open(bvid:String?,aid:Int?,page:Int?,cid:Int?,sourceURL:URL?) async throws->MobileMacReferencePlaybackReceipt {
        try await beginOwned(bvid:bvid,aid:aid,page:page,cid:cid,sourceURL:sourceURL,seed:nil).resolve()
    }
    func openCard(video:VideoItem) async throws->MobileMacReferencePlaybackReceipt {
        try await beginCard(video:video).resolve()
    }
    func beginCard(video:VideoItem) throws->MobileMacReferencePending {
        guard !video.isPGCEpisode,(video.historyResumeTime ?? 0)<=0.25 else{throw CatalogError.unsupported}
        return try beginOwned(bvid:video.bvid,aid:video.aid,page:nil,cid:nil,sourceURL:nil,seed:Movie(video))
    }
    private func beginOwned(bvid:String?,aid:Int?,page:Int?,cid:Int?,sourceURL:URL?,seed:Movie?) throws->MobileMacReferencePending {
        guard let foregroundScope=api.foregroundLinkScope(),
              api.libraryStore.videoDetailAutoplayEnabled,
              api.libraryStore.playbackEnginePreference == .mpv,
              SharedDeclaredPlaybackNetworkSelection.supportsMacSelection(api.libraryStore.playbackCDNPreference),
              (sourceURL.flatMap(BiliVideoLink.init(url:))?.resumeTime ?? 0)<=0.25 else {
            throw CatalogError.unsupported
        }
        activeAuthority?.retire();activeTask?.cancel()
        let owner=UUID(),confirmedAt=CACurrentMediaTime(),issuedAt=DispatchTime.now().uptimeNanoseconds
        let ownerAuthority=SharedReferenceOwnerAuthority(id:owner)
        activeOwner=owner;activeAuthority=ownerAuthority
        let confirmed=DesktopCatalog.ReferenceConfirmedDemand(ownerID:owner,bvid:bvid,aid:aid,page:page,cid:cid,
            confirmedAt:confirmedAt,issuedAt:issuedAt,scope:foregroundScope,
            ownerIsCurrent:{[weak self] in self?.stillSupportsReference(owner,expectedScope:foregroundScope)==true})
        let task=Task<MobileMacReferencePlaybackReceipt,Error>(priority:.userInitiated){[self] in
            let auth=catalog.snapshot()
            // Actual shared Mac resolveSearchVideo: explicit CID starts its
            // private raw overlap, default unknown CID defers to actual /view.
            let movie:Movie,selected:Int?,searchReceipt:DesktopCatalog.ResolvedSearchDetailReceipt?
            if let seed {
                // Same Mac ordinary card entry: Catalog.stream validates its
                // seed and retains the real owner; no separate mobile prewarm.
                movie=seed;selected=nil;searchReceipt=nil
            }else{
                (movie,selected,searchReceipt)=try await catalog.resolveSearchVideo(
                    bvid:bvid,aid:aid,page:page,cid:cid,expectedAuth:auth)
            }
            try Task.checkCancellation()
            guard confirmed.ownerIsCurrent(),!movie.isPGC,catalog.snapshot()==auth else{throw CatalogError.changedScope}
            let key=catalog.startupSpeculationIdentity(movie)
            let traceBox=ReferenceTraceBox()
            // Actual shared Mac stream: same cache claim, owner, WBI/full
            // fallback order, selection and signed plan. No BiliAPIClient
            // fetchStartupPlayURL or VideoPreloadCenter path is called here.
            let (plan,details,actualCID,cacheCommit)=try await catalog.stream(movie,selectedCID:selected,
                entryIntent:selected==nil ? .newOpen:.manualPage,expectedAuth:auth,
                resolvedSearchReceipt:searchReceipt,referenceOwnerID:owner,referenceDemand:confirmed,
                onReferenceReady:{traceBox.trace=$0})
            try Task.checkCancellation()
            guard confirmed.ownerIsCurrent(),catalog.snapshot()==auth,catalog.startupSpeculationIdentity(movie)==key,
                  catalog.isCurrentSelection(plan),let trace=traceBox.trace,
                  let manifest=plan.manualManifest,manifest.cid==actualCID,manifest.bvid==movie.bvid
            else{throw CatalogError.changedScope}
            // Current reference scope is DASH cold-from-start only. A
            // progressive/PGC/manual/recovery route is not falsely measured
            // as shared until its real native adapter is migrated.
            guard plan.variant.videoStream != nil,plan.variant.audioStream != nil else{throw CatalogError.unsupported}
            let video=VideoItem(bvid:movie.bvid,aid:details.aid ?? movie.aid,title:details.title ?? movie.title,
                pic:movie.pic,desc:details.desc,duration:movie.duration,pubdate:movie.pubdate,owner:details.owner,
                stat:details.stat,cid:actualCID,pages:details.pages,dimension:details.dimension,
                ugcSeason:details.ugcSeason)
            return MobileMacReferencePlaybackReceipt(ownerID:owner,ownerAuthority:ownerAuthority,movie:movie,video:video,cid:actualCID,
                plan:plan,trace:trace,confirmedAt:confirmedAt,key:key,auth:auth,foregroundScope:foregroundScope,commit:cacheCommit,coordinator:self,isCardDemand:seed != nil)
        }
        activeTask=task
        return MobileMacReferencePending(id:owner,bvid:bvid,confirmedAt:confirmedAt,task:task,coordinator:self)
    }
    fileprivate func finish(_ pending:MobileMacReferencePending) async throws->MobileMacReferencePlaybackReceipt {
        let owner=pending.id,task=pending.task
        guard owns(owner) else{throw CatalogError.changedScope}
        defer{if owns(owner){activeTask=nil}}
        do {
            let result=try await withTaskCancellationHandler {try await task.value} onCancel:{task.cancel()}
            try Task.checkCancellation()
            guard owns(owner),result.isCurrent() else{throw CatalogError.changedScope}
            return result
        }catch{
            if owns(owner){retire(owner)}
            throw error
        }
    }
    @MainActor private final class ReferenceTraceBox {var trace:DesktopCatalog.ReferenceTrace?}
}
#endif
