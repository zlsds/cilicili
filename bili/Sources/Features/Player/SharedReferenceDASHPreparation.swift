import Foundation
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
    static func isColdDemand(entry:PlaybackLoadEntryIntent,cache:String,source:StartupPlayURLRequestSource,
        response:MacStartupResponseOrigin,completedAt:Double,tap:StartupTapIntent,bvid:String,cid:Int,
        requestedCID:Int?=nil,consumedSearchReceipt:Bool=false)->Bool {
        coldDemandDisposition(entry:entry,cache:cache,source:source,response:response,completedAt:completedAt,
            tap:tap,bvid:bvid,cid:cid,requestedCID:requestedCID,consumedSearchReceipt:consumedSearchReceipt) == .admitted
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
    static func permitsOpenForegroundReservation(surface:MacStartupSurfaceAdmissionState,
        appActive:Bool,keyWindow:Bool,windowVisible:Bool,viewVisible:Bool,retirementObserved:Bool)->Bool {
        surface == .ready && appActive && keyWindow && windowVisible && viewVisible && retirementObserved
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
        private let lock=NSLock()
        private var pending=true
        func retire(){lock.withLock{pending=false}}
        var isCurrent:Bool{lock.withLock{pending}}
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
            isInitialRound:audioRound==1,allowsAggressiveBudget:true)
        let diagnosticOwner:SharedAudioTerminalEvidence.ProbePlan.Owner
        switch nativeAttempt {
        case .mobile(let generation)?:diagnosticOwner = .mobile(generation)
        case .desktop(let id)?:diagnosticOwner = .desktop(id)
        case nil:diagnosticOwner = .desktop(attempt)
        }
        let diagnosticProbePlan=SharedAudioTerminalEvidence.ProbePlan(owner:diagnosticOwner,
            admitted:Set(plan.audioCandidates),networkEpoch:capturedScope.networkGeneration)
        var outcome=await MPVAudioStartupPrecheck.run(runnableURLs:plan.audioCandidates,knownFailedURLs:plan.knownFailedAudioCandidates,initialRoundBudget:openAudio != nil ? roundBudget:nil,firstByteEvidence:firstByteEvidence,sameTrackBackupURLs:sameTrackBackupURLs,ownedSession:session,scopeValidator:{capturedScope.isCurrent() && plan.networkSelection == .current()},excludeBiliMCDN:plan.networkSelection.excludeBiliMCDN,
            verifiedWinnerOrigin:retainPrefix ? verifiedWinnerOrigin:nil,compatibleHedge:hedge,
            preferDeferredPrimaryForOpenAudio:openAudio != nil,probe:{url in
            evidence.begin(url)
            let rawDeclared=[plan.variant.audioStream?.baseURL].compactMap{$0}+(plan.variant.audioStream?.backupURL ?? [])
            let index=plan.audioCandidates.firstIndex(of:url) ?? -1
            if let openAudio,let observation=await openAudio.relay.runOpenAudioCandidate(
                openAudio.reservation,source:url,requiredBytes:plan.audioProbePrefixBytes,deadlineAt:roundBudget.deadlineAt) {
                let detail=MacAudioCandidateDiagnostics.ProbeDetail.openInitialization(
                    elapsedMs:observation.elapsedMs,status:observation.status,bytes:observation.bytes,phase:observation.phase,
                    headerMs:observation.headerValidatedMs,initializerMs:observation.initializerVerifiedMs)
                evidence.finish(url,observation.disposition,detail:detail)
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
nonisolated enum MacPlaybackDiagLogger{
    private static let queue=DispatchQueue(label:"cc.bili.mac.diaglog",qos:.utility)
    private static let isoFormatter:ISO8601DateFormatter={let f=ISO8601DateFormatter();f.formatOptions=[.withInternetDateTime,.withFractionalSeconds];return f}()
    static let logURL:URL={
        let dir=URL(fileURLWithPath:NSHomeDirectory(),isDirectory:true).appendingPathComponent("Library/Logs/CiliciliDev",isDirectory:true)
        return dir.appendingPathComponent("playback-diag.jsonl")
    }()
    static func write(_ payload:[String:Any]){
        guard let snapshot=MacImmutableDiagSnapshot.capture(payload,at:Date()) else{return}
        queue.async{
            guard let data=snapshot.encodeJSONData(timestampFormatter:isoFormatter) else{return}
            let dir=logURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
            var line=data;line.append(0x0A)
            if let handle=try? FileHandle(forWritingTo:logURL){
                try? handle.seekToEnd();try? handle.write(contentsOf:line);try? handle.close()
            }else{
                try? line.write(to:logURL,options:.atomic)
            }
        }
    }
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
    let producerID=UUID()
    private(set) var audioTask:Task<MacAudioPrecheckResult,Never>?
    private(set) var videoTask:Task<SharedRelayStartupExecution.Result,Never>?
    private(set) var relay:MPVStableVideoRangeRelay?
    private var prepared: (selection:Selection, anchor:URL?)?
    private var completedAudio:MacAudioPrecheckResult?
    private var spent=false
    private var retired=false

    init(plan:MacDeclaredPlaybackPlan,mediaID:UUID,attempt:UUID,nativeAttempt:MPVDirectVideoOpenReceipt.Attempt) {
        self.plan=plan;self.mediaID=mediaID;self.attempt=attempt;self.nativeAttempt=nativeAttempt
    }

    /// Exact Mac candidate ordering and route cap; never generate new addresses.
    nonisolated static func orderedVideoCandidates(preferred:URL,plan:MacDeclaredPlaybackPlan,excluded:Set<URL>)->[URL] {
        guard let stream=plan.variant.videoStream else{return []}
        return orderedVideoCandidates(preferred:preferred,planned:plan.networkSelection.isAutomatic ? plan.videoCandidates : plan.videoCandidates.filter{$0==preferred},
            stream:stream,excluded:excluded,excludeBiliMCDN:plan.networkSelection.excludeBiliMCDN)
    }
    nonisolated static func orderedVideoCandidates(preferred:URL,planned:[URL],stream:DASHStream,excluded:Set<URL>,excludeBiliMCDN:Bool)->[URL] {
        let declared=Set(([URL(string:stream.baseURL)].compactMap{$0}+stream.backupPlayURLs))
        let eligible=([preferred]+planned).removingDuplicates().filter {
            declared.contains($0) && !excluded.contains($0) && BiliDeclaredMediaPolicy.acceptsRelay($0)
                && SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0,excludeBiliMCDN:excludeBiliMCDN)
        }
        return Array(eligible.prefix(min(3,planned.count)))
    }

    func beginAudio(round:Int=1,verifiedWinnerOrigin:HLSVerifiedStartupPrefix.MacWinnerOrigin?=nil,
                    compatiblePlan:MacDeclaredPlaybackPlan?=nil,compatibleAuthorization:(@Sendable ()->Bool)?=nil,
                    openAudio:OpenAudio?=nil,debugConfigureSession:(@Sendable(URLSessionConfiguration)->Void)?=nil)->Task<MacAudioPrecheckResult,Never>? {
        guard !retired,!spent else{return nil}
        if let audioTask {return audioTask}
        let plan=self.plan,mediaID=self.mediaID,attempt=self.attempt,nativeAttempt=self.nativeAttempt
        let task=Task.detached(priority:.userInitiated) {
            await MacAudioPrecheckAdapter.run(plan,mediaID:mediaID,attempt:attempt,audioRound:round,
                verifiedWinnerOrigin:verifiedWinnerOrigin,compatiblePlan:compatiblePlan,
                compatibleAuthorization:compatibleAuthorization,openAudio:openAudio,nativeAttempt:nativeAttempt,debugConfigureSession:debugConfigureSession)
        }
        audioTask=task
        log("audioProducerStarted",round:round,extra:["budgetMs":Int(1000*(openAudio != nil && round==1 ? MPVAudioStartupPrecheck.singleOpenRound1BudgetSeconds:MPVAudioStartupPrecheck.budgetSeconds))])
        return task
    }
    func beginVideo(_ relay:MPVStableVideoRangeRelay)->Task<SharedRelayStartupExecution.Result,Never>? {
        guard !retired,!spent else{return nil}
        if let videoTask{return self.relay===relay ? videoTask:nil}
        self.relay=relay
        let task=SharedRelayStartupExecution.launch(start:{try await relay.start()},stop:{relay.stop()})
        videoTask=task
        log("videoProducerStarted",round:1)
        return task
    }
    func collect(observeEarlyAudio:Bool,ownerCurrent:()->Bool,
                 onEarlyAudio:@MainActor (MacAudioPrecheckResult)->SharedRelayStartupExecution.EarlyAudioAction) async
        ->SharedRelayStartupExecution.Joined<MacAudioPrecheckResult> {
        guard !retired,!spent,ownerCurrent(),let videoTask,let relay else{return .cancelled}
        // Mac reference observes only an authorized early exact terminal
        // recovery handler; no blanket cancellation from an audio timeout.
        let result=await SharedRelayStartupExecution.collect(video:videoTask,
            audio:observeEarlyAudio ? audioTask:nil,boundary:.videoAdmissionFirst,
            stopOwnedVideo:{relay.stop()},onEarlyAudio:onEarlyAudio)
        guard !retired,!spent,!Task.isCancelled,ownerCurrent() else {return .cancelled}
        if case .video(_,let audio)=result,let audio {completedAudio=audio}
        log("videoJoin",round:1)
        return result
    }
    func awaitOwnedAudio(ownerCurrent:()->Bool) async ->MacAudioPrecheckResult? {
        guard !retired,!spent,ownerCurrent(),let audioTask else{return nil}
        if let completedAudio{return completedAudio}
        let result=await withTaskCancellationHandler{await audioTask.value}onCancel:{audioTask.cancel()}
        guard !retired,!spent,!Task.isCancelled,ownerCurrent() else{
            result.outcome.backupProbeLease?.dispose();result.openAudioProof?.discard();return nil
        }
        completedAudio=result
        log("audioWorkerReady",round:1,extra:["observedProbeCount":result.outcome.probedCount,
            "exactDenied302Count":result.exactDenied302URLs.count])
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
    /// Compute the actual same-input Mac final admission once. The adapter can
    /// attach local audio proof or stage the native layer, but cannot alter
    /// the signed selection or consume the grant twice.
    func prepare(video:URL,receipt:SharedAudioAttemptReceipt,ownerCurrent:Bool)->AudioAdmission {
        guard !retired,!spent,prepared==nil,ownerCurrent,let completedAudio,
              receipt==Self.audioReceipt(plan,completedAudio) else{return .stale}
        let anchor=relay?.pinnedDeclaredVideoURL(for:video)
        if anchor==nil,!plan.videoCandidates.contains(video) {return .stale}
        let result=SharedRelayStartupExecution.admitPreparation(video:video,ownerCurrent:ownerCurrent,
            audio:.prechecked(completedAudio.outcome,receipt:receipt))
        if let selection=result.selection {
            prepared=(selection,anchor)
            log("preparedGrant",round:1)
        }
        return result
    }
    func take(selection:Selection,ownerCurrent:Bool,actualRelay:MPVStableVideoRangeRelay?)->Bool {
        guard !retired,!spent,ownerCurrent,let prepared,
              prepared.selection.video==selection.video,prepared.selection.audioFiles==selection.audioFiles,
              prepared.selection.fallbackAudio==selection.fallbackAudio,
              prepared.selection.deferredInitialPrimary==selection.deferredInitialPrimary else{return false}
        if let anchor=prepared.anchor {
            guard let relay,self.relay===actualRelay,
                relay.pinnedDeclaredVideoURL(for:selection.video)==anchor else{return false}
        }
        spent=true;self.prepared=nil;completedAudio=nil
        log("nativeSubmitGrantTaken",round:1)
        return true
    }
    func takeNative(video:URL,firstAudio:URL?,fallback:[URL]?,deferred:URL?,ownerCurrent:Bool,
                    actualRelay:MPVStableVideoRangeRelay?)->Bool {
        guard let prepared,prepared.selection.video==video,prepared.selection.audioFiles.first==firstAudio,
              prepared.selection.fallbackAudio==fallback,prepared.selection.deferredInitialPrimary==deferred else{return false}
        return take(selection:prepared.selection,ownerCurrent:ownerCurrent,actualRelay:actualRelay)
    }
    func retire() {
        guard !retired,!spent else{return}
        retired=true;prepared=nil
        completedAudio?.outcome.backupProbeLease?.dispose();completedAudio?.openAudioProof?.discard();completedAudio=nil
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
