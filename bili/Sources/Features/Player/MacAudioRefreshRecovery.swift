import Foundation
import QuartzCore

extension MacDeclaredPlaybackPlan {
    /// Exact signed URLs from confirmed probes or bounded attempted native audio opens, scoped to one media owner.
    /// A fresh URL on the same host is allowed. Do not retain a second codec shortcut.
    func excludingFailedAudioForRecovery(_ excluded: Set<URL>, matching requested: MacRenditionKey) -> Self? {
        guard MacRenditionKey(variant) == requested, expectsExternalAudio else { return nil }
        let runnable = audioCandidates.filter { !excluded.contains($0) && networkSelection.permitsDeclaredMediaURL($0) }
        guard !runnable.isEmpty else { return nil }
        return .init(scope: scope, credentialVersion: credentialVersion, accountMID: accountMID,
            videoCandidates: videoCandidates, audioCandidates: runnable,
            knownFailedAudioCandidates: knownFailedAudioCandidates,
            audioProbePrefixBytes: audioProbePrefixBytes, requiresHardwareDecode: requiresHardwareDecode,
            variant: variant, redirectTrapContext: nil, manualManifest: manualManifest,
            audioCompatibilityFallbackStreamIDs: audioCompatibilityFallbackStreamIDs.filter { !excluded.contains($0.key) },
            audioContinuitySettings:audioContinuitySettings,networkSelection:networkSelection,streamSource:streamSource)
    }

    func replacingRecoveryVideoRoute(_ replacement:PlayVariant)->Self? {
        guard let url=replacement.videoURL,let stream=variant.videoStream,
              replacement.videoStream==stream,MacRenditionKey(replacement)==MacRenditionKey(variant),
              replacement.audioStream==variant.audioStream,replacement.audioURL==variant.audioURL,
              SameRepresentationRouteCandidateSelector.declaresExactVideoURL(url,stream:stream),
              networkSelection.permitsDeclaredMediaURL(url) else{return nil}
        let routes=([url]+videoCandidates).removingDuplicates().filter{BiliDeclaredMediaPolicy.acceptsRelay($0) &&
            networkSelection.permitsDeclaredMediaURL($0)}
        return .init(scope:scope,credentialVersion:credentialVersion,accountMID:accountMID,videoCandidates:Array(routes.prefix(3)),
            audioCandidates:audioCandidates,knownFailedAudioCandidates:knownFailedAudioCandidates,audioProbePrefixBytes:audioProbePrefixBytes,
            requiresHardwareDecode:requiresHardwareDecode,variant:replacement,redirectTrapContext:redirectTrapContext,
            manualManifest:manualManifest,audioCompatibilityFallbackStreamIDs:audioCompatibilityFallbackStreamIDs,
            audioContinuitySettings:audioContinuitySettings,networkSelection:networkSelection,streamSource:streamSource,
            targetDASHCandidateCount:targetDASHCandidateCount,targetProgressiveCandidateCount:targetProgressiveCandidateCount)
    }
    var usesAudioCompatibilityFallback: Bool { !audioCompatibilityFallbackStreamIDs.isEmpty }

    /// The candidate is always one actual server-declared audio spec. The exact
    /// video plan, signed routes, geometry, HDR and every selected video field survive.
    func replacingRecoveryAudio(stream: DASHStream, candidates: MPVDeclaredAudioCandidatePlanner.Plan,
        excluded: Set<URL>, compatibility: Bool, continuity:MacAudioContinuitySettings?=nil) -> Self? {
        guard expectsExternalAudio, let id=stream.id else{return nil}
        let declared=Set([URL(string:stream.baseURL)].compactMap{$0}+stream.backupPlayURLs)
        let runnable=candidates.runnableURLs.filter{declared.contains($0) && !excluded.contains($0) && DASHAudioRecovery.accepts($0) && networkSelection.permitsDeclaredMediaURL($0)}
        guard let url=runnable.first else{return nil}
        let precheck=MPVAudioStartupPrecheck.initializationProbeLimit(selectedStream:stream,advertised:[stream],runnableURLs:runnable)
        let replacement=variant.replacingAudio(stream:stream,url:url)
        guard MacRenditionKey(replacement)==MacRenditionKey(variant) else{return nil}
        return .init(scope:scope,credentialVersion:credentialVersion,accountMID:accountMID,
            videoCandidates:videoCandidates,audioCandidates:runnable,
            knownFailedAudioCandidates:candidates.knownFailedURLs.filter{declared.contains($0) && networkSelection.permitsDeclaredMediaURL($0)},
            audioProbePrefixBytes:precheck,requiresHardwareDecode:requiresHardwareDecode,variant:replacement,
            redirectTrapContext:nil,manualManifest:manualManifest,
            audioCompatibilityFallbackStreamIDs:compatibility ? Dictionary(uniqueKeysWithValues:runnable.map{($0,id)}):[:],
            audioContinuitySettings:continuity,networkSelection:networkSelection,streamSource:streamSource)
    }

}

/// One speculative same-spec request is the existing recovery request, not a
/// new budget. Transfer keeps its owner valid while the old handle is retired.
nonisolated struct MacEarlyAudioRefreshOwnership {
    // One in-memory preparation slot, keyed by the exact owner and phase.
    enum PreparedOwner: Equatable,Sendable {case fresh(UUID),compatibility(UUID)}
    private enum Phase { case idle, reserved(token:UUID,attempt:UUID), transferred(UUID), spent }
    private var phase:Phase = .idle
    private(set) var hasReservedExactRequest=false
    func canStartOrConsume(attempt:UUID)->Bool { switch phase {case .idle:return true;case .reserved(_,let native):return native==attempt;default:return false} }
    mutating func reserve(attempt:UUID)->UUID? {
        guard case .idle=phase else{return nil};let token=UUID();phase = .reserved(token:token,attempt:attempt);hasReservedExactRequest=true;return token
    }
    func owns(_ token:UUID)->Bool {
        switch phase {case .reserved(let id,_),.transferred(let id):return id==token;default:return false}
    }
    mutating func transfer(attempt:UUID)->UUID? {
        guard case .reserved(let token,let native)=phase,native==attempt else{return nil};phase = .transferred(token);return token
    }
    mutating func cancelUntransferred() { if case .reserved=phase {phase = .spent} }
    // Readiness may arrive on MainActor before an earlier trying callback.
    mutating func settleReady(){switch phase{case .idle,.reserved:phase = .spent;default:break}}
    mutating func finish(_ token:UUID) {if owns(token){phase = .spent}}
    mutating func reset(){phase = .idle;hasReservedExactRequest=false}
    static func maySupersede(verified:URL?,previous:Set<URL>,admitted:[URL])->Bool {
        guard let verified else{return false}
        return !previous.contains(verified) && admitted.contains(verified) && DASHAudioRecovery.accepts(verified) && SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(verified)
    }
    static func matchesPreparedPlan(_ prepared:MacDeclaredPlaybackPlan,_ next:MacDeclaredPlaybackPlan,
        compatibility:Bool=false)->Bool {
        matchesPlanIdentity(prepared,next,compatibility:compatibility) &&
            next.manualManifest.map{PlayURLMediaExpiration.isReusable(expirationDate:$0.expiresAt)}==true
    }
    /// Compare the exact old declaration for owner/recovery, including an
    /// expired signature. Reuse still requires matchesPreparedPlan instead.
    static func matchesPlanIdentity(_ prepared:MacDeclaredPlaybackPlan,_ next:MacDeclaredPlaybackPlan,
        compatibility:Bool=false)->Bool {
        prepared.variant==next.variant && prepared.scope==next.scope
            && prepared.credentialVersion==next.credentialVersion && prepared.accountMID==next.accountMID
            && prepared.networkSelection==next.networkSelection && prepared.streamSource==next.streamSource
            && prepared.requiresHardwareDecode==next.requiresHardwareDecode
            && prepared.videoCandidates==next.videoCandidates && prepared.audioCandidates==next.audioCandidates
            && prepared.knownFailedAudioCandidates==next.knownFailedAudioCandidates
            && prepared.audioProbePrefixBytes==next.audioProbePrefixBytes
            && prepared.manualManifest?.bvid==next.manualManifest?.bvid
            && prepared.manualManifest?.cid==next.manualManifest?.cid
            && prepared.manualManifest?.expiresAt==next.manualManifest?.expiresAt
            && prepared.audioCompatibilityFallbackStreamIDs==next.audioCompatibilityFallbackStreamIDs
            && prepared.audioContinuitySettings==next.audioContinuitySettings
            && prepared.usesAudioCompatibilityFallback==compatibility && next.usesAudioCompatibilityFallback==compatibility
    }
}

/// A retained native handle may be rearmed only after the fresh exact audio attempt
/// really exhausted, with video still loaded on this owner.
nonisolated enum MacRetainedAudioCompatibilityPolicy {
    static func allowsRecoveryRound(refreshAttempts:Int,compatibilityAttempts:Int,automatic:Bool,usesCompatibility:Bool)->Bool {
        refreshAttempts==1 && compatibilityAttempts==0 && automatic && !usesCompatibility
    }
    /// A freshly signed address is not the current native/relay identity. Keep
    /// this same-manifest comparison strict rather than mixing old/new plans.
    static func matchesSignedVideo(old:DASHStream?,new:DASHStream?,oldURL:URL?,newURL:URL?,
        oldCandidates:[URL],newCandidates:[URL],expiration:Date?,now:Date=Date())->Bool {
        guard let old,let new,let oldURL,let newURL,let expiration,
              PlayURLMediaExpiration.isReusable(expirationDate:expiration,now:now) else{return false}
        return old==new && oldURL==newURL && oldCandidates==newCandidates
    }
    static func mayKeepNativeVideo(old:MacDeclaredPlaybackPlan,next:MacDeclaredPlaybackPlan,
                                   currentDeclaredURL:URL?,tokenPresent:Bool,ownerCurrent:Bool)->Bool {
        tokenPresent && ownerCurrent && MacRenditionKey(old.variant) != nil &&
            MacRenditionKey(old.variant)==MacRenditionKey(next.variant) &&
            matchesSignedVideo(old:old.variant.videoStream,new:next.variant.videoStream,
                oldURL:old.variant.videoURL,newURL:next.variant.videoURL,oldCandidates:old.videoCandidates,
                newCandidates:next.videoCandidates,expiration:old.manualManifest?.expiresAt) &&
            currentDeclaredURL.map(old.videoCandidates.contains)==true &&
            old.scope==next.scope && old.credentialVersion==next.credentialVersion && old.accountMID==next.accountMID &&
            old.networkSelection==next.networkSelection && old.streamSource==next.streamSource &&
            old.requiresHardwareDecode==next.requiresHardwareDecode
    }
    static func allows(ownerAllows:Bool,hardDeadline:Bool,fileLoaded:Bool,restarted:Bool,advanced:Bool,
        pathMatches:Bool,healthyVideo:Bool,pendingCommand:Bool,receiptExhausted:Bool)->Bool {
        ownerAllows && !hardDeadline && fileLoaded && restarted && !advanced && pathMatches && healthyVideo
            && !pendingCommand && receiptExhausted
    }
}

/// Opt-in policy change: a complete observed 302 denial of every exact clean
/// audio route can consume the *existing* one fresh exact PlayURL request
/// before video preflight finishes. No incomplete/timeout/native evidence.
nonisolated enum MacEarlyTerminalAudioFirstPolicy {
    static var enabled:Bool {
#if !DEBUG
        true
#elseif DEBUG
        UserDefaults.standard.bool(forKey:"experimentalEarlyTerminalAudioFirst")
#else
        false
#endif
    }
    static func provesZeroByteDenied302(delegateStatus:Int?,detailStatus:Int?,observedDenied:Bool,bytes:Int?)->Bool {
        delegateStatus==302 && detailStatus==302 && observedDenied && bytes==0
    }
    static func allows(receipt:SharedAudioAttemptReceipt,stream:DASHStream?,runnable:[URL],
        denied302:Set<URL>,allUnavailable:Bool,ownerPreparing:Bool,ordinaryJoinStarted:Bool,
        exactContext:Bool,refreshBudgetAvailable:Bool,now:Double,deadline:Double)->Bool {
        guard ownerPreparing,!ordinaryJoinStarted,exactContext,refreshBudgetAvailable,
              now.isFinite,deadline.isFinite,now<deadline,allUnavailable,!runnable.isEmpty,
              receipt.admittedURLs==Set(runnable),receipt.scopedExcludedURLs.isEmpty,
              receipt.unconfirmedProbeURLs.isEmpty,receipt.confirmedProbeFailures==receipt.admittedURLs,
              denied302==receipt.admittedURLs,receipt.authorizesSecondCompatibleAudio(for:stream),
              runnable.allSatisfy({DASHAudioRecovery.accepts($0) && SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0) && !$0.isPCDNOrMCDNURL}) else{return false}
        return true
    }
}

nonisolated enum MacAudioRefreshRecoveryBudget {
    static func allows(attempts: Int, isLoading: Bool, current: Bool, automatic: Bool,
                       networkUnavailable: Bool, hasExactRepresentation: Bool) -> Bool {
        automatic && hasExactRepresentation && SharedPlaybackRefreshPolicy.canStartPlayURLRefresh(
            attemptCount: attempts, limit: 1, isLoading: isLoading, isCurrent: current,
            isNetworkUnavailable: networkUnavailable, retryNotBefore: nil, now: Date())
    }
}

/// One normal alternate, with a second distinct spec only for the confirmed pre-native redirect trap. The fresh same-spec plan has
/// exhausted all admitted signed URLs. Unattempted/ambiguous URLs never count.
nonisolated enum MacCompatibleHedgePreparedAdmission {
    enum Decision:Equatable {case submit,recheck,discard}
    static func decide(ownerMatches:Bool,manifestReusable:Bool,declared:Bool,proofFresh:Bool?)->Decision {
        guard ownerMatches,manifestReusable,declared else{return .discard}
        // nil is the result of the one ordinary recheck; the committed
        // declaration is still checked, but never issue another recheck.
        return proofFresh == false ? .recheck:.submit
    }
}

nonisolated enum MacAudioCompatibilityRecoveryBudget {
    /// The same owner spends the one speculative compatibility reservation
    /// synchronously before offering a socket. Cancellation or lack of a spare
    /// slot never refunds it; only the established media-owner reset does.
    static func reservePrecheck(_ spent:inout Bool)->Bool {
        guard !spent else{return false};spent=true;return true
    }
    /// Planning/probing only. The real commit continues to use allows() plus
    /// the current native receipt's confirmed exhaustion. No early abort.
    static func allowsPreparation(firstExhausted:Bool,freshAttempts:Int,compatibilityAttempts:Int,spent:Bool,
        receipt:SharedAudioAttemptReceipt?,stream:DASHStream?,pendingURL:URL?)->Bool {
        guard firstExhausted,freshAttempts==1,compatibilityAttempts==0,!spent,
            let receipt,let pendingURL,receipt.unconfirmedProbeURLs==[pendingURL],
            receipt.qualifiesEarlySameSpecRefresh(stream:stream) else{return false}
        return true
    }
    static func allows(freshAttempts:Int,compatibilityAttempts:Int,current:Bool,automatic:Bool,
        networkUnavailable:Bool,runnable:[URL],attemptedFailures:Set<URL>,knownFailed:[URL],
        secondProbeOnlyExhaustion:Bool=false)->Bool {
        freshAttempts==1 && (compatibilityAttempts==0 || (compatibilityAttempts==1 && secondProbeOnlyExhaustion)) && current && automatic && !networkUnavailable
            && (!runnable.isEmpty || !knownFailed.isEmpty) && Set(runnable).isSubset(of:attemptedFailures)
    }
}

/// This records verified decoded input for a declared track, not audible output.
nonisolated struct MacObservedAudioSpec: Equatable,Sendable {
    let streamID:Int?
    let codec:String?
    let bitrate:Int?
    let compatibility:Bool
    var label:String {
        [streamID.map{"ID \($0)"},codec,bitrate.map{"\($0 / 1000) kbps"},compatibility ? "兼容音轨":nil]
            .compactMap{$0}.joined(separator:" · ")
    }
    init(stream:DASHStream,compatibility:Bool){streamID=stream.id;codec=stream.codecs;bitrate=stream.bandwidth;self.compatibility=compatibility}
}

/// One in-memory snapshot. No signed URL or custom-host value enters diagnostics.
typealias MacAudioRecoveryCDNConfiguration = SharedDeclaredPlaybackNetworkSelection

/// Same-session video-only rendition change. Snapshot the actual audio-affecting
/// settings; never persist the signed URL or use this evidence for another owner.
nonisolated struct MacAudioContinuitySettings:Equatable,Sendable {
    let cdn:MacAudioRecoveryCDNConfiguration
    let backup,cellular,requiresHardwareDecode:Bool
    let codecPolicy:String
    let streamSource:PlaybackStreamSourcePreference
    static func current()->Self {
        .init(cdn:.current(),backup:PlaybackAudioURLPolicy.stored(),
            cellular:CellularBiliTrafficCompatibility.currentState.isCellularNetwork,
            requiresHardwareDecode:PlaybackHardwareDecodePolicy.stored(),codecPolicy:VideoCodecPreference.stored().rawValue,streamSource:.stored())
    }
    func matchesCurrent()->Bool { cdn.isAutomatic && self == Self.current() }
}

/// Only an actual native decoded-input callback can mint this receipt.
nonisolated struct MacAudioContinuityReceipt:Equatable,Sendable {
    let mediaID,nativeAttempt:UUID
    let bvid:String
    let cid,credentialVersion:Int
    let accountMID:Int?
    let scope:PlaybackCDNRouteHealthScope
    let stream:DASHStream
    let url:URL
    let expiresAt:Date
    let settings:MacAudioContinuitySettings

    init?(plan:MacDeclaredPlaybackPlan,url:URL,mediaID:UUID,nativeAttempt:UUID,bvid:String,cid:Int){
        let settings=MacAudioContinuitySettings.current()
        guard plan.usesAudioCompatibilityFallback,plan.scope.isCurrent(),!plan.scope.isUnknown,settings.cdn.isAutomatic,plan.streamSource==settings.streamSource,
            let stream=plan.variant.audioStream,stream.id != nil,plan.audioCandidates.contains(url),
            let source=plan.manualManifest,source.bvid==bvid,source.cid==cid,
            source.backup==settings.backup,source.cellular==settings.cellular,
            plan.requiresHardwareDecode==settings.requiresHardwareDecode,
            PlayURLMediaExpiration.isReusable(expirationDate:source.expiresAt),DASHAudioRecovery.accepts(url),plan.networkSelection.permitsDeclaredMediaURL(url),
            source.data.dash?.audio?.contains(where:{MPVAudioCompatibilityPolicy.sameSpec($0,stream) && Self.declares(url,in:$0)})==true
        else{return nil}
        self.mediaID=mediaID;self.nativeAttempt=nativeAttempt;self.bvid=bvid;self.cid=cid
        self.credentialVersion=plan.credentialVersion;self.accountMID=plan.accountMID;self.scope=plan.scope
        self.stream=stream;self.url=url;self.expiresAt=source.expiresAt;self.settings=settings
    }
    static func declares(_ url:URL,in stream:DASHStream)->Bool {
        URL(string:stream.baseURL)==url || stream.backupPlayURLs.contains(url)
    }
    func matches(plan:MacDeclaredPlaybackPlan,bvid:String,cid:Int,mediaID:UUID,nativeAttempt:UUID?)->Bool {
        self.mediaID==mediaID && self.nativeAttempt==nativeAttempt && matchesContext(plan:plan,bvid:bvid,cid:cid)
    }
    func matchesContext(plan:MacDeclaredPlaybackPlan,bvid:String,cid:Int)->Bool {
        self.bvid==bvid && self.cid==cid && credentialVersion==plan.credentialVersion && accountMID==plan.accountMID
            && scope==plan.scope && scope.isCurrent() && settings.matchesCurrent() && plan.streamSource==settings.streamSource
            && plan.usesAudioCompatibilityFallback && plan.audioCandidates.contains(url)
            && plan.variant.audioStream.map{MPVAudioCompatibilityPolicy.sameSpec($0,stream)}==true
            && plan.manualManifest?.bvid==bvid && plan.manualManifest?.cid==cid
            && PlayURLMediaExpiration.isReusable(expirationDate:expiresAt)
    }
    func matchingStream(in source:MacRenditionManifest)->DASHStream? {
        guard source.bvid==bvid,source.cid==cid,source.backup==settings.backup,source.cellular==settings.cellular,
            settings.matchesCurrent(),scope.isCurrent(),PlayURLMediaExpiration.isReusable(expirationDate:expiresAt),
            PlayURLMediaExpiration.isReusable(expirationDate:source.expiresAt) else{return nil}
        return source.data.dash?.audio?.first{MPVAudioCompatibilityPolicy.sameSpec($0,stream) && Self.declares(url,in:$0)}
    }
}

nonisolated enum MacAudioRefreshFailureEvidence {
    static func eligibleFailures(_ failures: Set<URL>, declared: [URL]) -> Set<URL> {
        failures.intersection(declared)
    }


}

nonisolated enum MacMPVRecoveryPolicy {
    static func classifyFailure(
        code: Int32,
        message: String = "",
        hasFileLoaded: Bool,
        didReportFirstFrame: Bool
    ) -> HLSBridgeFailureReason {
        MPVEndFileErrorCode.classifyEndFileError(
            code: code,
            message: message,
            hasFileLoaded: hasFileLoaded,
            didReportFirstFrame: didReportFirstFrame)
    }

    static func externalAudioExhaustedReason() -> HLSBridgeFailureReason {
        HLSBridgeFailureReason(
            layer: .stream,
            category: .externalAudioExhausted,
            statusCode: nil,
            urlHost: nil,
            rangeDescription: nil,
            underlyingDescription: DASHAudioRecovery.exhausted)
    }

    /// Always checks externalAudioRecoveryDecision first so 503 V4.1 audio exhaustion
    /// never penalizes the video variant/codec or requests a CDN refresh.
    static func recoveryDecision(
        message: String,
        reason: HLSBridgeFailureReason?,
        failedVariantID: String,
        selectedVariantID: String?,
        hasFallbackVariant: Bool,
        playURLIsLoading: Bool,
        recoveryAttemptCount: Int,
        maxRecoveryReloadAttempts: Int,
        isPlaybackInvalidatedForNavigation: Bool,
        hasPendingNavigationInterruption: Bool,
        canRequestBoundedPlayURLRefresh: Bool,
        coordinator: inout VideoDetailPlaybackRecoveryCoordinator
    ) -> VideoDetailPlaybackRecoveryDecision {
        if let audioDecision = VideoDetailPlaybackRecoveryCoordinator.externalAudioRecoveryDecision(
            message: message,
            reason: reason,
            failedVariantID: failedVariantID,
            selectedVariantID: selectedVariantID,
            isPlaybackInvalidatedForNavigation: isPlaybackInvalidatedForNavigation,
            canRequestBoundedPlayURLRefresh: canRequestBoundedPlayURLRefresh)
        {
            return audioDecision
        }
        return coordinator.receiveFailure(
            VideoDetailPlaybackRecoveryInput(
                source: .playerCallback,
                message: message,
                reason: reason,
                failedVariantID: failedVariantID,
                selectedVariantID: selectedVariantID,
                hasFallbackVariant: hasFallbackVariant,
                playURLIsLoading: playURLIsLoading,
                recoveryAttemptCount: recoveryAttemptCount,
                maxRecoveryReloadAttempts: maxRecoveryReloadAttempts,
                isPlaybackInvalidatedForNavigation: isPlaybackInvalidatedForNavigation,
                hasPendingNavigationInterruption: hasPendingNavigationInterruption))
    }

    /// Same-representation recovery may select a declared address outside the
    /// initial three preferred routes. Carry that exact selection into preflight,
    /// not an unrelated prior address. Do not increase the initial plan budget.
    static func startupRouteCandidates(preferred: URL, planned: [URL], stream: DASHStream,
        excluded: Set<URL>,excludeBiliMCDN:Bool=SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN()) -> [URL] {
        SharedReferenceDASHPreparation.orderedVideoCandidates(preferred:preferred,planned:planned,stream:stream,
            excluded:excluded,excludeBiliMCDN:excludeBiliMCDN)
    }

    static func selectSameRepresentationAlternate(
        for variant: PlayVariant,
        confirmedFailedDirectURL: URL? = nil,
        usesAutomaticCDNSelection: Bool,
        excludedURLs: Set<URL>,
        excludeBiliMCDN:Bool=SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN(),
        healthSummary: (String?) -> PlaybackCDNRouteHealthSummary
    ) -> PlayVariant? {
        SameRepresentationRouteCandidateSelector.selectAlternateVariant(
            for: variant,
            confirmedFailedDirectURL: confirmedFailedDirectURL,
            usesAutomaticCDNSelection: usesAutomaticCDNSelection,
            excludedURLs: excludedURLs,
            excludeBiliMCDN:excludeBiliMCDN,
            rankCandidates: { candidates in
                SameRepresentationRouteCandidateSelector.rankByReadOnlyHealth(
                    candidates, healthSummary: healthSummary)
            })
    }
}


/// Reference media-owner recovery. This is the Mac WindowState decision order,
/// budget and exact Catalog routes, executed by either native adapter. It owns
/// one refresh, the actual compatibility history and the separately proved
/// alternate lane; no other caller can reserve another recovery while pending.
@MainActor final class SharedReferenceDASHRecoveryOwner {
    enum Action {
        case refresh(confirmed:Bool)
        case compatible(MacDeclaredPlaybackPlan)
        case alternate(MPVExhaustedAudioLaneRecovery.Reservation)
    }
    struct Ticket {
        let id:UUID
        let plan:MacDeclaredPlaybackPlan
        let receipt:SharedAudioAttemptReceipt
        let action:Action
        let source:String
        let cdn:SharedDeclaredPlaybackNetworkSelection
        let videoHost:String?
    }
    struct Resolution {
        let plan:MacDeclaredPlaybackPlan
        let retainedVideo:SharedAudioRecoveryVideoRetention.Receipt?
        let action:String
    }
    let mediaID:UUID
    let movie:Movie
    let cid:Int
    let catalog:DesktopCatalog
    private(set) var refreshAttempts=0
    private(set) var declaredRefreshUsed=false
    private(set) var compatibilityHistory=MPVAudioCompatibilityHistory()
    private(set) var failedURLs=Set<URL>()
    private(set) var refreshHadGenuineExhaustion=false
    private var coordinator=VideoDetailPlaybackRecoveryCoordinator()
    private var videoRetryBudget=SameRepresentationRouteRetryBudget()
    private var failedVideoMemory=MPVChainFailedVideoURLMemory()
    private(set) var videoRecoveryAttempts=0
    private var outstanding:UUID?
    private var retired=false
    private let reconnectIdentity:DesktopCatalog.ReferenceReconnectIdentity
    private let reconnectNetworkUnavailable:@Sendable ()->Bool?
    struct DeferredReconnect {
        let id:UUID
        let plan:MacDeclaredPlaybackPlan
        let position:Double
        let wantsPlayback:Bool
        let reason:HLSBridgeFailureReason
    }
    private(set) var deferredReconnect:DeferredReconnect?
    private var consumedReconnect:UUID?
    private var completedReconnect:(id:UUID,plan:MacDeclaredPlaybackPlan)?

    init(mediaID:UUID,movie:Movie,cid:Int,catalog:DesktopCatalog,
        reconnectNetworkUnavailable:@escaping @Sendable ()->Bool?={NetworkPathSnapshot.shared.networkUnavailable}){
        self.mediaID=mediaID;self.movie=movie;self.cid=cid;self.catalog=catalog
        reconnectIdentity=catalog.referenceReconnectIdentity();self.reconnectNetworkUnavailable=reconnectNetworkUnavailable
    }
    func retire(){retired=true;outstanding=nil;deferredReconnect=nil;consumedReconnect=nil;completedReconnect=nil}
    func isCurrent(plan:MacDeclaredPlaybackPlan,ownerCurrent:Bool)->Bool {
        !retired && ownerCurrent && plan.manualManifest?.bvid==movie.bvid &&
            plan.manualManifest?.cid==cid && catalog.isCurrentSelection(plan)
    }
    func mayEarlyRecover(plan:MacDeclaredPlaybackPlan,result:MacAudioPrecheckResult,ownerCurrent:Bool,
                         ordinaryJoinStarted:Bool,deadline:Double)->Bool {
        guard MacEarlyTerminalAudioFirstPolicy.enabled,!movie.isPGC,isCurrent(plan:plan,ownerCurrent:ownerCurrent),
              outstanding==nil,!declaredRefreshUsed,refreshAttempts==0,compatibilityHistory.attempts==0,!plan.usesAudioCompatibilityFallback,
              plan.scope.networkClass=="wifi",plan.networkSelection.isAutomatic,plan.networkSelection.excludeBiliMCDN,
              !NetworkPathSnapshot.shared.usesCellular,!NetworkPathSnapshot.shared.isLowDataModeEnabled,
              NetworkPathSnapshot.shared.networkUnavailable != true,
              plan.manualManifest.map({PlayURLMediaExpiration.isReusable(expirationDate:$0.expiresAt)})==true,
              result.verifiedPlayableURLs.isEmpty,result.outcome.deferredInitialPrimary==nil,result.outcome.audioFiles.isEmpty,
              (result.outcome.fallbackAudio ?? []).isEmpty,result.compatiblePrepared==nil,
              result.consumedCompatibleProof==nil,result.committedCompatiblePlan==nil else{return false}
        let receipt=SharedReferenceDASHPreparation.audioReceipt(plan,result)
        let available=MacAudioRefreshRecoveryBudget.allows(attempts:refreshAttempts,isLoading:false,current:true,
            automatic:plan.networkSelection.permits(.current()),networkUnavailable:false,
            hasExactRepresentation:MacRenditionKey(plan.variant) != nil)
        return MacEarlyTerminalAudioFirstPolicy.allows(receipt:receipt,stream:plan.variant.audioStream,
            runnable:plan.audioCandidates,denied302:result.exactDenied302URLs,
            allUnavailable:result.outcome.allConfirmedUnavailable,ownerPreparing:true,ordinaryJoinStarted:ordinaryJoinStarted,
            exactContext:true,refreshBudgetAvailable:available,now:CACurrentMediaTime(),deadline:deadline)
    }

    /// Reserve synchronously before any await/network operation. A rejected
    /// callback cannot consume or refund a pending owner's budget.
    func reserve(plan:MacDeclaredPlaybackPlan,receipt:SharedAudioAttemptReceipt,source:String,
                 preferredVideoHost:String?,ownerCurrent:Bool,editingSeek:Bool,allowFresh:Bool=true)->Ticket? {
        guard isCurrent(plan:plan,ownerCurrent:ownerCurrent),outstanding==nil,deferredReconnect==nil,!editingSeek else{return nil}
        let hasCurrentReceipt=receipt.isValid && receipt.matchesDeclaredStream(plan.variant.audioStream)
        let confirmed=hasCurrentReceipt && receipt.authorizesCompatibleAudio(for:plan.variant.audioStream)
        let secondProbeOnly=hasCurrentReceipt && receipt.authorizesSecondCompatibleAudio(for:plan.variant.audioStream)
        let currentFailures=hasCurrentReceipt ? receipt.exactFailedURLs:[]
        failedURLs.formUnion(MacAudioRefreshFailureEvidence.eligibleFailures(currentFailures,declared:plan.audioCandidates))
        let cdn=plan.networkSelection
        let exact=MacRenditionKey(plan.variant)
        let eligible=allowFresh && !declaredRefreshUsed && MacAudioRefreshRecoveryBudget.allows(attempts:refreshAttempts,isLoading:false,
            current:catalog.isCurrentSelection(plan),automatic:cdn.permits(.current()),
            networkUnavailable:NetworkPathSnapshot.shared.networkUnavailable==true,
            hasExactRepresentation:exact != nil && plan.manualManifest != nil)
        let decision=MacMPVRecoveryPolicy.recoveryDecision(message:DASHAudioRecovery.exhausted,
            reason:MacMPVRecoveryPolicy.externalAudioExhaustedReason(),failedVariantID:plan.variant.id,
            selectedVariantID:plan.variant.id,hasFallbackVariant:false,playURLIsLoading:false,
            recoveryAttemptCount:refreshAttempts,maxRecoveryReloadAttempts:1,
            isPlaybackInvalidatedForNavigation:false,hasPendingNavigationInterruption:false,
            canRequestBoundedPlayURLRefresh:eligible,coordinator:&coordinator)
        guard decision.shouldHandleFailure else{return nil}
        let action:Action
        if decision.action == .exhausted,confirmed,
           (!plan.usesAudioCompatibilityFallback || plan.audioContinuitySettings != nil || secondProbeOnly),
           MacAudioCompatibilityRecoveryBudget.allows(freshAttempts:refreshAttempts,
                compatibilityAttempts:compatibilityHistory.attempts,current:catalog.isCurrentSelection(plan),
                automatic:cdn.permits(.current()),networkUnavailable:NetworkPathSnapshot.shared.networkUnavailable==true,
                runnable:plan.audioCandidates,attemptedFailures:failedURLs,knownFailed:plan.knownFailedAudioCandidates,
                secondProbeOnlyExhaustion:secondProbeOnly),
           let failed=plan.variant.audioStream,compatibilityHistory.mayConsider(failed:failed,receipt:receipt),
           let next=catalog.compatibilityAudioRecoveryPlan(movie:movie,cid:cid,original:plan,
                excludedAudioURLs:failedURLs.union(compatibilityHistory.failedURLs),cdnConfiguration:cdn,
                excludedSpecs:compatibilityHistory.visitedSpecs,allowSecond:compatibilityHistory.attempts==1,
                preferredAudioVideoHost:preferredVideoHost),let replacement=next.variant.audioStream,
           catalog.isCurrentSelection(next),compatibilityHistory.commit(failed:failed,replacement:replacement,receipt:receipt){
            action = .compatible(next)
        }else if decision.action == .reloadPlayURL {
            refreshHadGenuineExhaustion=confirmed
            if let stream=plan.variant.audioStream,receipt.admittedURLs==Set(plan.audioCandidates){
                compatibilityHistory.noteInitialRefreshExhaustion(failed:stream,receipt:receipt,
                    origin:plan.manualManifest?.data.audioRecoveryLaneOrigin)
            }
            refreshAttempts+=1
            action = .refresh(confirmed:confirmed)
        }else if decision.action == .exhausted,secondProbeOnly,refreshHadGenuineExhaustion,refreshAttempts==1,!movie.isPGC,
           let failed=plan.variant.audioStream,let manifest=plan.manualManifest,
           receipt.admittedURLs==Set(plan.audioCandidates),
           let origin=MPVExhaustedAudioLaneRecovery.OriginScope(bvid:movie.bvid,cid:cid,
                accountMID:plan.accountMID,credentialVersion:plan.credentialVersion,networkGeneration:plan.scope.networkGeneration,
                configured:plan.streamSource,authenticated:catalog.snapshot().isLoggedIn),
           let alternate=compatibilityHistory.reserveAlternateLane(failed:failed,receipt:receipt,originScope:origin,
                freshOrigin:manifest.data.audioRecoveryLaneOrigin,advertised:manifest.data.dash?.audio ?? [],
                excludeBiliMCDN:plan.networkSelection.excludeBiliMCDN){
            action = .alternate(alternate)
        }else{return nil}
        let token=UUID();outstanding=token
        return .init(id:token,plan:plan,receipt:receipt,action:action,source:source,cdn:cdn,videoHost:preferredVideoHost)
    }

    /// A confirmed system offline path plus an actual native terminal
    /// transient failure can park precisely one owner. No URL request or
    /// refresh-budget spend until known online. Unknown/HTTP auth/risk/codecs
    /// never enter this path.
    nonisolated static func permitsDeferredReconnect(reason:HLSBridgeFailureReason,offline:Bool,actualNativeTerminal:Bool)->Bool {
        guard offline,actualNativeTerminal,reason.statusCode==nil else{return false}
        switch reason.category {
        case .network,.timeout,.terminalStall:return true
        default:return false
        }
    }
    func ownsReconnectPresentation(plan:MacDeclaredPlaybackPlan,ownerCurrent:Bool)->Bool {
        !retired && ownerCurrent && plan.manualManifest?.bvid==movie.bvid && plan.manualManifest?.cid==cid
            && catalog.permitsReconnect(plan,identity:reconnectIdentity)
    }
    func deferTerminalReconnect(plan:MacDeclaredPlaybackPlan,reason:HLSBridgeFailureReason,position:Double,
        wantsPlayback:Bool,ownerCurrent:Bool,actualNativeTerminal:Bool)->DeferredReconnect? {
        guard Self.permitsDeferredReconnect(reason:reason,offline:reconnectNetworkUnavailable()==true,
            actualNativeTerminal:actualNativeTerminal),position.isFinite,position>=0,
            ownsReconnectPresentation(plan:plan,ownerCurrent:ownerCurrent),outstanding==nil,!declaredRefreshUsed,refreshAttempts==0,
            MacRenditionKey(plan.variant) != nil || SharedReferenceDASHPreparation.isSingleProgressive(plan) else{return nil}
        if let stored=deferredReconnect {
            return MacEarlyAudioRefreshOwnership.matchesPlanIdentity(stored.plan,plan,compatibility:plan.usesAudioCompatibilityFallback) ? stored:nil
        }
        let ticket=DeferredReconnect(id:UUID(),plan:plan,position:position,wantsPlayback:wantsPlayback,reason:reason)
        deferredReconnect=ticket;return ticket
    }
    func cancelDeferredReconnect(_ id:UUID) {
        if deferredReconnect?.id==id {deferredReconnect=nil}
        if consumedReconnect==id {consumedReconnect=nil;if outstanding==id{outstanding=nil}}
        if completedReconnect?.id==id{completedReconnect=nil}
    }
    func retargetDeferredReconnect(_ ticket:DeferredReconnect,position:Double,wantsPlayback:Bool,ownerCurrent:Bool)->DeferredReconnect? {
        guard deferredReconnect?.id==ticket.id,position.isFinite,position>=0,
              ownsReconnectPresentation(plan:ticket.plan,ownerCurrent:ownerCurrent) else{return nil}
        let updated=DeferredReconnect(id:ticket.id,plan:ticket.plan,position:position,wantsPlayback:wantsPlayback,reason:ticket.reason)
        deferredReconnect=updated;return updated
    }
    func takeDeferredReconnect(_ ticket:DeferredReconnect,ownerCurrent:Bool)->Bool {
        guard deferredReconnect?.id==ticket.id,reconnectNetworkUnavailable()==false,
              ownsReconnectPresentation(plan:ticket.plan,ownerCurrent:ownerCurrent),!declaredRefreshUsed,refreshAttempts==0,outstanding==nil else{return false}
        deferredReconnect=nil;consumedReconnect=ticket.id;declaredRefreshUsed=true;outstanding=ticket.id
        return true
    }
    func resolveDeferredReconnect(_ ticket:DeferredReconnect,ownerCurrent:@escaping @MainActor @Sendable ()->Bool) async throws -> Resolution {
        defer{if consumedReconnect==ticket.id{consumedReconnect=nil;if outstanding==ticket.id{outstanding=nil}}}
        guard consumedReconnect==ticket.id,outstanding==ticket.id,reconnectNetworkUnavailable()==false,
              ownsReconnectPresentation(plan:ticket.plan,ownerCurrent:ownerCurrent()) else{throw CatalogError.changedScope}
        // Cancelled exact ticket must fence every real WBI/UGC fallback, not
        // merely the final returned result. An external UI owner may remain
        // current after this particular reconnect attempt was cancelled.
        let requestCurrent:@MainActor @Sendable ()->Bool={[self] in
            consumedReconnect==ticket.id && outstanding==ticket.id && !retired && reconnectNetworkUnavailable()==false
                && ownerCurrent() && ownsReconnectPresentation(plan:ticket.plan,ownerCurrent:true)
        }
        let next=try await catalog.freshDeclaredRecoveryPlan(movie:movie,cid:cid,original:ticket.plan,
            reconnectIdentity:reconnectIdentity,ownerIsCurrent:requestCurrent)
        try Task.checkCancellation()
        guard consumedReconnect==ticket.id,outstanding==ticket.id,reconnectNetworkUnavailable()==false,
              ownsReconnectPresentation(plan:ticket.plan,ownerCurrent:ownerCurrent()),catalog.isCurrentSelection(next),
              next.manualManifest?.bvid==movie.bvid,next.manualManifest?.cid==cid else{throw CatalogError.changedScope}
        completedReconnect=(ticket.id,next)
        return .init(plan:next,retainedVideo:nil,action:"deferredTerminalReconnect")
    }
    func consumeReconnectResult(_ ticket:DeferredReconnect,plan:MacDeclaredPlaybackPlan,ownerCurrent:Bool)->Bool {
        guard let completed=completedReconnect,completed.id==ticket.id,reconnectNetworkUnavailable()==false,
              ownsReconnectPresentation(plan:ticket.plan,ownerCurrent:ownerCurrent),catalog.isCurrentSelection(plan),
              MacEarlyAudioRefreshOwnership.matchesPlanIdentity(completed.plan,plan,compatibility:plan.usesAudioCompatibilityFallback),
              completed.plan.manualManifest?.expiresAt==plan.manualManifest?.expiresAt,
              plan.manualManifest.map({PlayURLMediaExpiration.isReusable(expirationDate:$0.expiresAt)})==true else{return false}
        completedReconnect=nil;return true
    }


    enum DeclaredRefreshTrigger {
        case expiredSignedManifest
        case terminal(HLSBridgeFailureReason)
    }
    struct DeclaredRefreshTicket {
        let id:UUID
        let plan:MacDeclaredPlaybackPlan
        let trigger:DeclaredRefreshTrigger
    }
    /// An AV/HLS/native transport failure is not audio-exhaustion evidence.
    /// Both physical engines spend the same one fresh PlayURL slot; any prior
    /// exact audio refresh has already consumed it. No compatibility budget or
    /// candidate-failure memory is fabricated by this path.
    func reserveDeclaredRefresh(plan:MacDeclaredPlaybackPlan,trigger:DeclaredRefreshTrigger,
        ownerCurrent:Bool,actualNativeTerminal:Bool,allowFresh:Bool=true)->DeclaredRefreshTicket? {
        guard allowFresh,isCurrent(plan:plan,ownerCurrent:ownerCurrent),outstanding==nil,deferredReconnect==nil,!declaredRefreshUsed,
              refreshAttempts==0,NetworkPathSnapshot.shared.networkUnavailable != true,
              let manifest=plan.manualManifest,
              MacRenditionKey(plan.variant) != nil || SharedReferenceDASHPreparation.isSingleProgressive(plan) else{return nil}
        switch trigger {
        case .expiredSignedManifest:
            guard !PlayURLMediaExpiration.isReusable(expirationDate:manifest.expiresAt) else{return nil}
        case .terminal(let reason):
            guard actualNativeTerminal else{return nil}
            switch reason.category {
            case .urlExpired,.rangeUnsupported,.serverUnavailable,.timeout,.network,.invalidResponse,.terminalStall,.openFailureUnknownTrack:
                break
            default:return nil
            }
        }
        declaredRefreshUsed=true
        let token=UUID();outstanding=token
        return .init(id:token,plan:plan,trigger:trigger)
    }
    func abandonDeclaredRefresh(_ ticket:DeclaredRefreshTicket) {
        if outstanding==ticket.id {outstanding=nil}
    }
    func resolveDeclaredRefresh(_ ticket:DeclaredRefreshTicket,ownerCurrent:@escaping @MainActor @Sendable ()->Bool) async throws -> Resolution {
        // A cancellation before the consumer enters can still leave the
        // exact reserved ticket outstanding. Retire only that token; its
        // one fresh-request slot remains spent.
        defer{if outstanding==ticket.id{outstanding=nil}}
        guard outstanding==ticket.id,isCurrent(plan:ticket.plan,ownerCurrent:ownerCurrent()) else{throw CatalogError.changedScope}
        let next=try await catalog.freshDeclaredRecoveryPlan(movie:movie,cid:cid,original:ticket.plan,ownerIsCurrent:ownerCurrent)
        try Task.checkCancellation()
        guard outstanding==ticket.id,isCurrent(plan:ticket.plan,ownerCurrent:ownerCurrent()),catalog.isCurrentSelection(next),
              next.manualManifest?.bvid==movie.bvid,next.manualManifest?.cid==cid,
              next.manualManifest.map({PlayURLMediaExpiration.isReusable(expirationDate:$0.expiresAt)})==true else{throw CatalogError.changedScope}
        return .init(plan:next,retainedVideo:nil,action:"refreshExactDeclaration")
    }

    struct VideoRetry {
        let plan:MacDeclaredPlaybackPlan
        let action:String
        let attemptedURL:URL
    }
    func reserveVideoRetry(plan:MacDeclaredPlaybackPlan,reason:HLSBridgeFailureReason,
        currentAttempt:MPVDirectVideoOpenReceipt.Attempt?,actualDeclaredURL:URL?,actualDirect:Bool,
        existingExcluded:Set<URL>,hasPresented:Bool,ownerCurrent:Bool)->VideoRetry? {
        guard isCurrent(plan:plan,ownerCurrent:ownerCurrent),outstanding==nil,videoRecoveryAttempts<1 else{return nil}
        let decision=MacMPVRecoveryPolicy.recoveryDecision(message:reason.playbackMessage,reason:reason,
            failedVariantID:plan.variant.id,selectedVariantID:plan.variant.id,hasFallbackVariant:false,playURLIsLoading:false,
            recoveryAttemptCount:videoRecoveryAttempts,maxRecoveryReloadAttempts:1,isPlaybackInvalidatedForNavigation:false,
            hasPendingNavigationInterruption:false,canRequestBoundedPlayURLRefresh:false,coordinator:&coordinator)
        let provenDirect=reason.directVideoOpenReceipt.flatMap { receipt->URL? in
            guard actualDirect,receipt.attempt==currentAttempt,receipt.exactURL==actualDeclaredURL else{return nil}
            return receipt.exactURL
        }
        guard decision.shouldMarkFailedVariant,let failed=provenDirect ?? actualDeclaredURL ?? plan.variant.videoURL,
              plan.videoCandidates.contains(failed) else{return nil}
        let account=(plan.accountMID.map(String.init) ?? "guest")+"|"+String(plan.credentialVersion)
        let key=SameRepresentationRouteRetryBudget.Key(videoID:movie.bvid,cid:cid,accountScope:account,networkGeneration:plan.scope.networkGeneration)
        guard VideoDetailPlaybackRecoveryCoordinator.allowsSameRepresentationRouteRetry(reason:reason,
            hasAttemptedBefore:videoRetryBudget.hasSpent(for:key),usesAutomaticCDNSelection:plan.networkSelection.isAutomatic,
            isVideoMode:true,isOffline:false,isLiveStream:false,isMPVEngine:true,hasPresentedPlayback:hasPresented) else{return nil}
        let memoryKey=MPVChainFailedVideoURLMemory.Key.make(bvid:movie.bvid,cid:cid,videoStream:plan.variant.videoStream,
            accountScope:account,networkGeneration:plan.scope.networkGeneration)
        failedVideoMemory.validate(against:memoryKey)
        failedVideoMemory.record([failed],for:memoryKey)
        let excluded=existingExcluded.union(failedVideoMemory.urls(for:memoryKey))
        if let alternate=MacMPVRecoveryPolicy.selectSameRepresentationAlternate(for:plan.variant,
            confirmedFailedDirectURL:provenDirect,usesAutomaticCDNSelection:plan.networkSelection.isAutomatic,
            excludedURLs:excluded,excludeBiliMCDN:plan.networkSelection.excludeBiliMCDN,
            healthSummary:{host in PlaybackCDNRouteHealthStore.shared.summary(host:host,scope:plan.scope)}),
            let next=plan.replacingRecoveryVideoRoute(alternate) {
            videoRetryBudget.markSpent(for:key);videoRecoveryAttempts+=1
            return .init(plan:next,action:"sameRepRouteRetry",attemptedURL:failed)
        }
        if !hasPresented,plan.networkSelection.isAutomatic,
           let next=plan.sameQualityCleanRedirectAlternative(excludingFailedURLs:excluded.union([failed])),
           catalog.isCurrentSelection(next),let url=next.videoCandidates.first,BiliDeclaredMediaPolicy.acceptsRelay(url) {
            videoRecoveryAttempts+=1
            return .init(plan:next,action:"sameQualityCodecFallback",attemptedURL:failed)
        }
        return nil
    }

    /// A retained listener is only for a compatible same signed video. A fresh
    /// URL or alternate API lane always starts a new video declaration.
    func resolve(_ ticket:Ticket,relay:MPVStableVideoRangeRelay?,nativeOwner:SharedAudioRecoveryVideoRetention.Owner?,
                 currentRound:Int,prefetched:MacEarlyAudioFreshResult?=nil,
                 ownerCurrent:@escaping @MainActor @Sendable()->Bool) async throws ->Resolution {
        guard outstanding==ticket.id,isCurrent(plan:ticket.plan,ownerCurrent:ownerCurrent()) else{throw CatalogError.changedScope}
        defer{if outstanding==ticket.id{outstanding=nil}}
        let next:MacDeclaredPlaybackPlan
        let label:String
        var retention:SharedAudioRecoveryVideoRetention.Receipt?
        switch ticket.action {
        case .refresh(let confirmed):
            label="refreshExactRendition"
            var refreshed=try await catalog.freshAudioRecoveryPlan(movie:movie,cid:cid,original:ticket.plan,
                excludedAudioURLs:failedURLs,cdnConfiguration:ticket.cdn,entryIntent:.recovery,
                audioHasConfirmedExhaustion:confirmed,prefetched:prefetched,preferredAudioVideoHost:ticket.videoHost,
                ownerIsCurrent:ownerCurrent)
            try Task.checkCancellation()
            guard outstanding==ticket.id,isCurrent(plan:ticket.plan,ownerCurrent:ownerCurrent()),
                  catalog.isCurrentSelection(refreshed) else{throw CatalogError.changedScope}
            if ticket.source=="earlyConfirmed302",ticket.videoHost==nil,refreshed.redirectTrapContext==nil,
               let prior=ticket.plan.redirectTrapContext,let data=refreshed.manualManifest?.data {
                var carried=MacRedirectTrapContext(data:data,codec:prior.codec,isCellularNetwork:prior.isCellularNetwork,probeEvidence:prior.probeEvidence)
                carried.consumedAlternates=prior.consumedAlternates;refreshed.redirectTrapContext=carried
            }
            if refreshed.usesAudioCompatibilityFallback,let old=ticket.plan.variant.audioStream,
               let new=refreshed.variant.audioStream,!MPVAudioCompatibilityPolicy.sameSpec(old,new) {
                guard compatibilityHistory.commit(failed:old,replacement:new,receipt:ticket.receipt) else{throw CatalogError.unsupported}
            }
            next=refreshed
        case .compatible(let prepared):
            label="compatibleAudio"
            next=prepared
            if ticket.source=="precheck",let relay,let owner=nativeOwner,
               let previous=MacPreNativeVideoRetentionPolicy.audioRound(ticket.plan,bvid:movie.bvid,cid:cid),
               let upcoming=MacPreNativeVideoRetentionPolicy.audioRound(next,bvid:movie.bvid,cid:cid),
               SharedAudioRecoveryVideoRetention.mayRetain(previous:previous,next:upcoming,exhausted:ticket.receipt,
                    owner:owner,currentRound:currentRound,ownerCurrent:ownerCurrent()) {
                retention=SharedAudioRecoveryVideoRetention.issue(previous:previous,next:upcoming,exhausted:ticket.receipt,
                    owner:owner,currentRound:currentRound,ownerCurrent:ownerCurrent(),
                    verifiedRelayURL:relay.preNativeRetainedPlaybackURL(networkGeneration:ticket.plan.scope.networkGeneration))
            }
        case .alternate(let reservation):
            label="alternateExhaustedLane"
            next=try await catalog.alternateExhaustedAudioPlan(movie:movie,cid:cid,original:ticket.plan,
                reservation:reservation,cdnConfiguration:ticket.cdn,preferredAudioVideoHost:ticket.videoHost,ownerIsCurrent:ownerCurrent)
        }
        try Task.checkCancellation()
        guard outstanding==ticket.id,isCurrent(plan:ticket.plan,ownerCurrent:ownerCurrent()),
              catalog.isCurrentSelection(next),next.manualManifest?.bvid==movie.bvid,next.manualManifest?.cid==cid,
              next.manualManifest.map({PlayURLMediaExpiration.isReusable(expirationDate:$0.expiresAt)})==true,
              MacRenditionKey(next.variant)==MacRenditionKey(ticket.plan.variant),!next.videoCandidates.isEmpty else{throw CatalogError.changedScope}
        return .init(plan:next,retainedVideo:retention,action:label)
    }
}
