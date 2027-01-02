import Foundation
import os
import QuartzCore

// Mac reference transport and cold startup authority. The exact same physical source is compiled by both targets.
/// Diagnostic parity with actual native surface admission. A reused host with
/// valid geometry is not ready until the early confirmed-demand media owner
/// has been bound by the real SwiftUI view callback.
nonisolated enum MacStartupSurfaceAdmissionState:String {
    case awaitingEarlyAdmissionOwner,missingHost,detached,invalidGeometry,ready
    static func resolve(mediaOwner:UUID,earlyOwner:UUID?,attachedOwner:UUID?,
        hasHost:Bool,attached:Bool,validGeometry:Bool)->Self {
        if earlyOwner==mediaOwner,attachedOwner != mediaOwner{return .awaitingEarlyAdmissionOwner}
        guard hasHost else{return .missingHost}
        guard attached else{return .detached}
        return validGeometry ? .ready:.invalidGeometry
    }
}

/// Production admits only the exact observed cold foreground WBI response
/// and a ready reservation. The pending-tail ablation remains Debug-only.
nonisolated enum MacReadyAudioHandoffPolicy {
    typealias ColdDemandDisposition = SharedForegroundStartupAdmission.Disposition
    /// Replaces the previous bare tap UUID: the same initial media owner
    /// must still own precisely the entry and authoritative part at launch.
    struct ColdCapability:Equatable,Sendable {
        let tapID:UUID
        let entry:PlaybackLoadEntryIntent
        let bvid:String
        let cid:Int
        func matches(tap:StartupTapIntent,entry currentEntry:PlaybackLoadEntryIntent?,bvid:String,cid:Int,
            requestedCID:Int?,now:Double)->Bool {
            tapID==tap.id && currentEntry==entry && self.bvid==bvid && self.cid==cid &&
                tap.matches(bvid:bvid,cid:cid,now:now) &&
                MacReadyAudioHandoffPolicy.allowsEntry(entry:entry,tap:tap,cid:cid,requestedCID:requestedCID,
                    consumedSearchReceipt:true)
        }
    }
    static func allowsEntry(entry:PlaybackLoadEntryIntent,tap:StartupTapIntent,cid:Int,
        requestedCID:Int?,consumedSearchReceipt:Bool)->Bool {
        guard !tap.measurementOnly else{return false}
        if entry == .newOpen{return true}
        // Explicit CID Search/link is classified as manualPage to preserve
        // history semantics. Only its actual one-shot authoritative /view
        // receipt permits this capability; in-player part controls do not.
        return entry == .manualPage && consumedSearchReceipt && cid>0 &&
            requestedCID==cid && tap.cid==cid &&
            (tap.source=="macSearchSubmission" || tap.source=="macLink")
    }
    static func coldDemandDisposition(entry:PlaybackLoadEntryIntent,cache:String,source:StartupPlayURLRequestSource,
        response:MacStartupResponseOrigin,completedAt:Double,tap:StartupTapIntent,bvid:String,cid:Int,
        requestedCID:Int?=nil,consumedSearchReceipt:Bool=false)->ColdDemandDisposition {
        SharedForegroundStartupAdmission.disposition(
            entryAllowed: allowsEntry(entry:entry,tap:tap,cid:cid,requestedCID:requestedCID,
                consumedSearchReceipt:consumedSearchReceipt), cacheMiss: cache == "miss",
            foreground: source == .foreground, responseIsWBI: response == .wbi,
            identityMatches: cid > 0 && tap.matches(bvid:bvid,cid:cid,now:completedAt))
    }
    static func permitsReservation(ready:Bool,pending:Bool,production:Bool)->Bool {
        ready || (!production && pending)
    }
    static func permitsPinnedVideo(_ pinned:URL?,first:URL?,now:Date=Date())->Bool {
        guard let pinned,let first,pinned.absoluteString==first.absoluteString else{return false}
        return !pinned.isPCDNOrMCDNURL && MPVVideoOpenRangeHandoff.signedURLHasReusableExpiry(pinned,now:now)
    }
    static func permitsPinnedVideo(_ pinned:URL?,in approvedCandidates:[URL],now:Date=Date())->Bool {
        guard let pinned,approvedCandidates.contains(where:{$0.absoluteString==pinned.absoluteString}) else{return false}
        return !pinned.isPCDNOrMCDNURL && MPVVideoOpenRangeHandoff.signedURLHasReusableExpiry(pinned,now:now)
    }
    /// Permits publishing/consuming single-open audio proof either when the relay pinned a local
    /// video anchor OR when video fell back to an approved non-file direct candidate while the
    /// loopback relay stays alive solely for `serveExperimentalAudio`.
    static func permitsVideoForAudioRelay(videoURL:URL,relay:MPVStableVideoRangeRelay,
        in approvedCandidates:[URL],now:Date=Date())->Bool {
        if let pinned=relay.pinnedDeclaredVideoURL(for:videoURL) {
            return permitsPinnedVideo(pinned,in:approvedCandidates,now:now)
        }
        guard !videoURL.isFileURL,
              relay.isAliveForAudioOnly,
              approvedCandidates.contains(where:{$0.absoluteString==videoURL.absoluteString}),
              !videoURL.isPCDNOrMCDNURL,
              BiliDeclaredMediaPolicy.acceptsRelay(videoURL),
              MPVVideoOpenRangeHandoff.signedURLHasReusableExpiry(videoURL,now:now)
        else{return false}
        return true
    }
    /// Permits retiring or rebuilding an accepted/in-flight experimental audio relay binding
    /// (and validating raw-fallback authorization after `discardExperimentalAudioRoute`)
    /// either for a pinned loopback video URL OR an approved direct video URL paired with an
    /// open relay that held an audio reservation (`!isClosed && audioPreparationSpent`).
    static func permitsVideoForAudioRelayRetirement(videoURL:URL,relay:MPVStableVideoRangeRelay,
        approvedCandidates:[URL]?=nil,now:Date=Date())->Bool {
        if relay.authorizesLocalPlaybackURL(videoURL) { return true }
        let candidates = approvedCandidates ?? relay.scope.approvedURLs
        if let pinned = relay.pinnedDeclaredVideoURL(for:videoURL) {
            return permitsPinnedVideo(pinned,in:candidates,now:now)
        }
        guard !videoURL.isFileURL,
              relay.isAliveForAudioOnlyRetirement,
              candidates.contains(where:{$0.absoluteString==videoURL.absoluteString}),
              !videoURL.isPCDNOrMCDNURL,
              BiliDeclaredMediaPolicy.acceptsRelay(videoURL),
              MPVVideoOpenRangeHandoff.signedURLHasReusableExpiry(videoURL,now:now)
        else{return false}
        return true
    }
    static func permitsOpenForegroundReservation(surface:MacStartupSurfaceAdmissionState,
        appActive:Bool,keyWindow:Bool,windowVisible:Bool,viewVisible:Bool,retirementObserved:Bool)->Bool {
        surface == .ready && appActive && keyWindow && windowVisible && viewVisible && retirementObserved
    }
    /// An actual confirmed foreground demand may reserve its *existing*
    /// initializer while the first native surface is mounting. Only actual
    /// visible presentation may promote that reservation to native consumption.
    static func permitsReferenceOpenPreflight(confirmed:Bool,ownerCurrent:Bool,appActive:Bool,wantsPlayback:Bool)->Bool {
        confirmed && ownerCurrent && appActive && wantsPlayback
    }
    /// Validate all actual native candidates, plus any still-eligible receipt
    /// candidate the existing BackupProbeLease can promote. Never infer from
    /// one chosen URL or use a normalized authority as signed identity.
    static func permitsOpenRawCandidates(submitted:[URL],receipt:SharedAudioAttemptReceipt,
        stream:DASHStream?,selection:SharedDeclaredPlaybackNetworkSelection,
        manifestExpiry:Date,now:Date=Date())->Bool {
        guard !submitted.isEmpty,receipt.isValid,receipt.matchesDeclaredStream(stream),
              selection.excludeBiliMCDN,PlayURLMediaExpiration.isReusable(expirationDate:manifestExpiry,now:now),
              let stream else{return false}
        let declared=Set([stream.baseURL]+(stream.backupURL ?? []))
        let eligible=receipt.admittedURLs.subtracting(receipt.exactFailedURLs)
        let eligibleLiterals=Set(eligible.map(\.absoluteString))
        guard submitted.allSatisfy({eligibleLiterals.contains($0.absoluteString)}) else{return false}
        return (submitted+Array(eligible)).allSatisfy { url in
            declared.contains(url.absoluteString) && !url.isPCDNOrMCDNURL &&
                BiliDeclaredMediaPolicy.acceptsRelay(url) && selection.permitsDeclaredMediaURL(url) &&
                MPVVideoOpenRangeHandoff.signedURLHasReusableExpiry(url,now:now)
        }
    }
    // Monotonic per-offer UI retirement; queue reads no AppKit state. This
    // is a local-admission gate only, never the ongoing raw/accepted owner.
    nonisolated final class PendingForegroundAdmission:@unchecked Sendable {
        private enum Phase:Equatable {case awaitingPresentation,ready,retired}
        private let lock=NSLock()
        private var phase:Phase
        private var retirementObserver:NSObjectProtocol?
        let requiresPresentationReady:Bool
        init(requiresPresentationReady:Bool=false,retirementNotification:Notification.Name?=nil){
            self.requiresPresentationReady=requiresPresentationReady
            phase=requiresPresentationReady ? .awaitingPresentation:.ready
            if let retirementNotification {
                // The platform supplies its actual loss-of-foreground event.
                // Observe even if the first view has not attached yet.
                let observer=NotificationCenter.default.addObserver(forName:retirementNotification,object:nil,queue:nil){[weak self] _ in self?.retire()}
                let keep=lock.withLock{if phase == .retired{return false};retirementObserver=observer;return true}
                if !keep{NotificationCenter.default.removeObserver(observer)}
            }
        }
        deinit {retire()}
        func retire(){
            let observer=lock.withLock{()->NSObjectProtocol? in
                phase = .retired;let old=retirementObserver;retirementObserver=nil;return old
            }
            if let observer{NotificationCenter.default.removeObserver(observer)}
        }
        // Probe ownership is deliberately not native local attach authority.
        var isCurrent:Bool{lock.withLock{phase != .retired}}
        var permitsConsumption:Bool{lock.withLock{phase == .ready}}
        @discardableResult func confirmPresentation(eligible:Bool)->Bool {
            lock.withLock {
                guard phase != .retired else{return false}
                guard eligible else{phase = .retired;return false}
                phase = .ready;return true
            }
        }
    }
}

// Native adapter around the exact shared 1095 planner and classifier. Evidence writes
// are returned to the calling account/generation owner; no detached task changes health.
/// Held route proof, not another audio attempt or native player. Retain only
/// actual signed same-manifest evidence from the existing precheck slot.
nonisolated struct MacCompatibleHedgePreparation:Sendable {
    let mediaID:UUID
    let attempt:UUID
    let plan:MacDeclaredPlaybackPlan
    let proof:MPVAudioStartupPrecheck.CompatibleHedgeProof
    let diagnostics:MacAudioCandidateDiagnostics.Summary
    func makeResult()->MacAudioPrecheckResult? {
        guard proof.isFresh,plan.audioCandidates.contains(proof.url),
              plan.manualManifest.map({PlayURLMediaExpiration.isReusable(expirationDate:$0.expiresAt)})==true else{return nil}
        let fallback=plan.audioCandidates.filter{$0 != proof.url}
        var outcome=MPVAudioStartupPrecheck.Outcome(audioFiles:[proof.url.absoluteString],
            fallbackAudio:fallback.map(\.absoluteString),allConfirmedUnavailable:false,lastFailedAudioHost:nil,
            lastFailedStatusCode:nil,lastFailureReason:nil,elapsedMs:proof.elapsedMs,
            skippedDeadCount:plan.knownFailedAudioCandidates.count,probedCount:1)
        // The other routes have NOT been prechecked. They remain unconfirmed,
        // and only the existing native adapter can later settle them.
        outcome.unconfirmedProbeURLs=Set(fallback)
        return .init(outcome:outcome,transportFailures:[:],candidates:diagnostics,verifiedPlayableURLs:[proof.url],
            consumedCompatibleProof:proof,committedCompatiblePlan:plan)
    }
}
nonisolated struct MacAudioPrecheckResult:Sendable{
    let outcome:MPVAudioStartupPrecheck.Outcome
    let transportFailures:[String:String]
    let candidates:MacAudioCandidateDiagnostics.Summary
    let verifiedPlayableURLs:Set<URL>
    var exactDenied302URLs:Set<URL>=[]
    var compatiblePrepared:MacCompatibleHedgePreparation?=nil
    var consumedCompatibleProof:MPVAudioStartupPrecheck.CompatibleHedgeProof?=nil
    var committedCompatiblePlan:MacDeclaredPlaybackPlan?=nil
    var openAudioReservation:MPVStableVideoRangeRelay.OpenAudioReservation?=nil
    var openAudioProof:MPVVideoOpenRangeHandoff.AudioInitializationProof?=nil
    var workerDoneAt:CFTimeInterval=CACurrentMediaTime()
    var verifiedPrimary:URL? {
        guard let raw=outcome.deferredInitialPrimary ?? outcome.audioFiles.first,
              let url=URL(string:raw),verifiedPlayableURLs.contains(url) else{return nil}
        return url
    }
}
private nonisolated final class MacAudioPrecheckEvidence:@unchecked Sendable{
    private let lock=NSLock();private var failures=[String:String]()
    // ONE raw probe disposition map per precheck attempt, fed by the single probe callback.
    // Pending entries exist only for diagnostics; they never count as confirmed failures.
    private enum Observation{
        case pending,finished(MPVAudioStartupPrecheck.ProbeDisposition,MacAudioCandidateDiagnostics.ProbeDetail)
        var diagnosticState:MacAudioCandidateDiagnostics.ProbeState{
            switch self{case .pending:return .pendingAtSnapshot;case .finished(let disposition,_):return MacAudioCandidateDiagnostics.state(disposition)}
        }
    }
    private var observations=[URL:Observation]()
    private var deniedRedirects=[URL:Int]()
    func recordDeniedRedirect(_ url:URL,_ status:Int){lock.withLock{deniedRedirects[url]=status}}
    func deniedRedirectStatus(for url:URL)->Int?{lock.withLock{deniedRedirects[url]}}
    func begin(_ url:URL){lock.withLock{observations[url] = .pending}}
    func finish(_ url:URL,_ disposition:MPVAudioStartupPrecheck.ProbeDisposition,detail:MacAudioCandidateDiagnostics.ProbeDetail){lock.withLock{observations[url] = .finished(disposition,detail)}}
    func observed()->(states:[URL:MacAudioCandidateDiagnostics.ProbeState],details:[URL:MacAudioCandidateDiagnostics.ProbeDetail]){
        lock.withLock{
            let details=observations.compactMapValues{observation -> MacAudioCandidateDiagnostics.ProbeDetail? in
                if case .finished(_,let detail)=observation{return detail};return nil
            }
            return (observations.mapValues(\.diagnosticState),details)
        }
    }
    func record(_ host:String,_ reason:String){lock.withLock{failures[host]=reason}}
    func snapshot()->[String:String]{lock.withLock{failures}}
}
nonisolated enum MacAudioPrecheckAdapter{
    static func run(_ plan:MacDeclaredPlaybackPlan,mediaID:UUID,attempt:UUID,audioRound:Int,
        verifiedWinnerOrigin:HLSVerifiedStartupPrefix.MacWinnerOrigin?=nil,
        compatiblePlan:MacDeclaredPlaybackPlan?=nil,compatibleAuthorization:(@Sendable ()->Bool)?=nil,
        openAudio:(relay:MPVStableVideoRangeRelay,reservation:MPVStableVideoRangeRelay.OpenAudioReservation)?=nil,
        nativeAttempt:MPVDirectVideoOpenReceipt.Attempt?=nil,
        overlapsVideoLoad:Bool=false,
        debugConfigureSession:(@Sendable(URLSessionConfiguration)->Void)?=nil) async -> MacAudioPrecheckResult{
        let config=SharedPlaybackTransport.makeEphemeralConfig(maxConnections:3,serviceType:.responsiveData,requestTimeout:MPVAudioStartupPrecheck.budgetSeconds,resourceTimeout:MPVAudioStartupPrecheck.budgetSeconds)
        config.httpShouldSetCookies=false;config.httpCookieStorage=nil
        #if DEBUG
        debugConfigureSession?(config)
        #endif
        let evidence=MacAudioPrecheckEvidence()
        let session=URLSession(configuration:config,delegate:SharedMediaProbeRedirectFence(onRejectedRedirect:{url,status in
            evidence.recordDeniedRedirect(url,status)
        }),delegateQueue:nil)
        let headers=DASHAudioRecovery.mediaHeaders(SharedPlaybackTransport.playbackHeaders(referer:"https://www.bilibili.com/",cookieHeader:nil))
        let retainPrefix:Bool = {
            guard openAudio==nil,!MPVAudioStartupPrecheck.experimentalSingleOpenAudioEnabled,
                  audioRound==1,MPVAudioStartupPrecheck.experimentalOwnerBoundHandoffEnabled,
                  let origin=verifiedWinnerOrigin,let manifest=plan.manualManifest else{return false}
            return origin.mediaID==mediaID && origin.attempt==attempt &&
                origin.accountMID==plan.accountMID && origin.credentialVersion==plan.credentialVersion &&
                origin.network==plan.scope && origin.networkSelection==plan.networkSelection && origin.streamSource==plan.streamSource &&
                origin.bvid==manifest.bvid && origin.cid==manifest.cid && origin.reusableUntil==manifest.expiresAt &&
                origin.video==plan.variant.videoStream && origin.audio==plan.variant.audioStream
        }()
        let firstByteEvidence=plan.audioProbePrefixBytes>1 ? MPVAudioStartupPrecheck.FirstByteEvidence(retainsVerifiedPrefix:retainPrefix):nil
        let sameTrackBackupURLs = MPVAudioStartupPrecheck.sameTrackPrefixCandidates(
            selectedStream: plan.variant.audioStream, prefixBytes: plan.audioProbePrefixBytes)
        let hedge:MPVAudioStartupPrecheck.CompatibleHedge? = {
            guard openAudio==nil,MPVAudioStartupPrecheck.experimentalCompatibleHedgeEnabled,let compatiblePlan,
                  let authorization=compatibleAuthorization,compatiblePlan.audioProbePrefixBytes>1,
                  let url=compatiblePlan.audioCandidates.first,!plan.audioCandidates.contains(url),
                  authorization() else{return nil}
            return .init(url:url,verify:{
                guard !Task.isCancelled,authorization() else{return false}
                evidence.begin(url)
                let prefix=compatiblePlan.audioProbePrefixBytes,began=ContinuousClock.now
                let trace=SharedAudioProbeTransportTrace(requested:url,
                    rawDeclared:[compatiblePlan.variant.audioStream?.baseURL].compactMap{$0}+(compatiblePlan.variant.audioStream?.backupURL ?? [])){fields in
                    var row:[String:Any]=fields
                    row["event"]="audioCompatibleHedgeTransportV1";row["mediaGeneration"]=mediaID.uuidString
                    row["nativeAttemptID"]=attempt.uuidString;row["audioSpecID"]=compatiblePlan.variant.audioStream?.id ?? -1
                    MacPlaybackDiagLogger.write(row)
                }
                let delegate=SharedMediaProbeRedirectFence(onRejectedRedirect:{url,status in evidence.recordDeniedRedirect(url,status)},
                    transportTrace:trace)
                var request=MPVAudioStartupPrecheck.request(url:url,headers:headers,prefixBytes:prefix)
                request.httpShouldHandleCookies=false
                do {
                    let result=try await SharedBoundedPrefixProbe.read(request,limit:prefix,requireExactPrefix:true,
                        onVerifiedFirstByte:{trace.markStrictPrefixFirstByte()},taskDelegate:delegate,session:session)
                    let denied=evidence.deniedRedirectStatus(for:url)
                    let valid=denied==nil && result.response.statusCode==206 &&
                        result.response.url?.absoluteString==url.absoluteString && result.count==prefix
                    trace.result(status:result.response.statusCode,bytes:result.count,error:nil,strictExactPrefixComplete:valid)
                    guard valid,!Task.isCancelled,authorization() else{return false}
                    let elapsed=ContinuousClock.now-began
                    let detail=MacAudioCandidateDiagnostics.ProbeDetail.response(result.response,requestedURL:url,
                        bytes:result.count,prefix:prefix,elapsedMs:Double(elapsed.components.seconds)*1000 + Double(elapsed.components.attoseconds)/1e15,confirmedRedirectStatus:nil)
                    evidence.finish(url,.playable,detail:detail)
                    return true
                 }catch{trace.result(status:nil,bytes:nil,error:error);return false}
            },onReady:{proof in
                MacPlaybackDiagLogger.write(["event":"audioCompatibleHedgeVerified","mediaGeneration":mediaID.uuidString,
                    "nativeAttemptID":attempt.uuidString,"probeElapsedMs":proof.elapsedMs])
            })
        }()
        let capturedScope = plan.scope
        let roundBudget=MPVAudioStartupPrecheck.InitialRoundBudget(hasOpenReservation:openAudio != nil,
            isInitialRound:audioRound==1,allowsAggressiveBudget:true,overlapsVideoLoad:overlapsVideoLoad)
        let diagnosticOwner:SharedAudioTerminalEvidence.ProbePlan.Owner
        switch nativeAttempt {
        case .mobile(let generation)?:diagnosticOwner = .mobile(generation)
        case .desktop(let id)?:diagnosticOwner = .desktop(id)
        case nil:diagnosticOwner = .desktop(attempt)
        }
        let diagnosticProbePlan=SharedAudioTerminalEvidence.ProbePlan(owner:diagnosticOwner,
            admitted:Set(plan.audioCandidates),networkEpoch:capturedScope.networkGeneration)
        let primaryAudioHedgeDelayNs: UInt64 = {
            guard plan.audioCandidates.count >= 2 else { return 0 }
            let primaryHealth = PlaybackCDNRouteHealthStore.shared.summary(
                host: plan.audioCandidates[0].host,
                scope: capturedScope)
            return MPVAudioStartupPrecheck.HedgeSchedulePolicy.hedgeDelayNanoseconds(
                primaryURL: plan.audioCandidates[0],
                secondaryURL: plan.audioCandidates[1],
                primaryHealth: primaryHealth)
        }()
        var outcome=await MPVAudioStartupPrecheck.run(runnableURLs:plan.audioCandidates,knownFailedURLs:plan.knownFailedAudioCandidates,initialRoundBudget:openAudio != nil ? roundBudget:nil,firstByteEvidence:firstByteEvidence,sameTrackBackupURLs:sameTrackBackupURLs,ownedSession:session,scopeValidator:{capturedScope.isCurrent() && plan.networkSelection == .current()},excludeBiliMCDN:plan.networkSelection.excludeBiliMCDN,
            verifiedWinnerOrigin:retainPrefix ? verifiedWinnerOrigin:nil,compatibleHedge:hedge,
            preferDeferredPrimaryForOpenAudio:openAudio != nil,primaryHedgeDelayNanoseconds:primaryAudioHedgeDelayNs,probe:{url in
            evidence.begin(url)
            let rawDeclared=[plan.variant.audioStream?.baseURL].compactMap{$0}+(plan.variant.audioStream?.backupURL ?? [])
            let index=plan.audioCandidates.firstIndex(of:url) ?? -1
            if let openAudio,let observation=await openAudio.relay.runOpenAudioCandidate(
                openAudio.reservation,source:url,requiredBytes:plan.audioProbePrefixBytes,deadlineAt:roundBudget.deadlineAt) {
                let detail=MacAudioCandidateDiagnostics.ProbeDetail.openInitialization(
                    elapsedMs:observation.elapsedMs,status:observation.status,bytes:observation.bytes,phase:observation.phase,
                    headerMs:observation.headerValidatedMs,initializerMs:observation.initializerVerifiedMs)
                evidence.finish(url,observation.disposition,detail:detail)
                var row:[String:Any]=[
                    "event":"audioOpenCandidateV1",
                    "bvid":plan.manualManifest?.bvid ?? "local",
                    "mediaGeneration":mediaID.uuidString,
                    "nativeAttemptID":attempt.uuidString,
                    "audioRound":audioRound,
                    "candidateIndex":index,
                    "phase":observation.phase,
                    "elapsedMs":Int(observation.elapsedMs.rounded()),
                    "disposition":MacAudioCandidateDiagnostics.state(observation.disposition).rawValue
                ]
                if let status=observation.status{row["status"]=status}
                if let bytes=observation.bytes{row["bytes"]=bytes}
                if let headerMs=observation.headerValidatedMs{row["headerMs"]=headerMs}
                if let initializerMs=observation.initializerVerifiedMs{row["initializerMs"]=initializerMs}
                for (key,value) in diagnosticProbePlan.fields(for:url){row[key]=value}
                MacPlaybackDiagLogger.write(row)
                return observation.disposition
            }
            let trace=SharedAudioProbeTransportTrace(requested:url,rawDeclared:rawDeclared){[traceBVID=plan.manualManifest?.bvid ?? "local"] fields in
                var row:[String:Any]=fields
                row["event"]="audioProbeTransportV1";row["bvid"]=traceBVID;row["mediaGeneration"]=mediaID.uuidString
                row["nativeAttemptID"]=attempt.uuidString;row["audioRound"]=audioRound;row["candidateIndex"]=index
                for (key,value) in diagnosticProbePlan.fields(for:url){row[key]=value}
                MacPlaybackDiagLogger.write(row)
            }
            // A per-task instance of the SAME fence associates late metrics with
            // this exact probe even while other session tasks run concurrently.
            let delegate=SharedMediaProbeRedirectFence(onRejectedRedirect:{url,status in
                evidence.recordDeniedRedirect(url,status)
            },transportTrace:trace)
            var req=MPVAudioStartupPrecheck.request(url:url,headers:headers,prefixBytes:plan.audioProbePrefixBytes)
            let retain=firstByteEvidence?.retentionCallback(for:sameTrackBackupURLs)
            if retain != nil {req.httpShouldHandleCookies=false}
            let disposition:MPVAudioStartupPrecheck.ProbeDisposition
            let detail:MacAudioCandidateDiagnostics.ProbeDetail
            let began=ContinuousClock.now
            func elapsedMs()->Double{let d=ContinuousClock.now-began;return Double(d.components.seconds)*1000+Double(d.components.attoseconds)/1e15}
            if openAudio != nil,!roundBudget.permitsOrdinaryProbe() {
                let disposition:MPVAudioStartupPrecheck.ProbeDisposition = .unconfirmed
                evidence.finish(url,disposition,detail:.openInitialization(elapsedMs:elapsedMs(),status:nil,bytes:nil,phase:"ordinaryAdmissionExpired"))
                return disposition
            }
            do{
                let result=try await SharedBoundedPrefixProbe.read(req,limit:plan.audioProbePrefixBytes,requireExactPrefix:plan.audioProbePrefixBytes>1,onVerifiedFirstByte:{firstByteEvidence?.record(url);trace.markStrictPrefixFirstByte()},onVerifiedPayload:retain,taskDelegate:delegate,session:session)
                let denied=evidence.deniedRedirectStatus(for:url)
                trace.result(status:result.response.statusCode,bytes:result.count,error:nil,
                    strictExactPrefixComplete:denied==nil && plan.audioProbePrefixBytes>1 &&
                        result.count==plan.audioProbePrefixBytes && result.response.url?.absoluteString==url.absoluteString,
                    confirmedRedirectDenied:denied != nil)
                disposition = denied.map{.httpFailure(host:url.host?.lowercased() ?? "unknown",statusCode:$0)}
                    ?? MPVAudioStartupPrecheck.classify(response:result.response,count:result.count,requestedURL:url,requiredPrefixBytes:plan.audioProbePrefixBytes)
                detail = .response(result.response,requestedURL:url,bytes:result.count,prefix:plan.audioProbePrefixBytes,elapsedMs:elapsedMs(),
                    confirmedRedirectStatus:denied,observesWinnerProof:retainPrefix)
            }catch{
                let denied=evidence.deniedRedirectStatus(for:url)
                trace.result(status:nil,bytes:nil,error:error,confirmedRedirectDenied:denied != nil)
                disposition=MPVAudioStartupPrecheck.classify(error:error,host:url.host,confirmedRedirectStatus:denied)
                detail = .failure(error,elapsedMs:elapsedMs(),requestedURL:url,confirmedRedirectStatus:denied)
            }
            evidence.finish(url,disposition,detail:detail);return disposition
        },onTransportFailure:{host,reason in evidence.record(host,reason)})
        if !Task.isCancelled,capturedScope.isCurrent(),plan.networkSelection == .current(),diagnosticProbePlan.admitted.count==plan.audioCandidates.count{outcome.diagnosticProbePlan=diagnosticProbePlan}
        let openProof=openAudio?.reservation.freeze(deferredWinner:Task.isCancelled ? nil:outcome.deferredInitialPrimary)
        let observed=evidence.observed()
        let candidates=MacAudioCandidateDiagnostics.summarize(runnable:plan.audioCandidates,knownFailed:plan.knownFailedAudioCandidates,
            observations:observed.states,selected:outcome.deferredInitialPrimary ?? outcome.audioFiles.first,fallback:outcome.fallbackAudio ?? [],details:observed.details)
        let preparation:MacCompatibleHedgePreparation? = {
            guard let proof=outcome.compatibleHedgeProof,let compatiblePlan,proof.isFresh,
                  compatibleAuthorization?()==true,compatiblePlan.audioCandidates.contains(proof.url),
                  observed.states[proof.url] == .playable,
                  observed.details[proof.url]?.validPrefixHeaders==true else{return nil}
            let alternateDiagnostics=MacAudioCandidateDiagnostics.summarize(runnable:compatiblePlan.audioCandidates,
                knownFailed:compatiblePlan.knownFailedAudioCandidates,observations:observed.states,
                selected:proof.url.absoluteString,fallback:compatiblePlan.audioCandidates.filter{$0 != proof.url}.map(\.absoluteString),
                details:observed.details)
            return .init(mediaID:mediaID,attempt:attempt,plan:compatiblePlan,proof:proof,diagnostics:alternateDiagnostics)
        }()
        return .init(outcome:outcome,transportFailures:evidence.snapshot(),candidates:candidates,
            verifiedPlayableURLs:Set(observed.states.compactMap{url,state in
                guard plan.audioCandidates.contains(url),state == .playable,let detail=observed.details[url],
                      detail.status==206,detail.validPrefixHeaders==true,
                      (detail.bytes ?? 0)>=plan.audioProbePrefixBytes else{return nil}
                return url
            }),exactDenied302URLs:Set(plan.audioCandidates.filter{url in
                observed.states[url] == .httpFailure &&
                    MacEarlyTerminalAudioFirstPolicy.provesZeroByteDenied302(delegateStatus:evidence.deniedRedirectStatus(for:url),
                        detailStatus:observed.details[url]?.status,observedDenied:observed.details[url]?.redirectResult=="observedRedirectDenied",
                        bytes:observed.details[url]?.bytes)
            }),compatiblePrepared:preparation,openAudioReservation:openAudio?.reservation,openAudioProof:openProof,
            workerDoneAt:CACurrentMediaTime())
    }
}
// Redacted playback diagnostics sidecar (zero URLs, cookies, tokens, or account IDs).
nonisolated enum MacPlaybackDiagLogger {
    private static let queue = DispatchQueue(label: "cc.bili.mac.diaglog", qos: .utility)
    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let performanceOverlayEnabledKey = "cc.bili.playback.performanceOverlayEnabled.v1"
    static let backgroundDiagnosticsLogEnabledKey = "cc.bili.playback.backgroundDiagnosticsLog.v1"
    private static let maximumFileBytes = 2 * 1024 * 1024
    private static let retainedFileBytes = 1024 * 1024
    private static let trimCheckByteInterval = 64 * 1024
    private static func parseEnvFlag(_ value: String?) -> Bool? {
        switch value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes": return true
        case "0", "false", "no": return false
        default: return nil
        }
    }
    private static let envOptIn: Bool? = {
        let env = ProcessInfo.processInfo.environment
        if let primary = parseEnvFlag(env["CILICILI_MAC_PLAYBACK_DIAG"]) { return primary }
        if let legacy = parseEnvFlag(env["CILI_MAC_DIAG_LOG"]) { return legacy }
        return nil
    }()
    private static let enabledCache: OSAllocatedUnfairLock<Bool> = {
        let initial = computeEnabled()
        let lock = OSAllocatedUnfairLock(initialState: initial)
        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: nil
        ) { _ in
            let next = computeEnabled()
            lock.withLock { $0 = next }
        }
        return lock
    }()
    private nonisolated(unsafe) static var didEnsureDirectory = false
    private nonisolated(unsafe) static var bytesWrittenSinceTrimCheck = trimCheckByteInterval

    static func resolvedBackgroundDiagnosticsLogEnabled(in defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: backgroundDiagnosticsLogEnabledKey) != nil else { return true }
        return defaults.bool(forKey: backgroundDiagnosticsLogEnabledKey)
    }

    private static func computeEnabled() -> Bool {
        if let envOptIn { return envOptIn }
        #if DEBUG
            return true
        #else
            let defaults = UserDefaults.standard
            return defaults.bool(forKey: performanceOverlayEnabledKey)
                || resolvedBackgroundDiagnosticsLogEnabled(in: defaults)
        #endif
    }

    static var isEnabled: Bool {
        enabledCache.withLock { $0 }
    }

    static let logURL: URL = {
        let dir = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Logs/CiliciliDev", isDirectory: true)
        return dir.appendingPathComponent("playback-diag.jsonl")
    }()

    static func write(_ payload: [String: Any]) {
        guard isEnabled else { return }
        guard let snapshot = MacImmutableDiagSnapshot.capture(payload, at: Date()) else { return }
        queue.async {
            guard let data = snapshot.encodeJSONData(timestampFormatter: isoFormatter) else { return }
            if !didEnsureDirectory {
                let dir = logURL.deletingLastPathComponent()
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                didEnsureDirectory = true
            }
            var line = data
            line.append(0x0A)
            if let handle = try? FileHandle(forWritingTo: logURL) {
                try? handle.seekToEnd()
                try? handle.write(contentsOf: line)
                try? handle.close()
                bytesWrittenSinceTrimCheck += line.count
                if bytesWrittenSinceTrimCheck >= trimCheckByteInterval {
                    bytesWrittenSinceTrimCheck = 0
                    trimLogIfNeeded()
                }
            } else {
                if (try? line.write(to: logURL, options: .atomic)) != nil {
                    excludeFromBackup(at: logURL)
                    bytesWrittenSinceTrimCheck = line.count
                }
            }
        }
    }

    private static func excludeFromBackup(at url: URL) {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableURL = url
        try? mutableURL.setResourceValues(values)
    }

    private static func trimLogIfNeeded() {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: logURL.path),
            let fileSize = (attributes[.size] as? NSNumber)?.intValue,
            fileSize > maximumFileBytes,
            let handle = try? FileHandle(forReadingFrom: logURL)
        else {
            excludeFromBackup(at: logURL)
            return
        }
        let readOffset = UInt64(max(0, fileSize - retainedFileBytes))
        let rawTail: Data
        do {
            try handle.seek(toOffset: readOffset)
            rawTail = try handle.readToEnd() ?? Data()
            try handle.close()
        } catch {
            try? handle.close()
            return
        }
        var trimmed = rawTail
        if readOffset > 0, let newlineIndex = rawTail.firstIndex(of: 0x0A) {
            let nextIndex = rawTail.index(after: newlineIndex)
            if nextIndex < rawTail.endIndex {
                trimmed = Data(rawTail[nextIndex...])
            }
        }
        if (try? trimmed.write(to: logURL, options: .atomic)) != nil {
            excludeFromBackup(at: logURL)
        }
    }
}


/// Lock-backed completion slot so `@MainActor` `collect()` and `awaitOwnedAudio()`
/// can return synchronously when an off-MainActor producer already finished,
/// avoiding an unnecessary `@MainActor` yield into SwiftUI/UIKit layout passes.
fileprivate nonisolated final class CompletedPreparationValueBox<Value: Sendable>: Sendable {
    private let storage = OSAllocatedUnfairLock<Value?>(initialState: nil)
    var value: Value? { storage.withLock { $0 } }
    func store(_ value: Value) { storage.withLock { $0 = value } }
}

/// Mac reference pre-native owner. Actual route selection, producer scheduling
/// and preparation admission now live here. Native surface/device runtime
/// code only receives a single prepared grant.
@MainActor final class SharedReferenceDASHPreparation {
    typealias Admission = SharedRelayStartupExecution.VideoRouteAdmission<MacDeclaredPlaybackPlan>
    typealias Selection = SharedRelayStartupExecution.PreparedSelection
    typealias AudioAdmission = SharedRelayStartupExecution.PreparationAdmission
    typealias OpenAudio = (relay:MPVStableVideoRangeRelay,reservation:MPVStableVideoRangeRelay.OpenAudioReservation)
    let plan:MacDeclaredPlaybackPlan
    let mediaID:UUID
    let attempt:UUID
    let nativeAttempt:MPVDirectVideoOpenReceipt.Attempt
    let producerID:UUID
    let roundNumber:Int
    private(set) var audioTask:Task<MacAudioPrecheckResult,Never>?
    private var completedAudioBox:CompletedPreparationValueBox<MacAudioPrecheckResult>?
    private var hasOpenAudioReservation=false
    private(set) var videoTask:Task<SharedRelayStartupExecution.Result,Never>?
    private var completedVideoBox:CompletedPreparationValueBox<SharedRelayStartupExecution.Result>?
    private(set) var relay:MPVStableVideoRangeRelay?
    private var prepared: (selection:Selection, anchor:URL?)?
    private var completedAudio:MacAudioPrecheckResult?
    private var didLogAudioWorkerReady=false
    private var spent=false
    private var overlapVideoSubmitted=false
    private var retired=false
    private var retainedReceipt:SharedAudioRecoveryVideoRetention.Receipt?

    init(plan:MacDeclaredPlaybackPlan,mediaID:UUID,attempt:UUID,nativeAttempt:MPVDirectVideoOpenReceipt.Attempt,roundNumber:Int=1) {
        self.plan=plan;self.mediaID=mediaID;self.attempt=attempt;self.nativeAttempt=nativeAttempt
        self.producerID=UUID()
        self.roundNumber=roundNumber
    }

    init(adoptingPlan plan:MacDeclaredPlaybackPlan,mediaID:UUID,attempt:UUID,
         nativeAttempt:MPVDirectVideoOpenReceipt.Attempt,producerID:UUID,
         audioTask:Task<MacAudioPrecheckResult,Never>,
         videoTask:Task<SharedRelayStartupExecution.Result,Never>?,
         relay:MPVStableVideoRangeRelay?,hasOpenAudioReservation:Bool,roundNumber:Int=1) {
        self.plan=plan;self.mediaID=mediaID;self.attempt=attempt;self.nativeAttempt=nativeAttempt
        self.producerID=producerID;self.roundNumber=roundNumber
        self.audioTask=audioTask;self.videoTask=videoTask;self.relay=relay
        self.hasOpenAudioReservation=hasOpenAudioReservation
    }

    fileprivate init(adoptingPlan plan:MacDeclaredPlaybackPlan,mediaID:UUID,attempt:UUID,
         nativeAttempt:MPVDirectVideoOpenReceipt.Attempt,producerID:UUID,
         audioTask:Task<MacAudioPrecheckResult,Never>,
         completedAudioBox:CompletedPreparationValueBox<MacAudioPrecheckResult>?,
         videoTask:Task<SharedRelayStartupExecution.Result,Never>?,
         completedVideoBox:CompletedPreparationValueBox<SharedRelayStartupExecution.Result>?,
         relay:MPVStableVideoRangeRelay?,hasOpenAudioReservation:Bool,roundNumber:Int=1) {
        self.plan=plan;self.mediaID=mediaID;self.attempt=attempt;self.nativeAttempt=nativeAttempt
        self.producerID=producerID;self.roundNumber=roundNumber
        self.audioTask=audioTask;self.completedAudioBox=completedAudioBox
        self.videoTask=videoTask;self.completedVideoBox=completedVideoBox
        self.relay=relay
        self.hasOpenAudioReservation=hasOpenAudioReservation
    }

    /// Exact Mac candidate ordering and route cap; never generate new addresses
    /// unless opt-in same-origin estg* mirror acceleration is explicitly enabled.
    nonisolated static func orderedVideoCandidates(preferred:URL,plan:MacDeclaredPlaybackPlan,excluded:Set<URL>)->[URL] {
        guard let stream=plan.variant.videoStream else{return []}
        return orderedVideoCandidates(preferred:preferred,planned:plan.networkSelection.isAutomatic ? plan.videoCandidates : plan.videoCandidates.filter{$0==preferred},
            stream:stream,excluded:excluded,excludeBiliMCDN:plan.networkSelection.excludeBiliMCDN,
            allowSameOriginEstgMirrorAcceleration:plan.networkSelection.isAutomatic && plan.networkSelection.allowSameOriginEstgMirrorAcceleration)
    }
    nonisolated static func orderedVideoCandidates(preferred:URL,planned:[URL],stream:DASHStream,excluded:Set<URL>,excludeBiliMCDN:Bool,allowSameOriginEstgMirrorAcceleration:Bool=false)->[URL] {
        let admitted=SameOriginEstgMirrorAcceleration.admittedURLSet(
            for:stream,excludeBiliMCDN:excludeBiliMCDN,enabled:allowSameOriginEstgMirrorAcceleration)
        let eligible=([preferred]+planned).removingDuplicates().filter {
            admitted.contains($0) && !excluded.contains($0) && BiliDeclaredMediaPolicy.acceptsRelay($0)
                && SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0,excludeBiliMCDN:excludeBiliMCDN)
        }
        return Array(eligible.prefix(min(3,planned.count)))
    }

    /// The reference optimization authorization is shared, but the caller
    /// proves platform foreground/presentation and actual account-owner life.
    nonisolated static func videoAuthorization(plan:MacDeclaredPlaybackPlan,relayScope:MPVStableVideoRangeRelayScope,
        preferred:URL,foregroundProof:Bool,securityOwner:@escaping @Sendable ()->Bool,
        startupAdmission:(@Sendable ()->Bool)?=nil)->MPVVideoOpenRangeHandoff.Authorization? {
        // A READY admission's claim/TTL is startup-only. Once the native
        // route is accepted the original ongoing security owner remains the
        // authority, not the consumed transient preparation token.
        guard MPVVideoOpenRangeHandoff.enabled,foregroundProof,securityOwner(),startupAdmission?() ?? true,
              let manifest=plan.manualManifest,
              let mid=plan.accountMID,mid>0,plan.networkSelection.isAutomatic,
              relayScope.approvedURLs.first==preferred,
              relayScope.accountScope==(plan.accountMID.map(String.init) ?? "guest")+"|"+String(plan.credentialVersion),
              !preferred.isPCDNOrMCDNURL,MPVVideoOpenRangeHandoff.signedURLHasReusableExpiry(preferred),
              PlayURLMediaExpiration.isReusable(expirationDate:manifest.expiresAt),
              MPVVideoOpenRangeHandoff.permitsPath(scope:plan.scope,selection:plan.networkSelection) else{return nil}
        return .init(networkGeneration:plan.scope.networkGeneration,reusableUntil:manifest.expiresAt,isCurrent:{
            securityOwner() && (startupAdmission?() ?? true) &&
                MPVVideoOpenRangeHandoff.permitsPath(scope:plan.scope,selection:plan.networkSelection)
                && plan.networkSelection == .current()
        },isSecurityOwnerCurrent:securityOwner)
    }
    /// Actual Mac reservation rule. Only the exact native-attempt identity
    /// differs when the OS decoder is mobile; no new candidate/host is admitted.
    nonisolated static func openAudioOwners(plan:MacDeclaredPlaybackPlan,scope:MPVStableVideoRangeRelayScope,
        attempt:MPVDirectVideoOpenReceipt.Attempt,foregroundProof:Bool,chainClean:Bool)->[MPVAudioRelayBindingExperiment.Owner] {
        guard MPVAudioStartupPrecheck.experimentalSingleOpenAudioEnabled,foregroundProof,chainClean,
              plan.audioProbePrefixBytes>1,!plan.usesAudioCompatibilityFallback,
              plan.scope.networkClass=="wifi",!plan.scope.isUnknown,plan.networkSelection.isAutomatic,
              plan.networkSelection.excludeBiliMCDN,!NetworkPathSnapshot.shared.usesCellular,
              !NetworkPathSnapshot.shared.isLowDataModeEnabled,NetworkPathSnapshot.shared.networkUnavailable != true,
              let account=plan.accountMID,account>0,let manifest=plan.manualManifest,
              PlayURLMediaExpiration.isReusable(expirationDate:manifest.expiresAt),
              let video=plan.variant.videoStream,let audio=plan.variant.audioStream,
              manifest.data.dash?.video?.contains(video)==true,manifest.data.dash?.audio?.contains(audio)==true,
              let accountScope=scope.accountScope,accountScope=="\(account)|\(plan.credentialVersion)",
              scope.representationID==MPVStableVideoRangeRelayScope.declaredRepresentationID(video),
              scope.isAutomaticSelection,let first=scope.approvedURLs.first,!first.isPCDNOrMCDNURL,
              plan.knownFailedAudioCandidates.isEmpty,!plan.audioCandidates.isEmpty,
              plan.audioCandidates.allSatisfy({!$0.isPCDNOrMCDNURL && BiliDeclaredMediaPolicy.acceptsRelay($0) &&
                    plan.networkSelection.permitsDeclaredMediaURL($0) && plan.networkSelection.admitsMediaURL($0,for:audio) &&
                    MPVVideoOpenRangeHandoff.signedURLHasReusableExpiry($0)}) else{return []}
        switch attempt {
        case .desktop(let id):guard scope.sessionID==id.uuidString else{return []}
        case .mobile(let generation):guard scope.sessionID=="\(manifest.bvid)-\(generation)" else{return []}
        }
        return Array(plan.audioCandidates.removingDuplicates().prefix(MPVAudioStartupPrecheck.maxConcurrency)).map { url in
            let audioScope=MPVStableVideoRangeRelayScope(sessionID:scope.sessionID,accountScope:scope.accountScope,
                representationID:MPVStableVideoRangeRelay.experimentalAudioRepresentationID(audio),
                approvedURLs:[url],isAutomaticSelection:true)
            return .init(attempt:attempt,seekEpoch:0,mediaBVID:manifest.bvid,cid:manifest.cid,
                sourceScope:.init(accountScope:accountScope,networkGeneration:plan.scope.networkGeneration),
                relayScope:audioScope,selectedAudio:audio,reusableUntil:manifest.expiresAt)
        }
    }
    nonisolated static func makeRelay(scope:MPVStableVideoRangeRelayScope,metricsID:String,
        authorization:MPVVideoOpenRangeHandoff.Authorization?) throws->MPVStableVideoRangeRelay {
        try MPVStableVideoRangeRelay(scope:scope,
            httpHeaders:SharedPlaybackTransport.playbackHeaders(referer:"https://www.bilibili.com/",cookieHeader:nil),
            metricsID:metricsID,experimentalVideoAuthorization:authorization)
    }
    nonisolated static func resolveScope(plan:MacDeclaredPlaybackPlan,preferred:URL,sessionID:String,
        excluded:Set<URL>)->Result<MPVStableVideoRangeRelayScope,MPVStableVideoRangeRelayScope.Rejection> {
        guard let stream=plan.variant.videoStream else{return .failure(.disabled)}
        let eligible=orderedVideoCandidates(preferred:preferred,plan:plan,excluded:excluded)
        guard let selected=eligible.first else{return .failure(.disabled)}
        let resolved=MPVStableVideoRangeRelayScope.resolveDeclaredVideo(stream:stream,selectedVideoURL:selected,sessionID:sessionID,
            accountScope:(plan.accountMID.map(String.init) ?? "guest")+"|"+String(plan.credentialVersion),
            cdnPreference:plan.networkSelection.preference,usesAutomaticSelection:plan.networkSelection.isAutomatic,
            approvedDeclaredOrder:eligible,excludedFailedURLs:excluded,excludeBiliMCDN:plan.networkSelection.excludeBiliMCDN,
            allowSameOriginEstgMirrorAcceleration:plan.networkSelection.allowSameOriginEstgMirrorAcceleration)
        // Literal Mac route-scope filter. A manual selected route does not
        // acquire the other advertised hosts as speculative automatic fallback.
        return resolved.map { raw in
            MPVStableVideoRangeRelayScope(sessionID:raw.sessionID,accountScope:raw.accountScope,
                representationID:raw.representationID,approvedURLs:raw.approvedURLs.filter{
                    !excluded.contains($0) && (plan.networkSelection.isAutomatic || $0==selected)},
                isAutomaticSelection:raw.isAutomaticSelection,routeSummary:raw.routeSummary)
        }
    }

    func beginAudio(round requestedRound:Int?=nil,verifiedWinnerOrigin:HLSVerifiedStartupPrefix.MacWinnerOrigin?=nil,
                    compatiblePlan:MacDeclaredPlaybackPlan?=nil,compatibleAuthorization:(@Sendable ()->Bool)?=nil,
                    openAudio:OpenAudio?=nil,overlapsVideoLoad:Bool=false,
                    debugConfigureSession:(@Sendable(URLSessionConfiguration)->Void)?=nil)->Task<MacAudioPrecheckResult,Never>? {
        guard !retired,!spent else{return nil}
        if let audioTask {return audioTask}
        let round=requestedRound ?? roundNumber
        guard round==roundNumber else{return nil}
        let plan=self.plan,mediaID=self.mediaID,attempt=self.attempt,nativeAttempt=self.nativeAttempt
        let audioBox=CompletedPreparationValueBox<MacAudioPrecheckResult>()
        let task=Task.detached(priority:.userInitiated) {
            let result=await MacAudioPrecheckAdapter.run(plan,mediaID:mediaID,attempt:attempt,audioRound:round,
                verifiedWinnerOrigin:verifiedWinnerOrigin,compatiblePlan:compatiblePlan,
                compatibleAuthorization:compatibleAuthorization,openAudio:openAudio,nativeAttempt:nativeAttempt,
                overlapsVideoLoad:overlapsVideoLoad,debugConfigureSession:debugConfigureSession)
            audioBox.store(result)
            return result
        }
        audioTask=task;completedAudioBox=audioBox;hasOpenAudioReservation=openAudio != nil
        let budgetSeconds:TimeInterval = (openAudio != nil && round==1)
            ? (overlapsVideoLoad ? MPVAudioStartupPrecheck.overlapSingleOpenRound1BudgetSeconds : MPVAudioStartupPrecheck.singleOpenRound1BudgetSeconds)
            : MPVAudioStartupPrecheck.budgetSeconds
        log("audioProducerStarted",round:round,extra:["budgetMs":Int(1000*budgetSeconds)])
        return task
    }
    func beginVideo(_ relay:MPVStableVideoRangeRelay)->Task<SharedRelayStartupExecution.Result,Never>? {
        guard !retired,!spent else{return nil}
        if let videoTask{return self.relay===relay ? videoTask:nil}
        self.relay=relay
        let scheduledAt=CACurrentMediaTime()
        let videoBox=CompletedPreparationValueBox<SharedRelayStartupExecution.Result>()
        let task=Task.detached(priority:.userInitiated) {
            let result=await SharedRelayStartupExecution.run(
                scheduledAt:scheduledAt,start:{try await relay.start()},stop:{relay.stop()})
            videoBox.store(result)
            return result
        }
        videoTask=task
        completedVideoBox=videoBox
        log("videoProducerStarted",round:roundNumber)
        return task
    }
    private func logAudioWorkerReadyIfNeeded(_ result:MacAudioPrecheckResult) {
        guard !didLogAudioWorkerReady else{return}
        didLogAudioWorkerReady=true
        log("audioWorkerReady",round:roundNumber,extra:["observedProbeCount":result.outcome.probedCount,
            "exactDenied302Count":result.exactDenied302URLs.count])
    }
    func collect(observeEarlyAudio:Bool,ownerCurrent:()->Bool,
                 onEarlyAudio:@MainActor (MacAudioPrecheckResult)->SharedRelayStartupExecution.EarlyAudioAction) async
        ->SharedRelayStartupExecution.Joined<MacAudioPrecheckResult> {
        guard !retired,!spent,!Task.isCancelled,ownerCurrent(),let videoTask,let relay else{return .cancelled}
        // Fast-path: when videoTask already completed off-MainActor, return synchronously
        // without suspending @MainActor on AsyncStream (avoids 50-82ms UIKit/SwiftUI layout yield).
        if let completedVideo=completedVideoBox?.value {
            let readyAudio=completedAudio ?? (observeEarlyAudio ? completedAudioBox?.value : nil)
            if let readyAudio {
                completedAudio=readyAudio
                logAudioWorkerReadyIfNeeded(readyAudio)
            }
            log("videoJoin",round:roundNumber,extra:["syncFastPath":true])
            return .video(completedVideo,readyAudio)
        }
        // Mac reference observes only an authorized early exact terminal
        // recovery handler; no blanket cancellation from an audio timeout.
        let result=await SharedRelayStartupExecution.collect(video:videoTask,
            audio:observeEarlyAudio ? audioTask:nil,boundary:.videoAdmissionFirst,
            stopOwnedVideo:{relay.stop()},onEarlyAudio:onEarlyAudio)
        guard !retired,!spent,!Task.isCancelled,ownerCurrent() else {return .cancelled}
        switch result {
        case .video(_,let audio): completedAudio=audio
        case .earlyAudio(let audio):completedAudio=audio
        case .cancelled:break
        }
        if let audio=completedAudio {
            logAudioWorkerReadyIfNeeded(audio)
        }
        log("videoJoin",round:roundNumber)
        return result
    }
    func awaitOwnedAudio(ownerCurrent:()->Bool) async ->MacAudioPrecheckResult? {
        guard !retired,!spent,!Task.isCancelled,ownerCurrent(),let audioTask else{return nil}
        if let readyAudio=completedAudio ?? completedAudioBox?.value {
            completedAudio=readyAudio
            logAudioWorkerReadyIfNeeded(readyAudio)
            return readyAudio
        }
        let result=await withTaskCancellationHandler{await audioTask.value}onCancel:{audioTask.cancel()}
        guard !retired,!spent,!Task.isCancelled,ownerCurrent() else{
            result.outcome.backupProbeLease?.dispose();result.openAudioProof?.discard();return nil
        }
        completedAudio=result
        logAudioWorkerReadyIfNeeded(result)
        return result
    }
    func resolveVideo(local:URL?,excluded:Set<URL>,ownerCurrent:Bool,
                      cleanAlternate:()->SharedRelayStartupExecution.VideoAlternateCandidate<MacDeclaredPlaybackPlan>?)->Admission {
        guard !retired,!spent,let relay else{return .stale}
        return SharedRelayStartupExecution.resolveVideo(localURL:local,
            pinnedAnchor:local.flatMap{relay.pinnedDeclaredVideoURL(for:$0)},approvedURLs:relay.scope.approvedURLs,
            evidence:relay.startCandidateEvidenceSnapshot(),excludedURLs:excluded,
            isAutomaticSelection:relay.scope.isAutomaticSelection,excludeBiliMCDN:plan.networkSelection.excludeBiliMCDN,
            ownerCurrent:ownerCurrent,cleanAlternate:cleanAlternate)
    }
    nonisolated static func audioReceipt(_ plan:MacDeclaredPlaybackPlan,_ audio:MacAudioPrecheckResult)->SharedAudioAttemptReceipt {
        .init(admitted:plan.audioCandidates,scopedExcluded:plan.knownFailedAudioCandidates,
            confirmed:audio.outcome.confirmedFailedURLs,redirects:audio.outcome.confirmedRedirectFailures,
            unconfirmed:audio.outcome.unconfirmedProbeURLs,diagnosticProbePlan:audio.outcome.diagnosticProbePlan)
    }
    /// Single progressive DURL is one integrated A/V file, not a DASH leg.
    /// Use the exact selected signed URL already admitted by Catalog; never
    /// probe it as a relay anchor or synthesize a separate audio receipt.
    nonisolated static func isSingleProgressive(_ plan:MacDeclaredPlaybackPlan)->Bool {
        plan.variant.isProgressiveFastStart && plan.variant.videoStream == nil &&
        plan.variant.audioStream == nil && plan.variant.audioURL == nil && !plan.expectsExternalAudio &&
        plan.audioCandidates.isEmpty && plan.manualManifest?.data.durl?.count == 1
    }
    nonisolated static func progressiveDeclaredURL(_ video:URL,plan:MacDeclaredPlaybackPlan,now:Date=Date())->URL? {
        guard isSingleProgressive(plan),let manifest=plan.manualManifest,let item=manifest.data.durl?.first,
              PlayURLMediaExpiration.isReusable(expirationDate:manifest.expiresAt,now:now),
              ([item.url]+(item.backupURL ?? [])).contains(video.absoluteString),
              plan.videoCandidates.contains(where:{$0.absoluteString==video.absoluteString}),
              BiliDeclaredMediaPolicy.acceptsRelay(video),plan.networkSelection.permitsDeclaredMediaURL(video),
              !video.isFileURL else{return nil}
        return video
    }
    func prepareProgressive(video:URL,ownerCurrent:Bool)->AudioAdmission {
        guard !retired,!spent,ownerCurrent,audioTask==nil,videoTask==nil,relay==nil,
              let direct=Self.progressiveDeclaredURL(video,plan:plan) else{return .stale}
        if let prepared{return prepared.selection.video==direct ? .submit(prepared.selection):.stale}
        let result=SharedRelayStartupExecution.admitPreparation(video:direct,ownerCurrent:ownerCurrent,
            audio:.direct(files:[],fallback:nil,expectsExternalAudio:false))
        if let selection=result.selection {
            prepared=(selection,nil)
            log("progressiveDirectPrepared",round:roundNumber)
        }
        return result
    }
    /// Compute the actual same-input Mac final admission once. The adapter can
    /// attach local audio proof or stage the native layer, but cannot alter
    /// the signed selection or consume the grant twice.
    func prepare(video:URL,receipt:SharedAudioAttemptReceipt,ownerCurrent:Bool)->AudioAdmission {
        guard !retired,!spent,ownerCurrent,let completedAudio,
              receipt==Self.audioReceipt(plan,completedAudio) else{return .stale}
        // Native surface adapters may read the already-issued exact result;
        // they do not recompute policy or mint another submission grant.
        if let prepared{return prepared.selection.video==video ? .submit(prepared.selection):.stale}
        let anchor=relay?.pinnedDeclaredVideoURL(for:video)
        if anchor==nil,!plan.videoCandidates.contains(video) {return .stale}
        if let receipt=retainedReceipt {
            guard let relay,let manifest=plan.manualManifest,
                  let round=MacPreNativeVideoRetentionPolicy.audioRound(plan,bvid:manifest.bvid,cid:manifest.cid),
                  receipt.permits(owner:receipt.owner,round:round,roundNumber:roundNumber,
                      verifiedRelayURL:relay.preNativeRetainedPlaybackURL(networkGeneration:plan.scope.networkGeneration),ownerCurrent:ownerCurrent)
            else{return .stale}
        }
        let result=SharedRelayStartupExecution.admitPreparation(video:video,ownerCurrent:ownerCurrent,
            audio:.prechecked(completedAudio.outcome,receipt:receipt))
        if let selection=result.selection {
            prepared=(selection,anchor)
            log("preparedGrant",round:roundNumber)
        }
        return result
    }
    func take(selection:Selection,ownerCurrent:Bool,actualRelay:MPVStableVideoRangeRelay?)->Bool {
        guard !retired,!spent,ownerCurrent,let prepared,
              prepared.selection.video==selection.video,prepared.selection.audioFiles==selection.audioFiles,
              prepared.selection.fallbackAudio==selection.fallbackAudio,
              prepared.selection.deferredInitialPrimary==selection.deferredInitialPrimary else{return false}
        if Self.isSingleProgressive(plan) {
            guard actualRelay==nil,relay==nil,prepared.anchor==nil,
                  Self.progressiveDeclaredURL(selection.video,plan:plan) != nil,
                  selection.audioFiles.isEmpty,selection.fallbackAudio==nil,selection.deferredInitialPrimary==nil else{return false}
        }
        if let anchor=prepared.anchor {
            guard let relay,self.relay===actualRelay,
                relay.pinnedDeclaredVideoURL(for:selection.video)==anchor else{return false}
        }
        if let receipt=retainedReceipt {
            guard let relay,let manifest=plan.manualManifest,
                  let round=MacPreNativeVideoRetentionPolicy.audioRound(plan,bvid:manifest.bvid,cid:manifest.cid),
                  receipt.permits(owner:receipt.owner,round:round,roundNumber:roundNumber,
                      verifiedRelayURL:relay.preNativeRetainedPlaybackURL(networkGeneration:plan.scope.networkGeneration),ownerCurrent:ownerCurrent)
            else{return false}
        }
        spent=true;self.prepared=nil;completedAudio=nil;completedAudioBox=nil;completedVideoBox=nil
        log("nativeSubmitGrantTaken",round:roundNumber)
        return true
    }
    func takeNative(video:URL,firstAudio:URL?,fallback:[URL]?,deferred:URL?,ownerCurrent:Bool,
                    actualRelay:MPVStableVideoRangeRelay?)->Bool {
        guard let prepared,prepared.selection.video==video,prepared.selection.audioFiles.first==firstAudio,
              prepared.selection.fallbackAudio==fallback,prepared.selection.deferredInitialPrimary==deferred else{return false}
        return take(selection:prepared.selection,ownerCurrent:ownerCurrent,actualRelay:actualRelay)
    }
    /// Transfer only the same living pre-native listener within its exact
    /// native/media owner. No independent video probe or cross-engine transfer.
    func retainedNextRound(plan next:MacDeclaredPlaybackPlan,receipt:SharedAudioRecoveryVideoRetention.Receipt,
                           owner:SharedAudioRecoveryVideoRetention.Owner,ownerCurrent:Bool)->SharedReferenceDASHPreparation? {
        guard !retired,!spent,prepared==nil,ownerCurrent,let relay,receipt.owner==owner,
              owner.attempt==nativeAttempt,owner.relayScope==relay.scope,
              let manifest=next.manualManifest,let round=MacPreNativeVideoRetentionPolicy.audioRound(next,bvid:manifest.bvid,cid:manifest.cid),
              receipt.permits(owner:owner,round:round,roundNumber:roundNumber+1,
                verifiedRelayURL:relay.preNativeRetainedPlaybackURL(networkGeneration:next.scope.networkGeneration),ownerCurrent:ownerCurrent)
        else{return nil}
        let nextOwner=SharedReferenceDASHPreparation(plan:next,mediaID:mediaID,attempt:attempt,nativeAttempt:nativeAttempt,roundNumber:roundNumber+1)
        nextOwner.relay=relay;nextOwner.retainedReceipt=receipt
        let disposedAudio=completedAudio ?? completedAudioBox?.value
        disposedAudio?.outcome.backupProbeLease?.dispose();disposedAudio?.openAudioProof?.discard();completedAudio=nil
        completedAudioBox=nil;completedVideoBox=nil
        audioTask?.cancel();audioTask=nil;videoTask=nil
        self.relay=nil;retired=true
        nextOwner.log("preNativeVideoRelayRetained",round:nextOwner.roundNumber,extra:["videoPreflightReused":true])
        return nextOwner
    }

    func takeVideoOnlyForAudioOverlap(video:URL,ownerCurrent:Bool,actualRelay:MPVStableVideoRangeRelay?)->Bool {
        guard !retired,!spent,!overlapVideoSubmitted,ownerCurrent,prepared==nil else{return false}
        if let anchor=relay?.pinnedDeclaredVideoURL(for:video) {
            guard let relay,self.relay===actualRelay,
                  relay.pinnedDeclaredVideoURL(for:video)==anchor else{return false}
        } else {
            guard plan.videoCandidates.contains(video),!video.isFileURL else{return false}
        }
        if let receipt=retainedReceipt {
            guard let relay,let manifest=plan.manualManifest,
                  let round=MacPreNativeVideoRetentionPolicy.audioRound(plan,bvid:manifest.bvid,cid:manifest.cid),
                  receipt.permits(owner:receipt.owner,round:round,roundNumber:roundNumber,
                      verifiedRelayURL:relay.preNativeRetainedPlaybackURL(networkGeneration:plan.scope.networkGeneration),ownerCurrent:ownerCurrent)
            else{return false}
        }
        overlapVideoSubmitted=true
        log("overlapVideoLoadTaken",round:roundNumber)
        return true
    }

    struct PreparedRound {
        let owner:SharedReferenceDASHPreparation
        let selection:Selection
        let audio:MacAudioPrecheckResult
        let receipt:SharedAudioAttemptReceipt
        let relay:MPVStableVideoRangeRelay?
        let anchor:URL?
        let videoElapsedMs:Double?
    }
    struct VideoReadyRound {
        let owner:SharedReferenceDASHPreparation
        let video:URL
        let relay:MPVStableVideoRangeRelay?
        let anchor:URL?
        let videoElapsedMs:Double?
        let audioTask:Task<MacAudioPrecheckResult,Never>
    }
    enum ExecutionOutcome {
        case prepared(PreparedRound)
        case videoReadyAwaitingAudio(VideoReadyRound)
    }
    enum Failure:Error {
        case ownerRetired
        case noVideoDeclaration
        case videoTerminal(reason:String,confirmed:Bool,transient:Bool,status:Int?)
        case audioTerminal(reason:SharedRelayStartupExecution.AudioRecoveryReason,status:Int?,receipt:SharedAudioAttemptReceipt)
    }

    /// The actual common Mac-derived pre-native transaction. Both platform
    /// callers lend ONE media owner, exact catalog and native presentation
    /// callbacks. All route/precheck tasks, recovery budgets, declaration
    /// replacement, same-listener audio rounds and final prepared grant are
    /// decided here. The native adapters do not repeat these decisions.
    func execute(recovery:SharedReferenceDASHRecoveryOwner,initialDirectURL:URL?,initialExcludedVideo:Set<URL>,
        relaySessionID:String,metricsID:String,deadline:Double,
        ownerCurrent:@escaping @MainActor @Sendable(MacDeclaredPlaybackPlan)->Bool,
        foregroundProof:@escaping @MainActor ()->Bool,securityOwner:@escaping @Sendable ()->Bool,
        nativeOwner:@escaping @MainActor (MPVStableVideoRangeRelay)->SharedAudioRecoveryVideoRetention.Owner?,
        onPlanCommit:@escaping @MainActor (MacDeclaredPlaybackPlan,MacDeclaredPlaybackPlan)->Bool,
        onRound:@escaping @MainActor (SharedReferenceDASHPreparation)->Void,
        onRelay:@escaping @MainActor (MPVStableVideoRangeRelay?)->Void,
        onVideoFailures:@escaping @MainActor (Set<URL>)->Void) async throws ->PreparedRound {
        let outcome = try await executeInternal(recovery:recovery,initialDirectURL:initialDirectURL,
            initialExcludedVideo:initialExcludedVideo,relaySessionID:relaySessionID,metricsID:metricsID,
            deadline:deadline,allowAudioOverlap:false,ownerCurrent:ownerCurrent,foregroundProof:foregroundProof,
            securityOwner:securityOwner,nativeOwner:nativeOwner,onPlanCommit:onPlanCommit,
            onRound:onRound,onRelay:onRelay,onVideoFailures:onVideoFailures)
        switch outcome {
        case .prepared(let prepared):return prepared
        case .videoReadyAwaitingAudio:throw Failure.ownerRetired
        }
    }

    func executeAllowingAudioOverlap(recovery:SharedReferenceDASHRecoveryOwner,initialDirectURL:URL?,initialExcludedVideo:Set<URL>,
        relaySessionID:String,metricsID:String,deadline:Double,
        ownerCurrent:@escaping @MainActor @Sendable(MacDeclaredPlaybackPlan)->Bool,
        foregroundProof:@escaping @MainActor ()->Bool,securityOwner:@escaping @Sendable ()->Bool,
        nativeOwner:@escaping @MainActor (MPVStableVideoRangeRelay)->SharedAudioRecoveryVideoRetention.Owner?,
        onPlanCommit:@escaping @MainActor (MacDeclaredPlaybackPlan,MacDeclaredPlaybackPlan)->Bool,
        onRound:@escaping @MainActor (SharedReferenceDASHPreparation)->Void,
        onRelay:@escaping @MainActor (MPVStableVideoRangeRelay?)->Void,
        onVideoFailures:@escaping @MainActor (Set<URL>)->Void) async throws ->ExecutionOutcome {
        try await executeInternal(recovery:recovery,initialDirectURL:initialDirectURL,
            initialExcludedVideo:initialExcludedVideo,relaySessionID:relaySessionID,metricsID:metricsID,
            deadline:deadline,allowAudioOverlap:true,ownerCurrent:ownerCurrent,foregroundProof:foregroundProof,
            securityOwner:securityOwner,nativeOwner:nativeOwner,onPlanCommit:onPlanCommit,
            onRound:onRound,onRelay:onRelay,onVideoFailures:onVideoFailures)
    }

    private func executeInternal(recovery:SharedReferenceDASHRecoveryOwner,initialDirectURL:URL?,initialExcludedVideo:Set<URL>,
        relaySessionID:String,metricsID:String,deadline:Double,allowAudioOverlap:Bool,
        ownerCurrent:@escaping @MainActor @Sendable(MacDeclaredPlaybackPlan)->Bool,
        foregroundProof:@escaping @MainActor ()->Bool,securityOwner:@escaping @Sendable ()->Bool,
        nativeOwner:@escaping @MainActor (MPVStableVideoRangeRelay)->SharedAudioRecoveryVideoRetention.Owner?,
        onPlanCommit:@escaping @MainActor (MacDeclaredPlaybackPlan,MacDeclaredPlaybackPlan)->Bool,
        onRound:@escaping @MainActor (SharedReferenceDASHPreparation)->Void,
        onRelay:@escaping @MainActor (MPVStableVideoRangeRelay?)->Void,
        onVideoFailures:@escaping @MainActor (Set<URL>)->Void) async throws ->ExecutionOutcome {
        // A caller cannot convert a rejected/foreign/previously failed
        // original declaration into a direct reference seed. Initial local
        // candidates require actual relay proof, not an arbitrary loopback.
        if let initialDirectURL {
            guard BiliDeclaredMediaPolicy.acceptsRelay(initialDirectURL),
                  Self.orderedVideoCandidates(preferred:initialDirectURL,plan:plan,excluded:initialExcludedVideo).contains(initialDirectURL),
                  case .success=Self.resolveScope(plan:plan,preferred:initialDirectURL,sessionID:relaySessionID,excluded:initialExcludedVideo)
            else{retire();throw Failure.noVideoDeclaration}
        }
        var round=self,excluded=initialExcludedVideo,seedDirect=initialDirectURL
        var succeeded=false
        defer{if !succeeded{round.retire()}}
        // The adapter already started the initial Mac workers. Later exact
        // declarations use this same physical worker and route constructor.
        func replace(_ next:MacDeclaredPlaybackPlan,retained:SharedAudioRecoveryVideoRetention.Receipt?) throws {
            let previous=round,oldPlan=previous.plan
            guard !Task.isCancelled,ownerCurrent(oldPlan),let preferred=next.videoCandidates.first else{throw Failure.ownerRetired}
            if let retained,let oldRelay=previous.relay,let exactOwner=nativeOwner(oldRelay),
               let successor=previous.retainedNextRound(plan:next,receipt:retained,owner:exactOwner,ownerCurrent:ownerCurrent(oldPlan)){
                round=successor
                guard onPlanCommit(oldPlan,next),ownerCurrent(next) else{throw Failure.ownerRetired}
                onRound(successor);onRelay(oldRelay)
                guard successor.beginAudio() != nil else{throw Failure.ownerRetired}
                seedDirect=retained.localPlaybackURL
                return
            }
            // Different signature/codec or expired retained proof: terminate
            // the old actual producer first. Never transfer an old local URL.
            previous.retire();onRelay(nil)
            guard onPlanCommit(oldPlan,next),ownerCurrent(next) else{throw Failure.ownerRetired}
            let successor=SharedReferenceDASHPreparation(plan:next,mediaID:mediaID,attempt:attempt,nativeAttempt:nativeAttempt)
            round=successor;onRound(successor)
            let scope:MPVStableVideoRangeRelayScope
            switch Self.resolveScope(plan:next,preferred:preferred,sessionID:relaySessionID,excluded:excluded) {
            case .success(let approved):scope=approved
            case .failure:throw Failure.noVideoDeclaration
            }
            // Initial single-open is spent with the original declaration.
            // Every recovery attempt uses the ordinary exact Mac audio budget.
            guard successor.beginAudio() != nil else{throw Failure.ownerRetired}
            if MPVStableVideoRangeRelayPolicy.stored(),let primary=scope.approvedURLs.first {
                let authorization=Self.videoAuthorization(plan:next,relayScope:scope,preferred:primary,
                    foregroundProof:foregroundProof(),securityOwner:securityOwner)
                if let created=try? Self.makeRelay(scope:scope,metricsID:metricsID,authorization:authorization) {
                    onRelay(created)
                    guard successor.beginVideo(created) != nil else{created.stop();throw Failure.ownerRetired}
                    seedDirect=nil;return
                }
            }
            // Local listener constructor/disabled policy isn't remote failure.
            let direct:SharedRelayStartupExecution.VideoRouteAdmission<Void>=SharedRelayStartupExecution.resolveVideo(
                localURL:nil,pinnedAnchor:nil,approvedURLs:scope.approvedURLs,evidence:[:],excludedURLs:excluded,
                isAutomaticSelection:scope.isAutomaticSelection,excludeBiliMCDN:next.networkSelection.excludeBiliMCDN,
                ownerCurrent:ownerCurrent(next),cleanAlternate:{nil})
            guard case .direct(let url)=direct else{throw Failure.noVideoDeclaration}
            seedDirect=url
        }

        while !Task.isCancelled {
            let current=round,plan=current.plan
            guard ownerCurrent(plan) else{throw Failure.ownerRetired}
            var selectedVideo=seedDirect,anchor:URL?,videoElapsed:Double?
            var earlyTicket:SharedReferenceDASHRecoveryOwner.Ticket?
            var earlyAudio:MacAudioPrecheckResult?
            if let relay=current.relay,current.videoTask != nil {
                let joined=await current.collect(observeEarlyAudio:true,ownerCurrent:{ownerCurrent(plan)},onEarlyAudio:{audio in
                    guard recovery.mayEarlyRecover(plan:plan,result:audio,
                            ownerCurrent:ownerCurrent(plan) && foregroundProof(),ordinaryJoinStarted:false,deadline:deadline),
                          let ticket=recovery.reserve(plan:plan,receipt:Self.audioReceipt(plan,audio),source:"earlyConfirmed302",
                            preferredVideoHost:relay.currentVerifiedAnchorHostForAudioPreference,ownerCurrent:ownerCurrent(plan),editingSeek:false)
                    else{return .wait}
                    earlyTicket=ticket;earlyAudio=audio
                    return .retireOwnedVideo
                })
                switch joined {
                case .cancelled:throw Failure.ownerRetired
                case .earlyAudio:break
                case .video(let result,_):
                    videoElapsed=result.elapsedMs
                    guard ownerCurrent(plan) else{throw Failure.ownerRetired}
                    let evidence=relay.startCandidateEvidenceSnapshot()
                    if relay.scope.isAutomaticSelection,plan.scope.isCurrent(),!plan.scope.isUnknown,
                       NetworkPathSnapshot.shared.networkUnavailable != true {
                        for entry in evidence.values where entry.disposition == .confirmedUnplayable && entry.reason=="disallowedRedirect" {
                            MPVVideoRedirectHostAvoidance.shared.markAvoided(host:entry.url.host,scope:plan.scope,ttl:180)
                            if result.url==nil {
                                PlaybackCDNRouteHealthStore.shared.record(url:entry.url,scope:plan.scope,succeeded:false,isStartup:true,
                                    slowStartup:false,startupMilliseconds:entry.elapsedMilliseconds,nativeVideoLegToFirstObservedBodyMilliseconds:nil)
                            }
                        }
                    }
                    if result.url==nil {
                        let failed=Set(evidence.values.filter{$0.disposition == .confirmedUnplayable}.map(\.url))
                        excluded.formUnion(failed);onVideoFailures(failed)
                    }
                    let admission=current.resolveVideo(local:result.url,excluded:excluded,ownerCurrent:ownerCurrent(plan),cleanAlternate:{
                        guard let alternate=plan.sameQualityCleanRedirectAlternative(excludingFailedURLs:excluded),
                              recovery.catalog.isCurrentSelection(alternate),let url=alternate.videoCandidates.first else{return nil}
                        return .init(payload:alternate,url:url)
                    })
                    switch admission {
                    case .ready(let local):
                        guard let exact=relay.pinnedDeclaredVideoURL(for:local) else{throw Failure.ownerRetired}
                        selectedVideo=local;anchor=exact
                    case .direct(let declared):
                        // An owned parked audio initializer may still be running through this
                        // loopback relay. Preserve the live audio-only listener instead of closing
                        // it so `serveExperimentalAudio` can still serve the verified audio leg.
                        if allowAudioOverlap && current.hasOpenAudioReservation && relay.isAliveForAudioOnly {
                            selectedVideo=declared
                        } else if current.hasOpenAudioReservation {
                            let audioResult=await current.awaitOwnedAudio(ownerCurrent:{ownerCurrent(plan)})
                            guard ownerCurrent(plan) else{throw Failure.ownerRetired}
                            if audioResult?.openAudioProof != nil && relay.isAliveForAudioOnly {
                                selectedVideo=declared
                            } else {
                                relay.stop();onRelay(nil);selectedVideo=declared
                            }
                        } else {
                            guard ownerCurrent(plan) else{throw Failure.ownerRetired}
                            relay.stop();onRelay(nil);selectedVideo=declared
                        }
                    case .sameQualityAlternate(let alternate,_,_):
                        current.log("sameQualityDeclaredVideoAlternate",round:current.roundNumber)
                        try replace(alternate,retained:nil);continue
                    case .terminal(let terminal):
                        throw Failure.videoTerminal(reason:terminal.reason,confirmed:terminal.hasCurrentConfirmedCoverage,
                            transient:terminal.hasCurrentTransient,status:terminal.rejection?.statusCode)
                    case .stale:throw Failure.ownerRetired
                    }
                }
            }else if let relay=current.relay,let local=seedDirect {
                // A retained exact declaration has no second video task.
                anchor=relay.pinnedDeclaredVideoURL(for:local)
            }
            if allowAudioOverlap, earlyAudio == nil, current.completedAudio == nil,
               let audioTask = current.audioTask, let video = selectedVideo {
                var finalVideo = video
                var finalAnchor = anchor
                if let pin = finalAnchor, let relay = current.relay, relay.pinnedDeclaredVideoURL(for: finalVideo) != pin {
                    let evidence = relay.startCandidateEvidenceSnapshot()
                    let direct: SharedRelayStartupExecution.VideoRouteAdmission<Void> = SharedRelayStartupExecution.resolveVideo(
                        localURL: finalVideo, pinnedAnchor: nil, approvedURLs: relay.scope.approvedURLs, evidence: evidence,
                        excludedURLs: excluded, isAutomaticSelection: relay.scope.isAutomaticSelection,
                        excludeBiliMCDN: plan.networkSelection.excludeBiliMCDN, ownerCurrent: ownerCurrent(plan), cleanAlternate: { nil })
                    guard case .direct(let raw) = direct else { throw Failure.ownerRetired }
                    relay.stop(); onRelay(nil); finalVideo = raw; finalAnchor = nil
                }
                let retainedRelay: MPVStableVideoRangeRelay?
                if finalAnchor != nil {
                    retainedRelay = current.relay
                } else if let r = current.relay, current.hasOpenAudioReservation, r.isAliveForAudioOnly {
                    retainedRelay = r
                } else {
                    if let r = current.relay { r.stop(); onRelay(nil) }
                    retainedRelay = nil
                }
                succeeded = true
                return .videoReadyAwaitingAudio(.init(
                    owner: current, video: finalVideo, relay: retainedRelay,
                    anchor: finalAnchor, videoElapsedMs: videoElapsed, audioTask: audioTask))
            }
            let checked:MacAudioPrecheckResult
            if let earlyAudio{checked=earlyAudio}
            else{
                guard let actual=await current.awaitOwnedAudio(ownerCurrent:{ownerCurrent(plan)}) else{throw Failure.ownerRetired}
                checked=actual
            }
            let receipt=Self.audioReceipt(plan,checked)
            let ticket:SharedReferenceDASHRecoveryOwner.Ticket
            if let earlyTicket {
                ticket=earlyTicket
            }else {
                guard let video=selectedVideo else{throw Failure.noVideoDeclaration}
                // If listener authority vanished during audio wait, do not
                // submit dead localhost; exact current raw route may survive.
                if let pin=anchor,let relay=current.relay,relay.pinnedDeclaredVideoURL(for:video) != pin {
                    let evidence=relay.startCandidateEvidenceSnapshot()
                    let direct:SharedRelayStartupExecution.VideoRouteAdmission<Void>=SharedRelayStartupExecution.resolveVideo(
                        localURL:video,pinnedAnchor:nil,approvedURLs:relay.scope.approvedURLs,evidence:evidence,
                        excludedURLs:excluded,isAutomaticSelection:relay.scope.isAutomaticSelection,
                        excludeBiliMCDN:plan.networkSelection.excludeBiliMCDN,ownerCurrent:ownerCurrent(plan),cleanAlternate:{nil})
                    guard case .direct(let raw)=direct else{throw Failure.ownerRetired}
                    checked.openAudioProof?.discard();relay.stop();onRelay(nil);selectedVideo=raw;anchor=nil
                }
                guard let selectedVideo else{throw Failure.noVideoDeclaration}
                let admission=current.prepare(video:selectedVideo,receipt:receipt,ownerCurrent:ownerCurrent(plan))
                // Exactly one common observed route-health update. A good
                // backup may still prove the primary's failure; native
                // adapters must not write a second divergent score.
                if ownerCurrent(plan),plan.scope.isCurrent(),!plan.scope.isUnknown,
                   NetworkPathSnapshot.shared.networkUnavailable != true {
                    if case .stale=admission {}else{
                        for (host,why) in checked.transportFailures {
                            MPVExternalAudioHostAvoidance.shared.markAvoided(host:host,scope:plan.scope,reason:why,isConfirmedTransportFailure:true)
                        }
                        for redirected in receipt.confirmedRedirectFailures {
                            MPVExternalAudioHostAvoidance.shared.markAvoided(host:redirected.host,scope:plan.scope,reason:"redirectDenied302",isConfirmedTransportFailure:false,ttl:180)
                        }
                    }
                }
                switch admission {
                case .submit(let selection):
                    let retainedRelay: MPVStableVideoRangeRelay?
                    if anchor != nil {
                        retainedRelay = current.relay
                    } else if let r = current.relay, checked.openAudioProof != nil, r.isAliveForAudioOnly {
                        retainedRelay = r
                    } else {
                        if let r = current.relay { r.stop(); onRelay(nil) }
                        retainedRelay = nil
                    }
                    succeeded=true
                    return .prepared(.init(owner:current,selection:selection,audio:checked,receipt:receipt,
                        relay:retainedRelay,anchor:anchor,videoElapsedMs:videoElapsed))
                case .stale:throw Failure.ownerRetired
                case .recoverAudio(let reason):
                    let source:String
                    switch reason {
                    case .confirmedExhausted:source="precheck"
                    case .transientUnavailable:source="precheckTransientUnavailable"
                    case .noAdmissibleCandidate:source="precheckNoAdmissibleCandidate"
                    }
                    guard let reserved=recovery.reserve(plan:plan,receipt:receipt,source:source,
                        preferredVideoHost:current.relay?.currentVerifiedTransferHost ?? current.relay?.currentVerifiedAnchorHostForAudioPreference,
                        ownerCurrent:ownerCurrent(plan),editingSeek:false) else{
                        throw Failure.audioTerminal(reason:reason,status:checked.outcome.lastFailedStatusCode,receipt:receipt)
                    }
                    ticket=reserved
                }
            }
            let mayRetain:Bool
            switch ticket.action{case .compatible:mayRetain=true;default:mayRetain=false}
            let relay=mayRetain ? current.relay:nil
            let hold=relay.flatMap(nativeOwner)
            // The Mac strategy retires a fresh-signed declaration before the
            // one exact refresh. A compatible round may keep only its verified
            // live listener; old audio proof is never reused as a new track.
            if !mayRetain {current.retire();onRelay(nil)}
            let next=try await recovery.resolve(ticket,relay:relay,nativeOwner:hold,currentRound:current.roundNumber,
                ownerCurrent:{ownerCurrent(plan)})
            try replace(next.plan,retained:next.retainedVideo)
        }
        throw Failure.ownerRetired
    }
    func retire() {
        guard !retired,!spent else{return}
        retired=true;prepared=nil
        let disposedAudio=completedAudio ?? completedAudioBox?.value
        disposedAudio?.outcome.backupProbeLease?.dispose();disposedAudio?.openAudioProof?.discard();completedAudio=nil
        completedAudioBox=nil;completedVideoBox=nil
        audioTask?.cancel();videoTask?.cancel();relay?.stop()
    }
    func log(_ phase:String,round:Int,extra:[String:Any]=[:]) {
        var row:[String:Any]=["event":"referenceDASHPreparation","backend":"macReferenceShared",
            "phase":phase,"mediaGeneration":mediaID.uuidString,"nativeAttemptID":attempt.uuidString,
            "logicalProducerID":producerID.uuidString,"audioRound":round]
        if case .mobile(let generation)=nativeAttempt{row["nativeGeneration"]=generation}
        row.merge(extra){_,new in new}
        MacPlaybackDiagLogger.write(row)
    }
}

/// A confirmed-demand bridge from the authoritative Catalog result to the
/// actual first native attempt. The same `SharedReferenceDASHPreparation`
/// executes and owns both producers; this is a one-shot ownership carrier,
/// not a second retrieval/route/backend policy. The coordinator retains it
/// until native transfer or explicit retirement.
@MainActor final class SharedReferenceEarlyDASHReservation {
    struct Claim {
        let round:SharedReferenceDASHPreparation
        let relay:MPVStableVideoRangeRelay?
        let initialDirectURL:URL?
        let deadline:Double
        let relaySessionID:String
        let openAudioReservation:MPVStableVideoRangeRelay.OpenAudioReservation?
        let audioPresentation:MacReadyAudioHandoffPolicy.PendingForegroundAdmission?
        let audioAuthorization:SharedForegroundAudioAuthorization?
    }
    private enum State:Equatable {case pending,claimed,transferred,retired}
    private nonisolated final class ForegroundObservation:@unchecked Sendable {
        private let token:NSObjectProtocol
        init(name:Notification.Name,retired:@escaping @Sendable()->Void){
            token=NotificationCenter.default.addObserver(forName:name,object:nil,queue:.main){_ in retired()}
        }
        deinit{NotificationCenter.default.removeObserver(token)}
    }
    private var state:State = .pending
    private var foregroundObservation:ForegroundObservation?
    private var claim:Claim?
    private var ownedRound:SharedReferenceDASHPreparation?
    let mediaID:UUID
    let nativeGeneration:Int
    private let securityOwner:@Sendable ()->Bool
    var needsInitialAdmission:Bool {state == .pending || state == .claimed}
    private init(claim:Claim,mediaID:UUID,generation:Int,securityOwner:@escaping @Sendable()->Bool){
        self.claim=claim;self.ownedRound=claim.round;self.mediaID=mediaID;nativeGeneration=generation;self.securityOwner=securityOwner
    }
    nonisolated final class OffMainLaunch:@unchecked Sendable {
        fileprivate struct Payload {
            let plan:MacDeclaredPlaybackPlan
            let mediaID:UUID
            let nativeGeneration:Int
            let attempt:UUID
            let producerID:UUID
            let nativeAttempt:MPVDirectVideoOpenReceipt.Attempt
            let securityOwner:@Sendable ()->Bool
            let audioTask:Task<MacAudioPrecheckResult,Never>
            let completedAudioBox:CompletedPreparationValueBox<MacAudioPrecheckResult>
            let videoTask:Task<SharedRelayStartupExecution.Result,Never>?
            let completedVideoBox:CompletedPreparationValueBox<SharedRelayStartupExecution.Result>?
            let relay:MPVStableVideoRangeRelay?
            let initialDirectURL:URL?
            let deadline:Double
            let relaySessionID:String
            let openAudioReservation:MPVStableVideoRangeRelay.OpenAudioReservation?
            let audioPresentation:MacReadyAudioHandoffPolicy.PendingForegroundAdmission?
            let audioAuthorization:SharedForegroundAudioAuthorization?
            let hasOpenAudioReservation:Bool
        }
        private enum Phase {
            case running(Payload)
            case adopted
            case retired
        }
        private struct State {
            var phase:Phase
            var retirementObserver:NSObjectProtocol?
        }
        private let state:OSAllocatedUnfairLock<State>
        let mediaID:UUID
        let nativeGeneration:Int
        var isRunning:Bool {
            state.withLockUnchecked {
                if case .running = $0.phase { return true }
                return false
            }
        }
        private init(payload:Payload) {
            self.mediaID=payload.mediaID
            self.nativeGeneration=payload.nativeGeneration
            self.state=OSAllocatedUnfairLock(initialState:State(phase:.running(payload),retirementObserver:nil))
        }
        deinit { retire() }
        private static func log(_ phase:String,mediaID:UUID,attempt:UUID,producerID:UUID,nativeAttempt:MPVDirectVideoOpenReceipt.Attempt,extra:[String:Any]=[:]) {
            var row:[String:Any]=["event":"referenceDASHPreparation","backend":"macReferenceShared",
                "phase":phase,"mediaGeneration":mediaID.uuidString,"nativeAttemptID":attempt.uuidString,
                "logicalProducerID":producerID.uuidString,"audioRound":1,"offMain":true]
            if case .mobile(let generation)=nativeAttempt{row["nativeGeneration"]=generation}
            row.merge(extra){_,new in new}
            MacPlaybackDiagLogger.write(row)
        }
        fileprivate struct Bootstrap {
            let scope: MPVStableVideoRangeRelayScope
            let sessionID: String
            let attempt: UUID
            let nativeAttempt: MPVDirectVideoOpenReceipt.Attempt
            let deadline: Double
            let relay: MPVStableVideoRangeRelay?
            let reservation: MPVStableVideoRangeRelay.OpenAudioReservation?
            let presentation: MacReadyAudioHandoffPolicy.PendingForegroundAdmission?
            let audioAuthorization: SharedForegroundAudioAuthorization?
            let reservedOwnerCount: Int
        }

        fileprivate static func prepareBootstrap(
            plan: MacDeclaredPlaybackPlan,
            nativeGeneration: Int,
            foregroundProof: Bool,
            securityOwner: @escaping @Sendable () -> Bool,
            ownerCurrent: Bool,
            foregroundRetirement: Notification.Name?,
            debugRelayFactory: ((MPVStableVideoRangeRelayScope, MPVVideoOpenRangeHandoff.Authorization?) throws -> MPVStableVideoRangeRelay)?
        ) -> Bootstrap? {
            guard nativeGeneration == 1, ownerCurrent, securityOwner(), plan.scope.isCurrent(), plan.networkSelection == .current(),
                  let manifest = plan.manualManifest, manifest.cid > 0, PlayURLMediaExpiration.isReusable(expirationDate: manifest.expiresAt),
                  plan.networkSelection.isAutomatic, plan.expectsExternalAudio, plan.variant.videoStream != nil,
                  MPVStableVideoRangeRelayPolicy.stored(), let preferred = plan.videoCandidates.first else { return nil }
            let attempt = UUID(), nativeAttempt = MPVDirectVideoOpenReceipt.Attempt.mobile(nativeGeneration)
            // This is exactly the actual iOS first prepare's session identity, not
            // a temporary probe key. It is checked again on take/adoption.
            let sessionID = "\(manifest.bvid)-\(nativeGeneration)"
            guard case .success(let scope) = SharedReferenceDASHPreparation.resolveScope(
                plan: plan, preferred: preferred, sessionID: sessionID, excluded: []) else { return nil }
            let started = CACurrentMediaTime()
            let deadline = started + Double(MPVStableVideoRangeRelayPolicy.preflightTimeoutNanoseconds) / 1_000_000_000
            let auth = SharedReferenceDASHPreparation.videoAuthorization(
                plan: plan, relayScope: scope, preferred: scope.approvedURLs.first ?? preferred,
                foregroundProof: foregroundProof, securityOwner: securityOwner)
            let relay: MPVStableVideoRangeRelay?
            do {
                #if DEBUG
                if let debugRelayFactory { relay = try debugRelayFactory(scope, auth) }
                else { relay = try SharedReferenceDASHPreparation.makeRelay(scope: scope, metricsID: manifest.bvid, authorization: auth) }
                #else
                relay = try SharedReferenceDASHPreparation.makeRelay(scope: scope, metricsID: manifest.bvid, authorization: auth)
                #endif
            } catch { relay = nil }
            var reservation: MPVStableVideoRangeRelay.OpenAudioReservation?
            var presentation: MacReadyAudioHandoffPolicy.PendingForegroundAdmission?
            var audioAuth: SharedForegroundAudioAuthorization?
            var reservedOwnerCount = 0
            if let relay {
                let owners = SharedReferenceDASHPreparation.openAudioOwners(
                    plan: plan, scope: relay.scope, attempt: nativeAttempt, foregroundProof: foregroundProof, chainClean: true)
                if !owners.isEmpty {
                    let token = MacReadyAudioHandoffPolicy.PendingForegroundAdmission(
                        requiresPresentationReady: true, retirementNotification: foregroundRetirement)
                    if let offer = relay.reserveOpenAudioInitializations(owners: owners, isCurrentOwner: securityOwner, isCurrentAdmission: {
                        token.isCurrent && securityOwner() && plan.scope.isCurrent() && plan.networkSelection == .current() &&
                        MPVVideoOpenRangeHandoff.permitsPath(scope: plan.scope, selection: plan.networkSelection)
                    }, enabled: true) {
                        reservation = offer; presentation = token; reservedOwnerCount = owners.count
                        audioAuth = SharedForegroundAudioAuthorization(securityOwner: securityOwner, startupAdmission: {
                            token.permitsConsumption && securityOwner() && plan.scope.isCurrent() && plan.networkSelection == .current() &&
                            PlayURLMediaExpiration.isReusable(expirationDate: manifest.expiresAt) &&
                            MPVVideoOpenRangeHandoff.permitsPath(scope: plan.scope, selection: plan.networkSelection)
                        })
                    } else { token.retire() }
                }
            }
            return Bootstrap(
                scope: scope, sessionID: sessionID, attempt: attempt, nativeAttempt: nativeAttempt,
                deadline: deadline, relay: relay, reservation: reservation, presentation: presentation,
                audioAuthorization: audioAuth, reservedOwnerCount: reservedOwnerCount)
        }

        static func start(plan:MacDeclaredPlaybackPlan,mediaID:UUID,nativeGeneration:Int=1,foregroundProof:Bool,
            securityOwner:@escaping @Sendable ()->Bool,ownerCurrent:@escaping @Sendable ()->Bool,
            foregroundRetirement:Notification.Name?=nil,
            debugConfigureSession:(@Sendable (URLSessionConfiguration)->Void)?=nil,
            debugRelayFactory:(@Sendable (MPVStableVideoRangeRelayScope,MPVVideoOpenRangeHandoff.Authorization?)throws->MPVStableVideoRangeRelay)?=nil)->OffMainLaunch? {
            guard let bootstrap = prepareBootstrap(
                plan: plan, nativeGeneration: nativeGeneration, foregroundProof: foregroundProof,
                securityOwner: securityOwner, ownerCurrent: ownerCurrent(),
                foregroundRetirement: foregroundRetirement, debugRelayFactory: debugRelayFactory)
            else { return nil }
            let producerID = UUID()
            var direct: URL?
            if bootstrap.relay != nil {
                if bootstrap.reservedOwnerCount > 0 {
                    log("openAudioReserved",mediaID:mediaID,attempt:bootstrap.attempt,producerID:producerID,
                        nativeAttempt:bootstrap.nativeAttempt,extra:["reservedCount":bootstrap.reservedOwnerCount,"beforeNativeAdapter":true])
                }
            } else {
                guard ownerCurrent(),securityOwner(),let primary=bootstrap.scope.approvedURLs.first,
                      BiliDeclaredMediaPolicy.acceptsRelay(primary),
                      SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(primary,excludeBiliMCDN:plan.networkSelection.excludeBiliMCDN)
                else { return nil }
                direct = primary
            }
            guard ownerCurrent(),securityOwner() else {
                bootstrap.presentation?.retire(); _ = bootstrap.reservation?.freeze(deferredWinner: nil); bootstrap.relay?.stop(); return nil
            }
            let openAudio:SharedReferenceDASHPreparation.OpenAudio? = if let relay=bootstrap.relay,let reservation=bootstrap.reservation {(relay,reservation)}else{nil}
            let audioBox=CompletedPreparationValueBox<MacAudioPrecheckResult>()
            let audioTask=Task.detached(priority:.userInitiated) {
                let result=await MacAudioPrecheckAdapter.run(plan,mediaID:mediaID,attempt:bootstrap.attempt,audioRound:1,
                    verifiedWinnerOrigin:nil,compatiblePlan:nil,compatibleAuthorization:nil,
                    openAudio:openAudio,nativeAttempt:bootstrap.nativeAttempt,overlapsVideoLoad:true,
                    debugConfigureSession:debugConfigureSession)
                audioBox.store(result)
                return result
            }
            log("audioProducerStarted",mediaID:mediaID,attempt:bootstrap.attempt,producerID:producerID,nativeAttempt:bootstrap.nativeAttempt,
                extra:["budgetMs":Int(1000*(openAudio != nil ? MPVAudioStartupPrecheck.overlapSingleOpenRound1BudgetSeconds:MPVAudioStartupPrecheck.budgetSeconds))])
            let videoTask:Task<SharedRelayStartupExecution.Result,Never>?
            let videoBox:CompletedPreparationValueBox<SharedRelayStartupExecution.Result>?
            if let relay=bootstrap.relay {
                let scheduledAt=CACurrentMediaTime()
                let box=CompletedPreparationValueBox<SharedRelayStartupExecution.Result>()
                videoTask=Task.detached(priority:.userInitiated) {
                    let result=await SharedRelayStartupExecution.run(
                        scheduledAt:scheduledAt,start:{try await relay.start()},stop:{relay.stop()})
                    box.store(result)
                    return result
                }
                videoBox=box
                log("videoProducerStarted",mediaID:mediaID,attempt:bootstrap.attempt,producerID:producerID,nativeAttempt:bootstrap.nativeAttempt)
            }else{videoTask=nil;videoBox=nil}
            let payload=Payload(plan:plan,mediaID:mediaID,nativeGeneration:nativeGeneration,attempt:bootstrap.attempt,producerID:producerID,
                nativeAttempt:bootstrap.nativeAttempt,securityOwner:securityOwner,audioTask:audioTask,completedAudioBox:audioBox,
                videoTask:videoTask,completedVideoBox:videoBox,relay:bootstrap.relay,
                initialDirectURL:direct,deadline:bootstrap.deadline,relaySessionID:bootstrap.sessionID,openAudioReservation:bootstrap.reservation,
                audioPresentation:bootstrap.presentation,audioAuthorization:bootstrap.audioAuthorization,hasOpenAudioReservation:openAudio != nil)
            let launch=OffMainLaunch(payload:payload)
            if let foregroundRetirement {
                let observer=NotificationCenter.default.addObserver(forName:foregroundRetirement,object:nil,queue:nil){[weak launch] _ in
                    launch?.retire()
                }
                let keep=launch.state.withLockUnchecked { s -> Bool in
                    if case .running = s.phase { s.retirementObserver=observer; return true }
                    return false
                }
                if !keep { NotificationCenter.default.removeObserver(observer) }
            }
            guard ownerCurrent(),securityOwner() else{
                launch.retire();return nil
            }
            log("catalogReadyReservation",mediaID:mediaID,attempt:bootstrap.attempt,producerID:producerID,nativeAttempt:bootstrap.nativeAttempt,
                extra:["beforeNativeAdapter":true])
            return launch
        }
        func retire() {
            let tornDown:(Payload?,NSObjectProtocol?)=state.withLockUnchecked { s in
                let obs=s.retirementObserver;s.retirementObserver=nil
                switch s.phase {
                case .running(let payload):
                    s.phase = .retired
                    return (payload,obs)
                case .adopted,.retired:
                    return (nil,obs)
                }
            }
            if let obs=tornDown.1 { NotificationCenter.default.removeObserver(obs) }
            if let payload=tornDown.0 {
                payload.audioPresentation?.retire()
                _=payload.openAudioReservation?.freeze(deferredWinner:nil)
                payload.audioTask.cancel()
                payload.videoTask?.cancel()
                payload.relay?.stop()
            }
        }
        fileprivate func takeForAdoption()->Payload? {
            let taken:(Payload?,NSObjectProtocol?)=state.withLockUnchecked { s in
                let obs=s.retirementObserver;s.retirementObserver=nil
                switch s.phase {
                case .running(let payload):
                    s.phase = .adopted
                    return (payload,obs)
                case .adopted,.retired:
                    return (nil,obs)
                }
            }
            if let obs=taken.1 { NotificationCenter.default.removeObserver(obs) }
            return taken.0
        }
    }

    static func adoptOffMainLaunch(_ launch:OffMainLaunch,ownerCurrent:Bool,
        foregroundRetirement:Notification.Name?=nil,
        onForegroundRetired:(@MainActor @Sendable ()->Void)?=nil)->SharedReferenceEarlyDASHReservation? {
        guard ownerCurrent else{launch.retire();return nil}
        guard let payload=launch.takeForAdoption() else{return nil}
        guard ownerCurrent,payload.securityOwner(),payload.plan.scope.isCurrent(),
              payload.plan.networkSelection == .current(),
              let manifest=payload.plan.manualManifest,manifest.cid>0,
              PlayURLMediaExpiration.isReusable(expirationDate:manifest.expiresAt) else {
            payload.audioPresentation?.retire()
            _=payload.openAudioReservation?.freeze(deferredWinner:nil)
            payload.audioTask.cancel()
            payload.videoTask?.cancel()
            payload.relay?.stop()
            return nil
        }
        let round=SharedReferenceDASHPreparation(adoptingPlan:payload.plan,mediaID:payload.mediaID,attempt:payload.attempt,
            nativeAttempt:payload.nativeAttempt,producerID:payload.producerID,audioTask:payload.audioTask,
            completedAudioBox:payload.completedAudioBox,videoTask:payload.videoTask,
            completedVideoBox:payload.completedVideoBox,relay:payload.relay,hasOpenAudioReservation:payload.hasOpenAudioReservation)
        let claim=Claim(round:round,relay:payload.relay,initialDirectURL:payload.initialDirectURL,deadline:payload.deadline,
            relaySessionID:payload.relaySessionID,openAudioReservation:payload.openAudioReservation,
            audioPresentation:payload.audioPresentation,audioAuthorization:payload.audioAuthorization)
        let reservationOwner=Self(claim:claim,mediaID:payload.mediaID,generation:payload.nativeGeneration,securityOwner:payload.securityOwner)
        reservationOwner.attachForegroundRetirement(foregroundRetirement,onForegroundRetired:onForegroundRetired)
        return reservationOwner
    }

    private func attachForegroundRetirement(
        _ foregroundRetirement: Notification.Name?,
        onForegroundRetired: (@MainActor @Sendable () -> Void)?
    ) {
        guard let foregroundRetirement else { return }
        foregroundObservation = ForegroundObservation(name: foregroundRetirement) { [weak self] in
            MainActor.assumeIsolated {
                if self?.retireForForegroundInactive() == true { onForegroundRetired?() }
            }
        }
    }

    /// Start only a confirmed foreground *demand* with an authoritative exact
    /// declaration. `nativeGeneration=1` is a real reservation for a new MPV
    /// engine: its actual first prepare must adopt the matching generation.
    /// No prediction, cache warmup, speculative endpoint or extra media task.
    static func start(plan:MacDeclaredPlaybackPlan,mediaID:UUID,nativeGeneration:Int=1,foregroundProof:Bool,
        securityOwner:@escaping @Sendable()->Bool,ownerCurrent:Bool,foregroundRetirement:Notification.Name?=nil,
        onForegroundRetired:(@MainActor @Sendable ()->Void)?=nil,
        debugConfigureSession:(@Sendable(URLSessionConfiguration)->Void)?=nil,
        debugRelayFactory:((MPVStableVideoRangeRelayScope,MPVVideoOpenRangeHandoff.Authorization?)throws->MPVStableVideoRangeRelay)?=nil)->SharedReferenceEarlyDASHReservation? {
        guard let bootstrap = OffMainLaunch.prepareBootstrap(
            plan: plan, nativeGeneration: nativeGeneration, foregroundProof: foregroundProof,
            securityOwner: securityOwner, ownerCurrent: ownerCurrent,
            foregroundRetirement: foregroundRetirement, debugRelayFactory: debugRelayFactory)
        else { return nil }
        let round=SharedReferenceDASHPreparation(plan:plan,mediaID:mediaID,attempt:bootstrap.attempt,nativeAttempt:bootstrap.nativeAttempt)
        var direct:URL?
        if bootstrap.relay != nil {
            if bootstrap.reservedOwnerCount > 0 {
                round.log("openAudioReserved",round:1,extra:["reservedCount":bootstrap.reservedOwnerCount,"beforeNativeAdapter":true])
            }
        }else{
            let admission:SharedRelayStartupExecution.VideoRouteAdmission<Void>=SharedRelayStartupExecution.resolveVideo(localURL:nil,pinnedAnchor:nil,
                approvedURLs:bootstrap.scope.approvedURLs,evidence:[:],excludedURLs:[],isAutomaticSelection:bootstrap.scope.isAutomaticSelection,
                excludeBiliMCDN:plan.networkSelection.excludeBiliMCDN,ownerCurrent:ownerCurrent && securityOwner(),cleanAlternate:{nil})
            guard case .direct(let url)=admission else{return nil};direct=url
        }
        let openAudio:SharedReferenceDASHPreparation.OpenAudio? = if let relay=bootstrap.relay,let reservation=bootstrap.reservation {(relay,reservation)}else{nil}
        guard round.beginAudio(openAudio:openAudio,overlapsVideoLoad:true,debugConfigureSession:debugConfigureSession) != nil else{round.retire();bootstrap.relay?.stop();bootstrap.presentation?.retire();return nil}
        if let relay=bootstrap.relay,round.beginVideo(relay)==nil {round.retire();relay.stop();bootstrap.presentation?.retire();return nil}
        let claim=Claim(round:round,relay:bootstrap.relay,initialDirectURL:direct,deadline:bootstrap.deadline,relaySessionID:bootstrap.sessionID,
            openAudioReservation:bootstrap.reservation,audioPresentation:bootstrap.presentation,audioAuthorization:bootstrap.audioAuthorization)
        round.log("catalogReadyReservation",round:1,extra:["beforeNativeAdapter":true])
        let reservationOwner=Self(claim:claim,mediaID:mediaID,generation:nativeGeneration,securityOwner:securityOwner)
        reservationOwner.attachForegroundRetirement(foregroundRetirement,onForegroundRetired:onForegroundRetired)
        return reservationOwner
    }
    func take(plan:MacDeclaredPlaybackPlan,generation:Int,ownerCurrent:Bool)->Claim? {
        guard state == .pending,let claim,generation==nativeGeneration,ownerCurrent,securityOwner(),
              claim.round.nativeAttempt == .mobile(generation),claim.round.mediaID==mediaID,
              claim.relaySessionID=="\(plan.manualManifest?.bvid ?? "")-\(generation)",
              MacEarlyAudioRefreshOwnership.matchesPreparedPlan(claim.round.plan,plan,compatibility:plan.usesAudioCompatibilityFallback)
        else{return nil}
        state = .claimed
        claim.round.log("nativeAdapterAdoptedReservation",round:claim.round.roundNumber)
        return claim
    }
    /// A strict same-owner compatible recovery successor remains under the
    /// same logical owner's cancellation, even after the pending wrapper was consumed.
    func replaceOwnedRound(_ round:SharedReferenceDASHPreparation){
        guard state == .claimed,round.mediaID==mediaID,round.nativeAttempt == .mobile(nativeGeneration) else{return}
        ownedRound=round
    }
    func markNativeTransferred(_ round:SharedReferenceDASHPreparation)->Bool {
        guard state == .claimed,ownedRound===round,securityOwner() else{return false}
        state = .transferred;foregroundObservation=nil;claim=nil;ownedRound=nil
        return true
    }
    @discardableResult func retireForForegroundInactive()->Bool {
        switch state {
        case .pending:
            return retireBeforeNativeTransfer()
        case .claimed:
            foregroundObservation=nil
            claim?.audioPresentation?.retire()
            _=claim?.openAudioReservation?.freeze(deferredWinner:nil)
            claim?.relay?.discardVideoStartupHandoff()
            return false
        case .transferred,.retired:
            return false
        }
    }
    @discardableResult func retireBeforeNativeTransfer()->Bool {
        guard state == .pending || state == .claimed else{return false}
        state = .retired;foregroundObservation=nil;claim?.audioPresentation?.retire();ownedRound?.retire();ownedRound=nil;claim=nil
        return true
    }
    func retire(){_ = retireBeforeNativeTransfer()}
}
