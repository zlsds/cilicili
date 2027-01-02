import Foundation
import QuartzCore
import SwiftUI

/// The original experiment owns one startup budget and one exact video.
nonisolated enum MacExperimentalAudioRecoveryPolicy {
    enum LateProofDecision:Equatable {case local(URL),direct,retire}
    /// One nonblocking take. On miss, release the exact existing reservation
    /// before a raw command can start. Revoked owners never get a raw fallback.
    static func resolveLateProof(authorized:()->Bool,take:()->URL?,discard:()->Void)->LateProofDecision {
        guard authorized() else{discard();return .retire}
        let token=take()
        guard authorized() else{discard();return .retire}
        if let token{return .local(token)}
        discard()
        return authorized() ? .direct:.retire
    }

    enum LateNativeAdmission:String,Sendable {
        case carry,rawLocalDisabled,rawLocalUnavailable,retiredOwner
    }
    /// Native queue consumes the SAME effective production/debug policy as
    /// the producer and enqueue gate. A local-only refusal is not a media
    /// failure; keep the original signed route under its security fence.
    static func lateNativeAdmission(exactOwner:Bool,authorized:Bool,localAllowed:Bool,
        enabled:Bool=MPVAudioStartupPrecheck.readyAudioHandoffEnabled)->LateNativeAdmission {
        guard exactOwner,authorized else{return .retiredOwner}
        guard enabled else{return .rawLocalDisabled}
        return localAllowed ? .carry:.rawLocalUnavailable
    }

    enum FailureOrigin:Equatable,Sendable { case localAudio, unclassified }
    static func permitsSubmission(now:DispatchTime,deadline:DispatchTime?,authorized:Bool)->Bool {
        authorized && (deadline.map{now<$0} ?? true)
    }
    /// Raw miss still fences exact security ownership; only an admitted local
    /// experiment/rebuild owns the C3 time cap. Each native event re-evaluates
    /// the live predicates rather than caching its first submission result.
    static func permitsStartup(now:DispatchTime,deadline:DispatchTime?,
        rawOwner:(()->Bool)?,localTrial:(()->Bool)?)->Bool {
        guard rawOwner?() ?? true else{return false}
        guard let localTrial else{return true}
        return permitsSubmission(now:now,deadline:deadline,authorized:localTrial())
    }
    /// A prospective local proof is not an active startup trial. Only an
    /// admitted local command or the already retired raw rebuild owns the cap.
    static func ownsStartupFence(rawRebuild:Bool,localTrial:Bool)->Bool{rawRebuild || localTrial}
    static func permitsRawExhaustion(now:DispatchTime,deadline:DispatchTime?,authorized:Bool,
        noLocalAttachment:Bool,noLocalCommand:Bool,noAcceptedLocal:Bool,noPending:Bool,
        exactReceipt:SharedAudioAttemptReceipt?,endedBeforeAudio:Bool)->Bool{
        guard let deadline,now<deadline,authorized,noLocalAttachment,noLocalCommand,noAcceptedLocal,noPending,
              !endedBeforeAudio,let exactReceipt,exactReceipt.hasExhaustedEligible,
              !exactReceipt.admittedURLs.isEmpty,!exactReceipt.nativeSubmittedURLs.isEmpty,
              exactReceipt.nativeSubmittedURLs.isSubset(of:exactReceipt.nativeTerminalFailures) else{return false}
        return true
    }
    /// Only supported exact seek commands are translated to a fresh owned
    /// ordinary startup after an already accepted audio-only route expires.
    static func seekTarget(args:[String],position:Double?,duration:Double?)->Double?{
        guard args.count==3,args[0]=="seek",let value=Double(args[1]),value.isFinite else{return nil}
        let resolved:Double
        switch args[2]{
        case "absolute+exact":resolved=value
        case "relative+exact":guard let position,position.isFinite,position>=0 else{return nil};resolved=position+value
        default:return nil
        }
        guard resolved.isFinite else{return nil}
        return max(0,min(resolved,duration.flatMap{$0.isFinite && $0>0 ? $0:nil} ?? Double.greatestFiniteMagnitude))
    }
    static func permitsRebuild(origin:FailureOrigin,fileLoaded:Bool,pathMatches:Bool,
        healthyVideo:Bool,ended:Bool,authorized:Bool,now:DispatchTime,deadline:DispatchTime)->Bool {
        origin == .localAudio && fileLoaded && pathMatches && healthyVideo && !ended &&
            permitsSubmission(now:now,deadline:deadline,authorized:authorized)
    }
}

nonisolated enum MacMPVStartupOptions {
    static func shaderCacheDirectory(fileManager: FileManager = .default) -> URL? {
        guard let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let directory = caches.appendingPathComponent("mpv-shader-cache", isDirectory: true)
        if !fileManager.fileExists(atPath: directory.path) {
            try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        return fileManager.fileExists(atPath: directory.path) ? directory : nil
    }

    static func requiredOptions(
        forceHardwareDecode: Bool,
        initiallyPaused: Bool,
        demuxerBuffer:MPVDemuxerBufferConfiguration?=nil
    ) -> [(String, String)] {
        [
            ("config", "no"),
            ("vo", "gpu-next"),
            ("gpu-api", "vulkan"),
            ("gpu-context", "moltenvk"),
            ("target-colorspace-hint", "yes"),
            ("hwdec", forceHardwareDecode ? "videotoolbox" : "auto"),
            ("ao", "coreaudio"),
            ("ytdl", "no"),
            ("load-scripts", "no"),
            ("input-default-bindings", "no"),
            ("input-vo-keyboard", "no"),
            ("osc", "no"),
            ("terminal", "no"),
            ("idle", "yes"),
            ("keep-open", "yes"),
            ("tls-verify", "yes"),
            ("pause", initiallyPaused ? "yes" : "no"),
        ] + MPVDemuxerBufferPolicy.startupOptions(configuration:demuxerBuffer)
    }

    static func shaderCacheOptions(directory: URL? = Self.shaderCacheDirectory()) -> [(String, String)] {
        guard let directory else { return [] }
        return [("gpu-shader-cache", "yes"), ("gpu-shader-cache-dir", directory.path)]
    }
}

/// Queue-bound, privacy-safe native evidence. Candidate addresses are only used
/// for an exact in-memory index and never appear in the serialized event.
nonisolated struct MacNativeAudioEvidence: Sendable {
    enum Phase:String,Sendable {case syncLoadSubmitted,loadfileSubmitted,fileLoaded,attachSubmitted,abortRequested,commandReply,verifiedReady,retryDecision,retirementCompleted,experimentalLocalSubmitted,experimentalLocalReply,experimentalLocalRetirement,experimentalLocalVerified,experimentalLateTake,audioTerminalEvidenceV1}
    let phase:Phase
    let audioRound:Int
    let candidateIndex:Int?
    let commandID:UInt64?
    let rc:Int32?
    let abortRequested:Bool?
    var roundMs:Double
    let commandMs:Double?
    let selected:Bool?
    let exactFilename:Bool?
    let selectedReceiptCandidateIndex:Int?
    let sampleRate:Double?
    var pendingObservations:[String:Double] = [:]
    var terminalEvidence:[String:String]?=nil
    var lateProofDisposition:String?=nil
    var lateProofTokenTransferred:Bool?=nil
    var abortReason:String?=nil
    var audioRelayByteProgress:String?=nil
    var audioRelayPhase:String?=nil
    var audioRelayRequestCount:Int?=nil
    var audioRelayFirstChunkBytes:Int?=nil
    var audioRelayDeliveredBytes:Int64?=nil
    var audioRelayFirstByteMs:Double?=nil
    var audioRelayLastByteMs:Double?=nil
    static func index(of raw:String?,in ordered:[URL])->Int? {
        guard let raw,let url=URL(string:raw) else{return nil}
        return ordered.removingDuplicates().firstIndex(of:url)
    }
    static func selectedReceiptIndex(of raw:String?,in ordered:[URL],selected:Bool?,receipt:SharedAudioAttemptReceipt?)->Int? {
        guard selected == true,let raw,let url=URL(string:raw),let receipt,receipt.isValid,
              receipt.nativeSubmittedURLs.contains(url) else{return nil}
        return index(of:raw,in:ordered)
    }
    var payload:[String:Any] {
        var r:[String:Any]=["phase":phase.rawValue,"audioRound":audioRound,"roundMs":roundMs]
        if let candidateIndex{r["candidateIndex"]=candidateIndex};if let commandID{r["commandID"]=commandID}
        if let rc{r["nativeRC"]=rc};if let abortRequested{r["abortRequested"]=abortRequested}
        if let commandMs{r["commandMs"]=commandMs};if let selected{r["audioSelected"]=selected}
        if let exactFilename{r["exactFilenameMatch"]=exactFilename};if let sampleRate{r["decodedSampleRate"]=sampleRate}
        if let selectedReceiptCandidateIndex {r["selectedReceiptCandidateIndex"]=selectedReceiptCandidateIndex}
        for (key,value) in pendingObservations { r[key]=value }
        if let lateProofDisposition{r["lateProofDisposition"]=lateProofDisposition}
        if let lateProofTokenTransferred{r["lateProofTokenTransferred"]=lateProofTokenTransferred}
        if let abortReason{r["abortReason"]=abortReason}
        if let audioRelayByteProgress{r["audioRelayByteProgress"]=audioRelayByteProgress}
        if let audioRelayPhase{r["audioRelayPhase"]=audioRelayPhase}
        if let audioRelayRequestCount{r["audioRelayRequestCount"]=audioRelayRequestCount}
        if let audioRelayFirstChunkBytes{r["audioRelayFirstChunkBytes"]=audioRelayFirstChunkBytes}
        if let audioRelayDeliveredBytes{r["audioRelayDeliveredBytes"]=audioRelayDeliveredBytes}
        if let audioRelayFirstByteMs{r["audioRelayFirstByteMs"]=audioRelayFirstByteMs}
        if let audioRelayLastByteMs{r["audioRelayLastByteMs"]=audioRelayLastByteMs}
        return r
    }
}

/// First observed native queue boundaries, not transport/decode timestamps.
nonisolated struct MacNativeStartupMilestones: Sendable {
    enum Boundary: String, Sendable {
        case startFile = "nativeFirstStartFileMs", loadfileAck = "nativeAsyncLoadfileAckMs"
        case fileLoaded = "nativeQueueFileLoadedMs", restart = "nativeQueueRestartMs"
        case videoReconfig = "nativeFirstVideoReconfigMs", audioReconfig = "nativeFirstAudioReconfigMs"
        case cacheEnter = "nativeCacheStallEnterMs", cacheExit = "nativeCacheStallExitMs"
    }
    let attemptID: UUID?
    private var times:[Boundary:Double]=[:]
    private var ackRC:Int32?
    var directSingleDURLMilestones: MacDirectSingleDURLMilestones?
    var audioPostVerifyTiming: MacAudioPostVerifyTiming?
    init(attemptID: UUID? = nil) {
        self.attemptID = attemptID
    }
    mutating func record(_ boundary:Boundary,at:Double,rc:Int32?=nil) {
        guard at.isFinite,at>=0,times[boundary]==nil,
            boundary != .cacheExit || times[.cacheEnter] != nil else{return}
        times[boundary]=at
        if boundary == .loadfileAck {ackRC=rc}
        if boundary == .startFile, directSingleDURLMilestones?.startFileAt == nil {
            directSingleDURLMilestones?.startFileAt = at
        } else if boundary == .fileLoaded, directSingleDURLMilestones?.fileLoadedAt == nil {
            directSingleDURLMilestones?.fileLoadedAt = at
        } else if boundary == .restart, directSingleDURLMilestones?.restartAt == nil {
            directSingleDURLMilestones?.restartAt = at
        }
    }
    @discardableResult
    mutating func recordDirectSingleDURLDemuxCache(at: Double, attemptID: UUID?, sawRestart: Bool) -> Bool {
        if let bound = self.attemptID, attemptID != bound { return false }
        return directSingleDURLMilestones?.recordFirstDemuxCache(
            at: at,
            attemptID: attemptID,
            sawRestart: sawRestart
        ) ?? false
    }
    func fields(
        tapAt:Double,
        expectedAttemptID: UUID? = nil,
        expectedRouteKind: String? = nil
    )->[String:String] {
        guard tapAt.isFinite else{return [:]}
        if let expectedAttemptID, let attemptID, attemptID != expectedAttemptID {
            return [:]
        }
        var result:[String:String]=[:]
        for (boundary,at) in times where at>=tapAt {
            result[boundary.rawValue]=String(format:"%.1f",(at-tapAt)*1000)
        }
        if result[Boundary.loadfileAck.rawValue] != nil,let ackRC {result["nativeAsyncLoadfileAckRC"]=String(ackRC)}
        if let directSingleDURLMilestones,
           directSingleDURLMilestones.matches(
               attemptID: expectedAttemptID ?? attemptID,
               expectedRouteKind: expectedRouteKind
           ) {
            for (k, v) in directSingleDURLMilestones.evidenceFields(tapAt: tapAt) {
                result[k] = v
            }
        }
        if let audioPostVerifyTiming {
            for (k, v) in audioPostVerifyTiming.evidenceFields(tapAt: tapAt) {
                result[k] = v
            }
        }
        return result
    }
    /// Only fixed categories leave the native backend; arbitrary strings,
    /// including any URL returned by a property, become unknown.
    static func container(_ raw:String?)->String{
        let parts=Set((raw ?? "").lowercased().split(separator:",").map(String.init))
        if !parts.isDisjoint(with:["mov","mp4","m4a","3gp","3g2","mj2"]){return "isobmff"}
        for kind in ["flv","matroska","webm","mpegts","avi","mpeg"] where parts.contains(kind){return kind}
        return "unknown"
    }
    static func videoCodec(_ raw:String?)->String{
        let codec=raw?.lowercased() ?? ""
        if let family=VideoCodecFamily(storageToken:codec){return family.storageToken}
        return ["vp8","vp9","mpeg4","mpeg2video"].contains(codec) ? codec:"unknown"
    }
    static func audioCodec(_ raw:String?)->String{
        let codec=raw?.lowercased() ?? ""
        if codec.hasPrefix("pcm_"){return "pcm"}
        return ["aac","alac","flac","mp3","ac3","eac3","opus","vorbis"].contains(codec) ? codec:"unknown"
    }
}

#if canImport(Libmpv)
import Libmpv

/// One request, one mpv_handle: events cannot be assigned to a subsequent media generation.
/// A single serial queue per window ensures the prior handle releases its surface before a new
/// handle touches that surface. The production route owner supplies validated URLs/headers.
nonisolated final class MacMPVBackend: @unchecked Sendable {
    /// One exact ready-only local attachment (not another player). Its lease and
    /// route stay alive until the owned native handle is actually retired.
    struct ExperimentalAudioAttachment:Sendable {
        let token:URL
        let raw:URL
        let owner:MPVAudioRelayBindingExperiment.Owner
        let lease:HLSVerifiedStartupPrefix.MacWinnerLease
        let relay:MPVStableVideoRangeRelay
        let authorization:@Sendable ()->Bool
        var openRawAuthorization:(@Sendable ()->Bool)?=nil
        func discard(){lease.discard();relay.discardExperimentalAudioRoute(for:owner)}
    }
    /// Transfer only an existing bound reservation and its producer. The
    /// native queue consumes this optional proposal exactly once at FILE_LOADED.
    struct ExperimentalAudioLateTake:Sendable {
        let raw:URL
        let owner:MPVAudioRelayBindingExperiment.Owner
        let lease:HLSVerifiedStartupPrefix.MacWinnerLease
        let relay:MPVStableVideoRangeRelay
        let authorization:@Sendable ()->Bool
        let preparation:Task<Void,Never>?
        var localAdmission:(@Sendable ()->Bool)?=nil
        var openRawAuthorization:(@Sendable ()->Bool)?=nil
        func discard(){
            preparation?.cancel()
            lease.discard()
            relay.discardExperimentalAudioRoute(for:owner)
        }
        func resolve()->(MacExperimentalAudioRecoveryPolicy.LateProofDecision,
                         ExperimentalAudioAttachment?,MPVStableVideoRangeRelay.ExperimentalAudioTakeDisposition?) {
            var disposition:MPVStableVideoRangeRelay.ExperimentalAudioTakeDisposition?
            let decision=MacExperimentalAudioRecoveryPolicy.resolveLateProof(authorized:authorization,
                take:{
                    guard lease.isLive,localAdmission?() ?? true else{return nil}
                    let result=relay.takeReadyExperimentalAudioResult(for:owner)
                    disposition=result.disposition
                    // An owner may resign while the ready token is taken.
                    // Drop only the local offer; raw authorization is separate.
                    guard localAdmission?() ?? true else{return nil}
                    return result.url
                },discard:{discard()})
            if case .local(let token)=decision {
                return(decision,.init(token:token,raw:raw,owner:owner,lease:lease,relay:relay,
                    authorization:authorization,openRawAuthorization:openRawAuthorization),disposition)
            }
            return(decision,nil,disposition)
        }
    }
    struct ExperimentalRawRestart:Sendable {
        let raw:URL
        let receipt:SharedAudioAttemptReceipt
        let lease:MPVAudioStartupPrecheck.BackupProbeLease?
        let deadline:DispatchTime
        var openRawAuthorization:(@Sendable ()->Bool)?=nil
    }
    struct ExperimentalPlaybackRetirement:Sendable {
        let owner:MPVAudioRelayBindingExperiment.Owner
        let target:Double
        let paused:Bool
        let muted:Bool?
    }
    enum Update: Sendable { case loaded(MacNativeStartupMilestones?), restart(MacNativeStartupMilestones?), advancing(Double), qualifiedVideoAdvancing(Double), ended, closed, audioExhausted(SharedAudioAttemptReceipt,UUID?), failed(Int32, HLSBridgeFailureReason), audioReady(String, URL?, Bool), audioTrying(String,URL?), audioFailed(String,String),
        experimentalAudioRetired(ExperimentalRawRestart),experimentalAudioUnavailable,
        experimentalPlaybackRetired(ExperimentalPlaybackRetirement) }
    typealias Handler = @Sendable (UUID,Update) -> Void
    typealias StartupTimingObserver = @Sendable (UUID,StartupTiming) -> Void
    typealias AudioEvidenceObserver = @Sendable (UUID,MacNativeAudioEvidence) -> Void
    typealias AudioPostVerifyObserver = @Sendable (UUID,MacAudioPostVerifyTiming) -> Void
    /// Actual queue-side monotonic boundaries; not decoder output or presentation.
    struct StartupTiming:Sendable{
        var queueEnteredAt:Double
        var priorDestroyDoneAt,createBeginAt,createDoneAt,initBeginAt,initDoneAt,loadfileCallAt,loadfileReturnAt:Double?
        var loadfileRC:Int32?
        var lateAudioAdmission:MacExperimentalAudioRecoveryPolicy.LateNativeAdmission?
        func fields(tapAt:Double)->[String:String]{
            let samples:[(String,Double?)]=[
                ("nativeQueueEnterMs",queueEnteredAt),("nativePriorDestroyDoneMs",priorDestroyDoneAt),
                ("nativeCreateBeginMs",createBeginAt),("nativeCreateDoneMs",createDoneAt),
                ("nativeInitBeginMs",initBeginAt),("nativeInitDoneMs",initDoneAt),
                ("nativeLoadfileCallMs",loadfileCallAt),("nativeLoadfileReturnMs",loadfileReturnAt)]
            var result:[String:String]=[:]
            for (key,value) in samples {
                if let value,value.isFinite,tapAt.isFinite,value>=tapAt{
                    result[key]=String(format:"%.1f",(value-tapAt)*1000)
                }
            }
            if let loadfileRC{result["nativeLoadfileRC"]=String(loadfileRC)}
            if let lateAudioAdmission{result["nativeLateAudioAdmission"]=lateAudioAdmission.rawValue}
            return result
        }
    }
    let queue = DispatchQueue(label:"cc.bili.mac.mpv",qos:.userInitiated)
    private var handle:OpaquePointer?
    final class SurfaceBox: @unchecked Sendable { let layer: CAMetalLayer; init(_ layer:CAMetalLayer){self.layer=layer} }
    private var surface:SurfaceBox?
    private var token:UnsafeMutableRawPointer?
    private var generation:UUID?
    private var handler:Handler?
    private var loadDeadline:DispatchWorkItem?
    private var audioStartup = SharedAudioStartupState()
    private var experimentalAudioAttachment:ExperimentalAudioAttachment?
    private var experimentalAudioLateTake:ExperimentalAudioLateTake?
    // Queue-owned originating owner fence. Retain through local retirement and
    // raw fallback; clear only on exact raw readiness or native destruction.
    private var experimentalStartupAuthorization:(@Sendable ()->Bool)?
    // A missed late proposal uses normal raw recovery and timing, but still
    // owns the exact originating security fence until native readiness.
    private var lateDirectAudioAuthorization:(@Sendable ()->Bool)?
    private func retainLateDirectAuthorization(_ authorization:@escaping @Sendable ()->Bool){
        let previous=lateDirectAudioAuthorization
        lateDirectAudioAuthorization={ (previous?() ?? true) && authorization() }
    }
    private var experimentalStartupFenced:Bool { experimentalStartupAuthorization != nil }
    private func permitsExperimentalStartup()->Bool {
        // Keep normal playback free of even a new clock read.
        guard lateDirectAudioAuthorization != nil || experimentalStartupAuthorization != nil else{return true}
        return MacExperimentalAudioRecoveryPolicy.permitsStartup(now:.now(),deadline:audioStartup.experimentalOriginalDeadline,
            rawOwner:lateDirectAudioAuthorization,localTrial:experimentalStartupAuthorization)
    }
    private var audioEvidenceObserver:AudioEvidenceObserver?
    private var audioPostVerifyObserver:AudioPostVerifyObserver?
    private var pendingAudioPostVerifyTiming:MacAudioPostVerifyTiming?
    private var observesDirectSingleDURLCache=false
    private var audioEvidenceCandidates:[URL]=[]
    private var audioEvidenceRound=0
    private var audioEvidenceStart:DispatchTime?
    private var audioEvidenceCommand:(id:UInt64,at:DispatchTime)?
    private var audioEvidenceCommandWallClock:(id:UInt64,at:Double)?
    private var audioCommandAbortReason:[UInt64:String]=[:]
    private var audioPendingEventTiming:MPVAudioPendingEventTiming?
    private var audioEvidenceSeekEpoch:UInt64 = 0
    private func beginAudioEvidence(_ declared:[URL]) {
        audioEvidenceCandidates=declared;audioEvidenceRound+=1
        audioEvidenceStart = .now();audioEvidenceCommand=nil;audioEvidenceCommandWallClock=nil
        audioCommandAbortReason.removeAll(keepingCapacity:true);audioPendingEventTiming=nil
    }
    private func audioEvidence(_ phase:MacNativeAudioEvidence.Phase,raw:String?,id:UInt64?=nil,rc:Int32?=nil,
        abort:Bool?=nil,abortReason:String?=nil,readiness:OpaquePointer?=nil)->MacNativeAudioEvidence? {
        guard audioEvidenceObserver != nil,let start=audioEvidenceStart else{return nil}
        let now=DispatchTime.now()
        func elapsed(_ from:DispatchTime)->Double {Double(now.uptimeNanoseconds-from.uptimeNanoseconds)/1e6}
        if (phase == .attachSubmitted || phase == .experimentalLocalSubmitted),let id,let rc,rc>=0{
            audioEvidenceCommand=(id,now)
            audioEvidenceCommandWallClock=(id,CACurrentMediaTime())
            if phase == .attachSubmitted,audioStartup.initialPending,let generation,raw==audioStartup.expectedURL {
                audioPendingEventTiming = .init(key:.init(attempt:.desktop(generation),seekEpoch:audioEvidenceSeekEpoch,commandID:id),submittedAt:now)
            }
        }
        let cmdMs=audioEvidenceCommand.flatMap{ id==$0.id ? elapsed($0.at):nil }
        var selected:Bool?,filename:Bool?,rate:Double?,selectedIndex:Int?
        if let h=readiness {
            selected=stringProperty(h,"current-tracks/audio/selected").map{$0=="yes"}
            let observed=stringProperty(h,"current-tracks/audio/external-filename")
            filename=raw.map{observed==$0}
            selectedIndex=MacNativeAudioEvidence.selectedReceiptIndex(of:observed,in:audioEvidenceCandidates,
                selected:selected,receipt:audioStartup.attemptReceipt)
            var sampleRate:Double=0
            if mpv_get_property(h,"audio-params/samplerate",MPV_FORMAT_DOUBLE,&sampleRate)>=0,sampleRate.isFinite,sampleRate>=0{rate=sampleRate}
        }
        var pendingFields:[String:Double]=[:]
        if phase == .commandReply,let id,let generation,audioStartup.awaitingInitial(id) {
            pendingFields=audioPendingEventTiming?.fields(for:.init(attempt:.desktop(generation),seekEpoch:audioEvidenceSeekEpoch,commandID:id)) ?? [:]
        }
        var evidence = MacNativeAudioEvidence(phase:phase,audioRound:audioEvidenceRound,candidateIndex:MacNativeAudioEvidence.index(of:raw,in:audioEvidenceCandidates),
            commandID:id,rc:rc,abortRequested:abort,roundMs:elapsed(start),commandMs:cmdMs,selected:selected,exactFilename:filename,selectedReceiptCandidateIndex:selectedIndex,sampleRate:rate,pendingObservations:pendingFields)
        if let abortReason {
            evidence.abortReason = abortReason
        } else if let id, let recorded = audioCommandAbortReason[id] {
            evidence.abortReason = recorded
        }
        let attachesRelayProgress = phase == .experimentalLocalSubmitted || phase == .experimentalLocalReply
            || phase == .experimentalLocalRetirement || phase == .experimentalLocalVerified
            || phase == .abortRequested || phase == .commandReply
        if attachesRelayProgress {
            if let experiment = experimentalAudioAttachment,
               let progress = experiment.relay.experimentalAudioByteProgressSnapshot(
                   for: experiment.owner,
                   seekEpoch: audioEvidenceSeekEpoch
               ) {
                evidence.audioRelayByteProgress = "observed"
                evidence.audioRelayPhase = progress.phase
                evidence.audioRelayRequestCount = progress.requestCount
                evidence.audioRelayFirstChunkBytes = progress.firstChunkBytes
                evidence.audioRelayDeliveredBytes = progress.totalDeliveredBytes
                if let submitClock = audioEvidenceCommandWallClock, id == nil || id == submitClock.id {
                    if let firstAt = progress.firstByteDeliveredAt, firstAt >= submitClock.at {
                        evidence.audioRelayFirstByteMs = (firstAt - submitClock.at) * 1000
                    }
                    if let lastAt = progress.lastByteDeliveredAt, lastAt >= submitClock.at {
                        evidence.audioRelayLastByteMs = (lastAt - submitClock.at) * 1000
                    }
                }
            } else {
                evidence.audioRelayByteProgress = "unknown"
            }
        }
        return evidence
    }
    private func emitAudioEvidence(_ phase:MacNativeAudioEvidence.Phase,raw:String?,id:UInt64?=nil,rc:Int32?=nil,
        abort:Bool?=nil,abortReason:String?=nil,readiness:OpaquePointer?=nil) {
        guard let observer=audioEvidenceObserver,let generation,let evidence=audioEvidence(phase,raw:raw,id:id,rc:rc,abort:abort,abortReason:abortReason,readiness:readiness) else{return}
        observer(generation,evidence)
    }
    private var allowsRetainedCompatibility=false
    private var retainedAudioToken:UUID?
    private var pausedIntent=false
    private var completionDelivered=false
    private var audioTimer:DispatchWorkItem?
    private var backupProbeLease:MPVAudioStartupPrecheck.BackupProbeLease?
    private var failureURLs=Set<String>()
    private var sawRestart=false
    private var reportedAdvancing=false
    private var startupVideoQualification=StartupDrawableQualification()
    private var observesStartupVideo=false
    private var qualifiedDrawableObserver: (@Sendable (UUID, Double, Double, Double) -> Void)?
    private var startupFileLoaded=false
    private var nativeStartupMilestones:MacNativeStartupMilestones?
    private var didReadStartupMediaSnapshot=false
    private var directVideoOnlyOpenCandidate:URL?
    private var directVideoOnlyOpenEntryID:Int64?
    private var drawableSize: CGSize?
    private var lastResizeSize = CGSize.zero
    private var resizeWork: DispatchWorkItem?
    private var cropRestoreWork: DispatchWorkItem?
    private var resizeCrop: ResizeCrop?
    /// Owned by `queue`; never reset, so it stays strictly above every per-handle C generation.
    private var speedGeneration = MPVSpeedGenerationState()
    private var activeDemuxerBufferProfile=MPVDemuxerBufferPolicy.ResourceProfile.nativeDefaults
    private var lastAppliedDemuxerCacheSecs:Int?
    private var lastAppliedDemuxerHysteresisSecs:Int?

    private struct ResizeCrop {
        let size: CGSize
        let original: String
        let temporary: String
        let previousOutputCrop: CGRect?
    }

    private struct PrewarmedHandle {
        let handle: OpaquePointer
        let surface: SurfaceBox
        var generation: UUID
        let forceHardwareDecode: Bool
        let isLocal: Bool
        let bufferProfile:MPVDemuxerBufferPolicy.ResourceProfile
        let bufferConfiguration:MPVDemuxerBufferConfiguration?
    }
    private var prewarmedHandle: PrewarmedHandle?

    private final class WakeBox: @unchecked Sendable {
        weak var owner:MacMPVBackend?
        private let lock=NSLock()
        private var pending=false
        init(_ owner:MacMPVBackend){self.owner=owner}
        func enqueue(){
            lock.lock()
            guard !pending else {lock.unlock();return}
            pending=true
            lock.unlock()
            guard let owner else {return}
            owner.queue.async {[self, weak owner] in
                lock.lock();pending=false;lock.unlock()
                // An old token's queued callback cannot drain a later handle.
                guard let owner, let token=owner.token,
                      Unmanaged<WakeBox>.fromOpaque(token).takeUnretainedValue() === self else{return}
                owner.drain()
            }
        }
    }
    // A disappearing window normally calls stop(); this fallback releases any
    // orphaned handle off-main even if SwiftUI skips onDisappear during shutdown.
    private final class Orphan: @unchecked Sendable {
        let handle:OpaquePointer?
        let token:UnsafeMutableRawPointer?
        let surface:SurfaceBox?
        init(_ h:OpaquePointer?,_ t:UnsafeMutableRawPointer?,_ s:SurfaceBox?){handle=h;token=t;surface=s}
        func dispose(){
            if let handle{mpv_set_wakeup_callback(handle,nil,nil);mpv_terminate_destroy(handle)}
            if let token{Unmanaged<WakeBox>.fromOpaque(token).release()}
            if let surface{DispatchQueue.main.async{_ = surface}}
        }
    }
    deinit {
        audioTimer?.cancel()
        loadDeadline?.cancel()
        resizeWork?.cancel()
        cropRestoreWork?.cancel()
        if handle != nil || token != nil {
            let orphan=Orphan(handle,token,surface)
            queue.async{orphan.dispose()}
        }
        if let prewarmed = prewarmedHandle {
            let orphan = Orphan(prewarmed.handle, nil, prewarmed.surface)
            queue.async { orphan.dispose() }
        }
    }

    /// Overlaps prior-handle teardown + mpv_create + mpv_initialize with
    /// concurrent relay/audio preflights on the same serial native queue.
    func prewarmHandle(layer: CAMetalLayer, forceHardwareDecode: Bool, isLocal: Bool, generation: UUID) {
        let box = SurfaceBox(layer)
        queue.async { [self, box] in
            guard self.retainedAudioToken == nil else { return }
            let bufferProfile=MPVDemuxerBufferPolicy.macResourceProfile(isLocal:isLocal)
            let bufferConfiguration=bufferProfile == .nativeDefaults ? nil:MPVDemuxerBufferPolicy.configuration(profile:bufferProfile,
                prefersConservativePlayback:PlaybackEnvironment.current.shouldPreferConservativePlayback)
            if self.handle == nil, var existing = self.prewarmedHandle,
               existing.surface.layer === box.layer,
               existing.forceHardwareDecode == forceHardwareDecode,
               existing.isLocal == isLocal,existing.bufferProfile==bufferProfile,
               existing.bufferConfiguration==bufferConfiguration
            {
                existing.generation = generation
                self.prewarmedHandle = existing
                return
            }
            destroy()
            guard isLocal || FileManager.default.isReadableFile(atPath: "/etc/ssl/cert.pem") else { return }
            guard let mpv = mpv_create() else { return }
            var wid = Int64(Int(bitPattern: Unmanaged.passUnretained(box.layer).toOpaque()))
            guard mpv_set_option(mpv, "wid", MPV_FORMAT_INT64, &wid) >= 0 else { mpv_terminate_destroy(mpv); return }
            let required = MacMPVStartupOptions.requiredOptions(
                forceHardwareDecode: forceHardwareDecode,
                initiallyPaused: true,demuxerBuffer:bufferConfiguration)
            for (k, v) in required {
                guard mpv_set_option_string(mpv, k, v) >= 0 else { mpv_terminate_destroy(mpv); return }
            }
            for (k, v) in MacMPVStartupOptions.shaderCacheOptions() {
                let status = mpv_set_option_string(mpv, k, v)
                if status < 0 { NSLog("MPV optional shader-cache option %@ rejected (%d)", k, status) }
            }
            if !isLocal {
                guard mpv_set_option_string(mpv, "tls-ca-file", "/etc/ssl/cert.pem") >= 0,
                      mpv_set_option_string(mpv, "network-timeout", MPVSharedHTTPPolicy.networkTimeoutOption) >= 0,
                      MPVSharedCommands.setStringMap(mpv, name: "stream-lavf-o", entries: MPVSharedHTTPPolicy.weakNetworkStreamLavfOptionPairs(), asOption: true) >= 0
                else { mpv_terminate_destroy(mpv); return }
            }
            guard mpv_initialize(mpv) >= 0 else { mpv_terminate_destroy(mpv); return }
            self.prewarmedHandle = PrewarmedHandle(
                handle: mpv, surface: box, generation: generation,
                forceHardwareDecode: forceHardwareDecode, isLocal: isLocal,bufferProfile:bufferProfile,
                bufferConfiguration:bufferConfiguration)
        }
    }
    func start(url:URL, audioURL:URL? = nil, fallbackAudio:[URL]? = nil, deferredInitialPrimary:URL? = nil, backupProbeLease lease:MPVAudioStartupPrecheck.BackupProbeLease? = nil, outerAudioBudgetSeconds:TimeInterval = 6.7, declaredAudio:[URL] = [], audioAttemptReceipt:SharedAudioAttemptReceipt?=nil, allowsRetainedCompatibility:Bool=false, directVideoEvidenceEligible:Bool=false, resumeTime:Double=0, paused:Bool=false, restoreControls:(rate:Double,volume:Double)?=nil, forceHardwareDecode:Bool=true, relay:MPVStableVideoRangeRelay?=nil, layer:CAMetalLayer, drawableSize:CGSize?, generation:UUID, observeStartupVideo:Bool=false, onStartupTiming:StartupTimingObserver?=nil, onAudioEvidence:AudioEvidenceObserver?=nil,onRawDrawable:(@Sendable(MacRawDrawableObservation.Sample)->Void)?=nil,onQualifiedDrawable:(@Sendable(UUID,Double,Double,Double)->Void)?=nil,experimentalAudio:ExperimentalAudioAttachment?=nil,
        absoluteAudioDeadline:DispatchTime?=nil,rawRebuildAuthorization:(@Sendable ()->Bool)?=nil,
        restoreMute:Bool?=nil,experimentalAudioLateTake:ExperimentalAudioLateTake?=nil,
        openRawAuthorization:(@Sendable ()->Bool)?=nil,isDirectSingleDURL:Bool=false,
        awaitingOverlappedAudio:Bool=false,
        onAudioPostVerify:AudioPostVerifyObserver?=nil,callback:@escaping Handler){
        let box=SurfaceBox(layer)
        queue.async {[self,box] in
            if let absoluteAudioDeadline {
                guard handle==nil,rawRebuildAuthorization?()==true,DispatchTime.now()<absoluteAudioDeadline else {
                    lease?.dispose();experimentalAudio?.discard();experimentalAudioLateTake?.discard();callback(generation,.experimentalAudioUnavailable);return
                }
            }
            var ownsExperimental=false,ownsLateTake=false
            defer{
                if !ownsExperimental{experimentalAudio?.discard()}
                if !ownsLateTake{experimentalAudioLateTake?.discard()}
            }
            var timing=onStartupTiming.map{_ in StartupTiming(queueEnteredAt:CACurrentMediaTime())}
            defer {if let timing{onStartupTiming?(generation,timing)}}
            let bufferProfile=MPVDemuxerBufferPolicy.macResourceProfile(isLocal:url.isFileURL)
            let bufferConfiguration=bufferProfile == .nativeDefaults ? nil:MPVDemuxerBufferPolicy.configuration(profile:bufferProfile,
                prefersConservativePlayback:PlaybackEnvironment.current.shouldPreferConservativePlayback)
            var adoptedPrewarm: PrewarmedHandle?
            if absoluteAudioDeadline == nil, handle == nil, let prewarmed = self.prewarmedHandle,
               prewarmed.generation == generation, prewarmed.surface.layer === box.layer,
               prewarmed.forceHardwareDecode == forceHardwareDecode, prewarmed.isLocal == url.isFileURL,
               prewarmed.bufferProfile==bufferProfile,prewarmed.bufferConfiguration==bufferConfiguration
            {
                adoptedPrewarm = prewarmed
                self.prewarmedHandle = nil
            }
            defer {
                if let unused = adoptedPrewarm {
                    mpv_terminate_destroy(unused.handle)
                    let surface = unused.surface
                    DispatchQueue.main.async { _ = surface }
                }
            }
            destroy()
            activeDemuxerBufferProfile=bufferProfile
            lastAppliedDemuxerCacheSecs=bufferConfiguration?.cacheSecs
            lastAppliedDemuxerHysteresisSecs=bufferConfiguration?.hysteresisSecs
            timing?.priorDestroyDoneAt=CACurrentMediaTime()
            self.generation=generation;self.handler=callback;self.observesStartupVideo=observeStartupVideo
            self.qualifiedDrawableObserver=onQualifiedDrawable
            self.lateDirectAudioAuthorization=openRawAuthorization
            guard openRawAuthorization?() ?? true else{
                timing?.lateAudioAdmission = .retiredOwner
                lease?.dispose();finishExperimentalAudioInconclusive();return
            }
            if let late=experimentalAudioLateTake,!late.authorization(){
                timing?.lateAudioAdmission = .retiredOwner
                lease?.dispose()
                finishExperimentalAudioInconclusive();return
            }
            // No local command yet. A rejected/expired ready-only proof is
            // simply discarded and ordinary raw startup remains unfenced.
            self.experimentalStartupAuthorization=MacExperimentalAudioRecoveryPolicy.ownsStartupFence(
                rawRebuild:absoluteAudioDeadline != nil,localTrial:false) ? rawRebuildAuthorization:nil
            self.audioPostVerifyObserver = onAudioPostVerify
            self.pendingAudioPostVerifyTiming = nil
            nativeStartupMilestones=(onStartupTiming != nil || isDirectSingleDURL)
                ? MacNativeStartupMilestones(attemptID: generation) : nil
            if isDirectSingleDURL {
                nativeStartupMilestones?.directSingleDURLMilestones = MacDirectSingleDURLMilestones(
                    routeKind: MacDirectSingleDURLMilestones.directSingleDURLRouteKind,
                    attemptID: generation
                )
                observesDirectSingleDURLCache = true
            } else {
                observesDirectSingleDURLCache = false
            }
            self.allowsRetainedCompatibility=allowsRetainedCompatibility
            self.drawableSize = drawableSize
            lastResizeSize = drawableSize ?? .zero
            // Avoid MPVKit's patched insecure TLS default. GnuTLS needs an explicit CA file.
            let isLocal=url.isFileURL
            let ownedLoopback=relay?.authorizesLocalPlaybackURL(url)==true
            guard SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(url),
                  isLocal || ((ownedLoopback || BiliDeclaredMediaPolicy.acceptsRelay(url)) && FileManager.default.isReadableFile(atPath:"/etc/ssl/cert.pem"))
            else {lease?.dispose();fail(-1,message:"invalidMediaPolicy");return}
            let proposed=[audioURL,deferredInitialPrimary].compactMap{$0}+(fallbackAudio ?? [])
            guard proposed.allSatisfy({!isLocal && BiliDeclaredMediaPolicy.acceptsRelay($0) && declaredAudio.contains($0) && SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0)}),
                  awaitingOverlappedAudio || (fallbackAudio==nil && deferredInitialPrimary==nil) || !proposed.isEmpty else{lease?.dispose();fail(-1,message:"invalidAudioPolicy");return}
            let hasDeferredPrimary=deferredInitialPrimary != nil
            self.backupProbeLease=lease
            let isResume = !isLocal && resumeTime.isFinite && resumeTime > 0.25
            if awaitingOverlappedAudio {
                audioStartup.beginAwaitingPrecheck(mediaURL:isLocal ? url.path:url.absoluteString,outerBudget:outerAudioBudgetSeconds,isResume:isResume)
            } else {
                audioStartup.begin(mediaURL:(fallbackAudio != nil || hasDeferredPrimary) ? (isLocal ? url.path:url.absoluteString):nil,
                                   primary:audioURL?.absoluteString,deferred:deferredInitialPrimary?.absoluteString,
                                   fallback:(fallbackAudio ?? []).map(\.absoluteString),outerBudget:outerAudioBudgetSeconds,
                                   isPrimary:hasDeferredPrimary || audioURL != nil,receipt:audioAttemptReceipt,isResume:isResume)
            }
            if let absoluteAudioDeadline{audioStartup.constrainExperimentalRawRebuild(to:absoluteAudioDeadline)}
            if let experiment=experimentalAudio,absoluteAudioDeadline==nil,
               MPVAudioStartupPrecheck.experimentalNativeAudioAttachmentEnabled,hasDeferredPrimary,
               deferredInitialPrimary==experiment.raw,experiment.owner.attempt == .desktop(generation),
               experiment.owner.seekEpoch==0,relay===experiment.relay,experiment.authorization(),
               experiment.relay.authorizesExperimentalAudioURL(experiment.token,for:experiment.owner) {
                self.experimentalAudioAttachment=experiment;ownsExperimental=true
            }
            if let late=experimentalAudioLateTake {
                let exactOwner = !ownsExperimental && absoluteAudioDeadline==nil && hasDeferredPrimary &&
                    deferredInitialPrimary==late.raw && late.owner.attempt == .desktop(generation) &&
                    late.owner.seekEpoch==0 && relay===late.relay
                let decision=MacExperimentalAudioRecoveryPolicy.lateNativeAdmission(exactOwner:exactOwner,
                    authorized:late.authorization(),localAllowed:late.localAdmission?() ?? true)
                timing?.lateAudioAdmission=decision
                switch decision {
                case .carry:
                    self.experimentalAudioLateTake=late;ownsLateTake=true
                case .rawLocalDisabled,.rawLocalUnavailable:
                    // No local native command was submitted. Cancel the
                    // optional proposal and preserve the exact original
                    // raw precheck/backup and ordinary timeout semantics.
                    late.discard()
                    self.retainLateDirectAuthorization(late.authorization)
                    guard permitsExperimentalStartup() else{
                        timing?.lateAudioAdmission = .retiredOwner
                        finishExperimentalAudioInconclusive();return
                    }
                case .retiredOwner:
                    late.discard();finishExperimentalAudioInconclusive();return
                }
            }
            if audioStartup.active {audioEvidenceObserver=onAudioEvidence;beginAudioEvidence(declaredAudio)}
            pausedIntent=paused
            let mpv: OpaquePointer
            if let adopted = adoptedPrewarm {
                adoptedPrewarm = nil
                let now = CACurrentMediaTime()
                timing?.createBeginAt = now
                timing?.createDoneAt = now
                timing?.initBeginAt = now
                timing?.initDoneAt = now
                mpv = adopted.handle
                handle = mpv
                self.surface = adopted.surface
                let pauseStatus = mpv_set_property_string(mpv, "pause", (paused || audioStartup.active) ? "yes" : "no")
                guard pauseStatus >= 0 else { fail(pauseStatus); return }
            } else {
                timing?.createBeginAt=CACurrentMediaTime()
                guard let created=mpv_create() else {
                    timing?.createDoneAt=CACurrentMediaTime()
                    experimentalAudioAttachment?.discard();experimentalAudioAttachment=nil
                    fail(-1,message:"mpvCreateFailed");return
                }
                timing?.createDoneAt=CACurrentMediaTime()
                mpv = created
                handle=mpv;self.surface=box
                var wid=Int64(Int(bitPattern:Unmanaged.passUnretained(box.layer).toOpaque()))
                let w=mpv_set_option(mpv,"wid",MPV_FORMAT_INT64,&wid)
                guard w>=0 else {fail(w);return}
                let required = MacMPVStartupOptions.requiredOptions(
                    forceHardwareDecode: forceHardwareDecode,
                    initiallyPaused: paused || audioStartup.active,demuxerBuffer:bufferConfiguration)
                for (k,v) in required {
                    let status=mpv_set_option_string(mpv,k,v)
                    guard status >= 0 else {fail(status);return}
                }
                // Shader cache is an optimization; an unavailable directory/option may
                // not make an otherwise valid MPV session fail to start.
                for (k,v) in MacMPVStartupOptions.shaderCacheOptions() {
                    let status=mpv_set_option_string(mpv,k,v)
                    if status < 0 { NSLog("MPV optional shader-cache option %@ rejected (%d)",k,status) }
                }
                if !isLocal {
                    let status=mpv_set_option_string(mpv,"tls-ca-file","/etc/ssl/cert.pem")
                    guard status >= 0 else {fail(status);return}
                    let timeoutStatus=mpv_set_option_string(mpv,"network-timeout",MPVSharedHTTPPolicy.networkTimeoutOption)
                    guard timeoutStatus >= 0 else {fail(timeoutStatus);return}
                    let lavfOptStatus=MPVSharedCommands.setStringMap(mpv,name:"stream-lavf-o",entries:MPVSharedHTTPPolicy.weakNetworkStreamLavfOptionPairs(),asOption:true)
                    guard lavfOptStatus >= 0 else {fail(lavfOptStatus);return}
                }
                timing?.initBeginAt=CACurrentMediaTime()
                let status=mpv_initialize(mpv)
                timing?.initDoneAt=CACurrentMediaTime()
                guard status >= 0 else {fail(status);return}
            }
            // All MPV property/ABI writes require an initialized handle. Perform one
            // restoration before loadfile (never inside the required options loop).
            if let restore=restoreControls {
                guard restore.rate.isFinite,(0.5...3).contains(restore.rate),restore.volume.isFinite else {
                    fail(-4,message:"invalid restored controls");return
                }
                let rateStatus=applyRate(restore.rate,to:mpv)
                guard rateStatus>=0 else {fail(rateStatus,message:"cannot restore playback speed");return}
                let volumeStatus=mpv_set_property_string(mpv,"volume",String(min(100,max(0,restore.volume))))
                guard volumeStatus>=0 else {fail(volumeStatus,message:"cannot restore volume");return}
            }
            if let restoreMute {
                let status=mpv_set_property_string(mpv,"mute",restoreMute ? "yes":"no")
                guard status>=0 else{fail(status);return}
            }
            let wake=Unmanaged.passRetained(WakeBox(self)).toOpaque()
            token=wake
            mpv_set_wakeup_callback(mpv,{ctx in
                guard let ctx else{return};Unmanaged<WakeBox>.fromOpaque(ctx).takeUnretainedValue().enqueue()
            },wake)
            if !isLocal {
                let lavfPropStatus=MPVSharedCommands.setStringMap(mpv,name:"stream-lavf-o",entries:MPVSharedHTTPPolicy.weakNetworkStreamLavfOptionPairs())
                guard lavfPropStatus >= 0 else {fail(lavfPropStatus);return}
                // Match the actual declared-media audio precheck profile, and
                // the iOS libmpv referrer / user-agent / header-field split.
                let referer="https://www.bilibili.com/"
                let headers=MPVSharedHTTPPolicy.mediaHeaderConfiguration(referer:referer,
                    httpHeaders:SharedPlaybackTransport.playbackHeaders(referer:referer,cookieHeader:nil))
                let referrerStatus=mpv_set_property_string(mpv,"referrer",headers.referrer ?? "")
                guard referrerStatus >= 0 else {fail(referrerStatus);return}
                if let agent=headers.userAgent {
                    let userAgentStatus=mpv_set_property_string(mpv,"user-agent",agent)
                    guard userAgentStatus >= 0 else {fail(userAgentStatus);return}
                }
                let rc=MPVSharedCommands.setStringArray(mpv,name:"http-header-fields",values:headers.headerFields)
                guard rc >= 0 else {fail(rc);return}
            }
            if deferredInitialPrimary != nil || awaitingOverlappedAudio {
                let rc=MPVSharedCommands.setStringArray(mpv,name:"audio-files",values:[]);guard rc>=0 else{fail(rc);return}
            }else if let expectedAudio=audioStartup.expectedURL {
                let rc=MPVSharedCommands.setStringArray(mpv,name:"audio-files",values:[expectedAudio]);guard rc>=0 else{fail(rc);return}
            }
            if audioStartup.active {
                let obs=mpv_observe_property(mpv,2,"audio-params/samplerate",MPV_FORMAT_DOUBLE);guard obs>=0 else{fail(obs);return}
                MPVSharedCommands.observeAdditionalAudioReadiness(mpv)
            }
            // Retry a pending resize after a cache stall clears.
            mpv_observe_property(mpv, 4, "paused-for-cache", MPV_FORMAT_FLAG)
            let eofObserver=mpv_observe_property(mpv, 5, "eof-reached", MPV_FORMAT_FLAG)
            guard eofObserver>=0 else{fail(eofObserver);return}
            // Diagnostic only: never fail playback if this observer is unavailable.
            if observesStartupVideo,mpv_observe_property(mpv,3,"time-pos",MPV_FORMAT_DOUBLE)<0{observesStartupVideo=false}
            if observesDirectSingleDURLCache,mpv_observe_property(mpv,6,"demuxer-cache-duration",MPV_FORMAT_DOUBLE)<0{observesDirectSingleDURLCache=false}
            if !isLocal,resumeTime.isFinite,resumeTime>0 {
                let rc=mpv_set_property_string(mpv,"start",String(resumeTime))
                guard rc>=0 else{fail(rc);return}
            }
            let arg=isLocal ? url.path : url.absoluteString
            if audioStartup.active{audioStartup.loadStart = .now()}
            if let late=self.experimentalAudioLateTake,!late.authorization(){
                timing?.lateAudioAdmission = .retiredOwner
                finishExperimentalAudioInconclusive();return
            }
            guard permitsExperimentalStartup() else {
                if experimentalAudioLateTake != nil || lateDirectAudioAuthorization != nil {
                    timing?.lateAudioAdmission = .retiredOwner
                }
                finishExperimentalAudioInconclusive();return
            }
            let loadfileAt=CACurrentMediaTime()
            timing?.loadfileCallAt=loadfileAt
            if let measured=box.layer as? MacMeasuredMetalLayer {
                if observesStartupVideo {
                    measured.prearmQualified(id:generation)
                }
                if let onRawDrawable {
                    measured.armRaw(id:generation,at:loadfileAt,handler:onRawDrawable)
                }
            }
            let rc=MPVSharedCommands.runCommand(mpv,["loadfile",arg,"replace"],asyncID:1)
            timing?.loadfileReturnAt=CACurrentMediaTime();timing?.loadfileRC=rc
            if audioStartup.active{emitAudioEvidence(.loadfileSubmitted,raw:nil,rc:rc)}
            if audioStartup.active,!audioStartup.initialPending,audioStartup.expectedURL != nil{emitAudioEvidence(.syncLoadSubmitted,raw:audioStartup.expectedURL,id:1,rc:rc)}
            guard rc>=0 else {fail(rc);return}
            // The empty audio-files property was already successfully applied.
            // Confirm the exact native playlist entry at START_FILE, not an
            // async submission/option failure or a local relay URL.
            if directVideoEvidenceEligible,(hasDeferredPrimary || awaitingOverlappedAudio),!isLocal,relay==nil {
                directVideoOnlyOpenCandidate=url
            }
            audioStartup.markInitialLoadSubmitted()
            let deadline=DispatchWorkItem{[weak self] in
                guard let self,self.generation == generation,self.loadDeadline != nil else{return}
                if absoluteAudioDeadline != nil {
                    // The experimental raw rebuild cannot silently get the
                    // normal additional 20s native-start timeout.
                    let delivery=(self.generation,self.handler);self.destroy()
                    if let id=delivery.0,let handler=delivery.1{handler(id,.experimentalAudioUnavailable)}
                    return
                }
                if self.audioStartup.active,(self.audioStartup.deadline != nil || (self.startupFileLoaded && self.audioStartup.initialPending)){self.finishAudioExhausted(reason:"audioTimeout",hardDeadline:true)}
                else {self.fail(-1)}
            }
            loadDeadline=deadline;queue.asyncAfter(deadline:min(.now()+20,absoluteAudioDeadline ?? .distantFuture),execute:deadline)
        }
    }
    func drawableSizeChanged(_ size: CGSize?, expected generation: UUID) {
        queue.async { [weak self] in
            guard let self, self.generation == generation, self.drawableSize != size else { return }
            self.drawableSize = size
            self.resizeWork?.cancel()
            self.resizeWork = nil
            self.scheduleSurfaceResize()
        }
    }

    private func scheduleSurfaceResize() {
        guard startupFileLoaded, sawRestart, !audioStartup.active,
              resizeWork == nil, resizeCrop == nil, let generation, let size = drawableSize,
              MPVSurfaceResizePolicy.needsDrawableReconfig(size, since: lastResizeSize)
        else { return }

        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == generation, self.drawableSize == size else { return }
            self.resizeWork = nil
            self.applySurfaceResize(size)
        }
        resizeWork = work
        queue.asyncAfter(deadline: .now() + .milliseconds(120), execute: work)
    }

    private func applySurfaceResize(_ size: CGSize) {
        guard let handle,
              stringProperty(handle, "idle-active") == "no",
              stringProperty(handle, "vo-configured") == "yes",
              stringProperty(handle, "current-tracks/video/selected") == "yes",
              !isWaitingForResizeFrame(handle),
              let width = stringProperty(handle, "video-out-params/w").flatMap(Int.init),
              let height = stringProperty(handle, "video-out-params/h").flatMap(Int.init),
              let original = stringProperty(handle, "video-crop"),
              let temporary = MPVSurfaceResizePolicy.temporaryCropOption(
                  videoWidth: width, videoHeight: height, original: original)
        else { return }

        let previousOutputCrop = outputCrop(handle)
        // mpv's crop change also refreshes the current frame while paused.
        guard mpv_set_property_string(handle, "video-crop", temporary) >= 0 else { return }
        resizeCrop = ResizeCrop(
            size: size, original: original, temporary: temporary, previousOutputCrop: previousOutputCrop)

        let generation = self.generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == generation, let handle = self.handle else { return }
            self.restoreResizeCrop(handle, didReconfigure: false)
        }
        cropRestoreWork = work
        queue.asyncAfter(deadline: .now() + .seconds(1), execute: work)
    }

    private func isWaitingForResizeFrame(_ handle: OpaquePointer) -> Bool {
        stringProperty(handle, "paused-for-cache") == "yes" || stringProperty(handle, "seeking") == "yes"
    }

    private func outputCrop(_ handle: OpaquePointer) -> CGRect? {
        guard let width = stringProperty(handle, "video-out-params/crop-w").flatMap(Int.init),
              let height = stringProperty(handle, "video-out-params/crop-h").flatMap(Int.init),
              let x = stringProperty(handle, "video-out-params/crop-x").flatMap(Int.init),
              let y = stringProperty(handle, "video-out-params/crop-y").flatMap(Int.init)
        else { return nil }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private func restoreResizeCrop(_ handle: OpaquePointer, didReconfigure: Bool) {
        guard let crop = resizeCrop else { return }
        cropRestoreWork?.cancel()
        cropRestoreWork = nil
        resizeCrop = nil
        // Leave a stalled resize pending for the next playback restart or cache recovery.
        if didReconfigure || !isWaitingForResizeFrame(handle) { lastResizeSize = crop.size }
        if stringProperty(handle, "video-crop") == crop.temporary {
            mpv_set_property_string(handle, "video-crop", crop.original)
        }
        scheduleSurfaceResize()
    }

    func command(_ args:[String],expected:UUID?=nil,authorization:(@Sendable ()->Bool)?=nil,
                 onNativeCommandIssued:(@Sendable (Double)->Void)?=nil){
        queue.async{[self] in
            guard expected==nil || generation==expected,authorization?() ?? true else{return}
            if args.first=="seek",retainedAudioToken != nil {destroy();return}
            if args.first=="seek"{
                // Preserve the original raw route/authorization. Its late
                // local proposal is canceled; a seek cannot claim old bytes.
                if let late = experimentalAudioLateTake {
                    retainLateDirectAuthorization(late.authorization)
                    late.discard()
                    experimentalAudioLateTake = nil
                }
                if experimentalStartupFenced && audioStartup.active {finishExperimentalAudioInconclusive();return}
                audioEvidenceSeekEpoch &+= 1;audioPendingEventTiming=nil
                backupProbeLease?.dispose();backupProbeLease=nil
                if let experiment=experimentalAudioAttachment {
                    if audioStartup.acceptedExperimentalRelay != nil {
                        guard experiment.relay.advanceExperimentalAudioSeek(for:experiment.owner,to:audioEvidenceSeekEpoch) else {
                            if let handle,retireAcceptedExperimentalSeek(handle,args:args){return}
                            fail(-1,message:"acceptedExperimentalAudioSeekUnavailable");return
                        }
                    }else if audioStartup.clearAbortIntent() == .rebuildInconclusive {
                        finishExperimentalAudioInconclusive();return
                    }else{experiment.discard();experimentalAudioAttachment=nil}
                }else{audioStartup.clearAbortIntent()}
            }
            guard let handle else{return}
            // Same as iOS: a seek gates older speed commands without touching the audio route.
            if args.first=="seek"{MPVNativeSpeedABI.gate(handle,generation:&speedGeneration)}
            if let onNativeCommandIssued { onNativeCommandIssued(CACurrentMediaTime()) }
            _ = MPVSharedCommands.runCommand(handle,args)
        }
    }
    /// A tap can be invalidated before FILE_LOADED, even when no actual seek
    /// is submitted. Cancel only the still-pending proposal, not an accepted token.
    func cancelLateExperimentalAudioProposal(expected generation:UUID){
        queue.async{[self] in
            guard self.generation==generation else{return}
            // Leave the now-canceled proposal's current-owner fence until
            // that exact FILE_LOADED event chooses a raw attach or retirement.
            if let late = experimentalAudioLateTake {
                retainLateDirectAuthorization(late.authorization)
                late.discard()
                experimentalAudioLateTake = nil
            }
        }
    }
    // Keep the native audio gate authoritative. User commands only reach a ready owned handle.
    func togglePlayback(expected:UUID){
        queue.async{[self] in
            guard generation==expected,let h=handle,reportedAdvancing,!audioStartup.active else{return}
            if completionDelivered && stringProperty(h,"eof-reached")=="yes" {
                replayFromBeginning(h);return
            }
            let next=stringProperty(h,"pause") != "yes"
            if mpv_set_property_string(h,"pause",next ? "yes":"no")>=0 {pausedIntent=next}
        }
    }
    func confirmCompletion(expected:UUID,callback:@escaping @Sendable(Bool)->Void){
        queue.async{[self] in
            callback(generation==expected && reportedAdvancing && !audioStartup.active && completionDelivered
                && handle.map{stringProperty($0,"eof-reached")=="yes"} == true)
        }
    }
    func replayCompleted(expected:UUID){
        queue.async{[self] in
            guard generation==expected,let h=handle,reportedAdvancing,!audioStartup.active,
                  completionDelivered,stringProperty(h,"eof-reached")=="yes" else{return}
            replayFromBeginning(h)
        }
    }
    private func replayFromBeginning(_ h:OpaquePointer){
        if let experiment=experimentalAudioAttachment,audioStartup.acceptedExperimentalRelay != nil {
            audioEvidenceSeekEpoch &+= 1
            guard experiment.relay.advanceExperimentalAudioSeek(for:experiment.owner,to:audioEvidenceSeekEpoch)
            else{
                if retireAcceptedExperimentalSeek(h,args:["seek","0","absolute+exact"],paused:false){return}
                fail(-1,message:"acceptedExperimentalAudioReplayUnavailable");return
            }
        }
        MPVNativeSpeedABI.gate(h,generation:&speedGeneration)
        guard MPVSharedCommands.runCommand(h,["seek","0","absolute+exact"])>=0 else{return}
        if mpv_set_property_string(h,"pause","no")>=0 {pausedIntent=false}
    }
    /// Patched libmpv: cili_speed_cmd (generation-gated, continuous clock) + iOS framedrop policy.
    /// Stock MPVKit: unchanged raw `set speed`, no framedrop change.
    func setSpeed(_ rate:Double,expected:UUID?=nil){
        queue.async{[self] in
            guard expected==nil || generation==expected,let handle else{return}
            applyRate(rate,to:handle)
        }
    }
    @discardableResult private func applyRate(_ rate:Double,to handle:OpaquePointer) -> Int32 {
        let result=MPVNativeSpeedABI.setSpeed(handle,rate:rate,generation:&speedGeneration)
        if result.capability == .patchedNonrefEquivV2,
           let mode=MPVFrameDropPolicy.mode(for:rate,speedStatus:result.status){
            _ = mpv_set_property_string(handle,"framedrop",mode)
        }
        if result.status>=0,activeDemuxerBufferProfile != .nativeDefaults,
           let target=MPVDemuxerBufferPolicy.rateTarget(profile:activeDemuxerBufferProfile,
            playbackRate:rate,prefersConservativePlayback:PlaybackEnvironment.current.shouldPreferConservativePlayback) {
            if lastAppliedDemuxerCacheSecs != target.cacheSecs,
               mpv_set_property_string(handle,"cache-secs",String(target.cacheSecs))>=0 {
                lastAppliedDemuxerCacheSecs=target.cacheSecs
            }
            if lastAppliedDemuxerHysteresisSecs != target.hysteresisSecs,
               mpv_set_property_string(handle,"demuxer-hysteresis-secs",String(target.hysteresisSecs))>=0 {
                lastAppliedDemuxerHysteresisSecs=target.hysteresisSecs
            }
        }
        return result.status
    }
    struct Controls:Sendable {
        let position,duration,speed,volume:Double?
        let paused:Bool?
        let muted:Bool?
        let voDrop,decDrop:Int64?
        let pausedForCache:Bool?
        let cacheBuffering,cacheDuration,avsyncMs,containerFps,estimatedVfFps:Double?
        let hwdecCurrent:String?
        let nonref:MPVNonrefDebugSnapshot
        let startupMediaSnapshot:[String:String]?
    }
    func readControls(expected:UUID,includeDiagnostics:Bool=false,includeStartupMediaSnapshot:Bool=false,callback:@escaping @Sendable(UUID,Controls?)->Void){
        queue.async{[self] in
            guard generation==expected,let handle else{callback(expected,nil);return}
            func number(_ key:String)->Double?{var value:Double=0;return mpv_get_property(handle,key,MPV_FORMAT_DOUBLE,&value)>=0 && value.isFinite ? value:nil}
            func integer(_ key:String)->Int64?{var value:Int64=0;return mpv_get_property(handle,key,MPV_FORMAT_INT64,&value)>=0 ? value:nil}
            func flag(_ key:String)->Bool?{var value:Int32=0;return mpv_get_property(handle,key,MPV_FORMAT_FLAG,&value)>=0 ? value != 0:nil}
            let avsyncMs = includeDiagnostics ? number("avsync").map{$0*1000} : nil
            let hwdec = includeDiagnostics ? stringProperty(handle,"hwdec-current") : nil
            var startupMediaSnapshot:[String:String]?
            // No additional control poll: the caller permits this one-time
            // property snapshot only after qualifying the actual drawable.
            if includeStartupMediaSnapshot,!didReadStartupMediaSnapshot,reportedAdvancing {
                didReadStartupMediaSnapshot=true
                startupMediaSnapshot=[
                    "actualMediaContainer":MacNativeStartupMilestones.container(stringProperty(handle,"file-format")),
                    "actualVideoCodecFamily":MacNativeStartupMilestones.videoCodec(stringProperty(handle,"current-tracks/video/codec")),
                    "actualAudioCodecFamily":MacNativeStartupMilestones.audioCodec(stringProperty(handle,"current-tracks/audio/codec")),
                    "actualMediaSpecEvidence":"postQualifiedExistingControls"
                ]
            }
            callback(expected,.init(
                position:number("time-pos"),duration:number("duration"),speed:number("speed"),volume:number("volume"),paused:flag("pause"),muted:flag("mute"),
                voDrop:includeDiagnostics ? integer("frame-drop-count") : nil,
                decDrop:includeDiagnostics ? integer("decoder-frame-drop-count") : nil,
                pausedForCache:flag("paused-for-cache"),
                cacheBuffering:includeDiagnostics ? number("cache-buffering-state") : nil,
                cacheDuration:includeDiagnostics ? number("demuxer-cache-duration") : nil,
                avsyncMs:avsyncMs,
                containerFps:includeDiagnostics ? number("container-fps") : nil,
                estimatedVfFps:includeDiagnostics ? number("estimated-vf-fps") : nil,
                hwdecCurrent:hwdec,
                nonref:includeDiagnostics ? MPVNativeSpeedABI.nonrefDebugState(handle) : .unsupportedStockLibmpv,
                startupMediaSnapshot:startupMediaSnapshot))
        }
    }
    func stop(onStopped:(@Sendable ()->Void)?=nil){queue.async{[self] in destroy();onStopped?()}}
    func snapshotAndStop(_ callback:@escaping @Sendable(Double?,Double?)->Void){
        snapshotStateAndStop{pos,duration,_ in callback(pos,duration)}
    }
    nonisolated static func snapshotPausedValue(audioGate:Bool,pausedIntent:Bool,actualPause:Bool?)->Bool?{
        audioGate ? pausedIntent : actualPause
    }
    func snapshotStateAndStop(_ callback:@escaping @Sendable(Double?,Double?,Bool?)->Void){
        queue.async{[self] in
            var pos:Double=0,duration:Double=0,pauseFlag:Int32=0
            let p=handle.map{mpv_get_property($0,"time-pos",MPV_FORMAT_DOUBLE,&pos)>=0} ?? false
            let d=handle.map{mpv_get_property($0,"duration",MPV_FORMAT_DOUBLE,&duration)>=0} ?? false
            let q=handle.map{mpv_get_property($0,"pause",MPV_FORMAT_FLAG,&pauseFlag)>=0} ?? false
            // Preserve user's paused intent while audioGate temporarily holds mpv paused=yes.
            let pausedValue=Self.snapshotPausedValue(audioGate:audioStartup.active,pausedIntent:pausedIntent,actualPause:q ? pauseFlag != 0 : nil)
            destroy();callback(p && pos.isFinite ? pos:nil,d && duration.isFinite ? duration:nil,pausedValue)
        }
    }
    /// Native queue owns the exact previously accepted token, then destroys
    /// this whole handle before requesting ordinary same-media seek recovery.
    /// No simultaneous raw/local attach, no startup cap refilled, no local
    /// token/host treated as a failed remote audio or video candidate.
    private func retireAcceptedExperimentalSeek(_ h:OpaquePointer,args:[String],paused:Bool?=nil)->Bool{
        guard reportedAdvancing,let experiment=experimentalAudioAttachment,
              let accepted=audioStartup.acceptedExperimentalRelay,accepted.owner==experiment.owner,
              accepted.token==experiment.token,let generation,let handler,
              accepted.owner.attempt == .desktop(generation),
              let path=stringProperty(h,"path"),let url=URL(string:path),
              MacReadyAudioHandoffPolicy.permitsVideoForAudioRelayRetirement(videoURL:url,relay:experiment.relay) else{return false}
        func number(_ name:String)->Double?{
            var value:Double=0
            return mpv_get_property(h,name,MPV_FORMAT_DOUBLE,&value)>=0 && value.isFinite ? value:nil
        }
        guard let target=MacExperimentalAudioRecoveryPolicy.seekTarget(args:args,
            position:number("time-pos"),duration:number("duration")) else{return false}
        let paused=paused ?? stringProperty(h,"pause").map{$0=="yes"} ?? pausedIntent
        let muted=stringProperty(h,"mute").map{$0=="yes"}
        let retired=ExperimentalPlaybackRetirement(owner:accepted.owner,target:target,paused:paused,muted:muted)
        destroy()
        handler(generation,.experimentalPlaybackRetired(retired));return true
    }
    private func fail(_ code:Int32,message:String="",videoReceipt:MPVDirectVideoOpenReceipt?=nil){
        if let late=experimentalAudioLateTake,!late.authorization(){finishExperimentalAudioInconclusive();return}
        guard lateDirectAudioAuthorization?() ?? true else{finishExperimentalAudioInconclusive();return}
        // Once ordinary readiness is attained, use the same failure callback
        // as baseline. An accepted local audio route makes the failing track
        // ambiguous; never attribute the error to its remote URL or video.
        let hadAcceptedLocal=reportedAdvancing && audioStartup.acceptedExperimentalRelay != nil
        if !reportedAdvancing && (experimentalStartupFenced || audioStartup.experimentalRelayCommandID != nil || audioStartup.acceptedExperimentalRelay != nil) {
            finishExperimentalAudioInconclusive();return
        }
        // A parked handle belongs to the outstanding compatibility owner.
        // If its video dies, reattach declines and the owner rebuilds once.
        if retainedAudioToken != nil {destroy();return}
        let resolvedMessage = message.isEmpty ? (mpv_error_string(code).map{String(cString:$0)} ?? "libmpv error (\(code))") : message
        var reason = MacMPVRecoveryPolicy.classifyFailure(
            code:code,
            message:resolvedMessage,
            hasFileLoaded:startupFileLoaded,
            didReportFirstFrame:reportedAdvancing)
        if hadAcceptedLocal {
            reason=HLSBridgeFailureReason(layer:.local,category:.unknown,statusCode:nil,urlHost:nil,
                rangeDescription:nil,underlyingDescription:"acceptedExperimentalAudioMediaFailure")
        }
        if let generation,let videoReceipt,videoReceipt.attempt == .desktop(generation),
           !startupFileLoaded,!reportedAdvancing {
            reason.directVideoOpenReceipt=videoReceipt
        }
        if let generation,let handler{handler(generation,.failed(code,reason))};destroy()
    }
    private func int64Property(_ h:OpaquePointer,_ name:String)->Int64? {
        var value:Int64=0
        return mpv_get_property(h,name,MPV_FORMAT_INT64,&value)>=0 ? value:nil
    }
    private func stringProperty(_ h:OpaquePointer,_ name:String)->String?{guard let p=mpv_get_property_string(h,name) else{return nil};defer{mpv_free(p)};return String(cString:p)}
    private func host(_ raw:String?)->String?{raw.flatMap{URL(string:$0)?.host?.lowercased()}}
    private func noteAudioFailure(_ raw:String?,reason:String){
        guard permitsExperimentalStartup(),let raw else{return}
        guard failureURLs.insert(raw).inserted,let host=host(raw),let generation,let handler else{return};handler(generation,.audioFailed(host,reason))
    }
    private func hasHealthySelectedVideo(_ h:OpaquePointer)->Bool {
        stringProperty(h,"current-tracks/video/selected")=="yes"
            && (Int(stringProperty(h,"video-params/w") ?? "") ?? 0)>1
            && (Int(stringProperty(h,"video-params/h") ?? "") ?? 0)>1
    }
    private func hasNoSelectedDecodedAudio(_ h:OpaquePointer)->Bool {
        var rate:Double=0
        let hasRate=mpv_get_property(h,"audio-params/samplerate",MPV_FORMAT_DOUBLE,&rate)>=0 && rate>0
        return stringProperty(h,"current-tracks/audio/selected") != "yes" && !hasRate
    }
    private func finishAudioExhausted(reason:String,hardDeadline:Bool=false){
        guard lateDirectAudioAuthorization?() ?? true else{finishExperimentalAudioInconclusive();return}
        if experimentalStartupFenced || audioStartup.experimentalRelayCommandID != nil || audioStartup.acceptedExperimentalRelay != nil {
            // Genuine raw candidate exhaustion before the original cap is
            // normal recovery evidence, but a local refusal/abort/expired
            // cap is never promoted to a failed declared route.
            guard MacExperimentalAudioRecoveryPolicy.permitsRawExhaustion(now:.now(),
                deadline:audioStartup.experimentalOriginalDeadline,authorized:permitsExperimentalStartup(),
                noLocalAttachment:experimentalAudioAttachment==nil,noLocalCommand:audioStartup.experimentalRelayCommandID==nil,
                noAcceptedLocal:audioStartup.acceptedExperimentalRelay==nil,noPending:audioStartup.pendingCommand==nil,
                exactReceipt:audioStartup.attemptReceipt,endedBeforeAudio:reason=="endBeforeAudioReady") else{
                finishExperimentalAudioInconclusive();return
            }
            experimentalStartupAuthorization=nil
        }
        if retainedAudioToken != nil {destroy();return}
        var receipt=audioStartup.attemptReceipt ?? SharedAudioAttemptReceipt(admitted:[])
        if let observer=audioEvidenceObserver,let generation,
           var evidence=audioEvidence(.audioTerminalEvidenceV1,raw:audioStartup.expectedURL,id:audioStartup.pendingCommand) {
            // Captured queue owner/seek only; desktop observer supplies the exact plan's
            // network epoch and drops correlation when that scope no longer matches.
            let terminal=SharedAudioTerminalEvidence.nativeFields(raw:audioStartup.expectedURL,admitted:receipt.admittedURLs,
                receiptCurrent:receipt.isValid,pendingCommand:audioStartup.pendingCommand != nil,
                abortRequested:audioStartup.pendingCommand.flatMap{audioStartup.abortWasRequested(for:$0)} ?? false,
                reason:reason,selected:nil,observedMatches:nil,sampleRateValid:nil,
                seekEpoch:audioEvidenceSeekEpoch,networkEpoch:receipt.diagnosticProbePlan?.networkEpoch,
                probePlan:receipt.diagnosticProbePlan,owner:.desktop(generation))
            evidence.terminalEvidence=terminal
            observer(generation,evidence)
        }
        if let h=handle,reason != "endBeforeAudioReady",hasNoSelectedDecodedAudio(h),
            MacRetainedAudioCompatibilityPolicy.allows(ownerAllows:allowsRetainedCompatibility,hardDeadline:hardDeadline,
                fileLoaded:startupFileLoaded,restarted:sawRestart,advanced:reportedAdvancing,
                pathMatches:stringProperty(h,"path")==audioStartup.mediaURL,
                healthyVideo:hasHealthySelectedVideo(h),
                pendingCommand:audioStartup.pendingCommand != nil,receiptExhausted:receipt.hasExhaustedEligible),
            let generation,let handler,mpv_set_property_string(h,"pause","yes")>=0 {
            let token=UUID()
            allowsRetainedCompatibility=false;retainedAudioToken=token
            // Keep the audio gate active while parked; no advancing or unpause
            // until the next exact selected audio has real decoded parameters.
            audioTimer?.cancel();audioTimer=nil;loadDeadline?.cancel();loadDeadline=nil
            backupProbeLease?.dispose();backupProbeLease=nil
            guard lateDirectAudioAuthorization?() ?? true else{finishExperimentalAudioInconclusive();return}
            handler(generation,.audioExhausted(receipt,token))
            queue.asyncAfter(deadline:.now()+2){[weak self] in
                guard let self,self.generation==generation,self.retainedAudioToken==token else{return}
                self.destroy()
            }
            return
        }
        let retiringURL:String? = {
            guard hardDeadline,startupFileLoaded,audioStartup.pendingCommand != nil,let h=handle,
                  stringProperty(h,"path")==audioStartup.mediaURL else{return nil}
            return audioStartup.expectedURL
        }()
        // Do not count an ambiguous endBeforeAudioReady or abort request. A
        // hard-deadline native retirement can settle only after destroy returns.
        if let h=handle{_ = mpv_set_property_string(h,"pause","yes")}
        let delivery=(generation,handler)
        let retirement=retiringURL.flatMap{audioEvidence(.retirementCompleted,raw:$0,id:audioStartup.pendingCommand,abort:audioStartup.pendingCommand.flatMap{audioStartup.abortWasRequested(for:$0)})}
        let evidenceObserver=audioEvidenceObserver,roundStart=audioEvidenceStart
        let directAuthorization=lateDirectAudioAuthorization
        destroy()
        guard directAuthorization?() ?? true else {
            if let id=delivery.0,let cb=delivery.1{cb(id,.experimentalAudioUnavailable)}
            return
        }
        if var evidence=retirement,let generation=delivery.0,let evidenceObserver,let roundStart {
            evidence.roundMs=Double(DispatchTime.now().uptimeNanoseconds-roundStart.uptimeNanoseconds)/1e6
            evidenceObserver(generation,evidence)
        }
        if let retiringURL {receipt.retired(retiringURL)}
        if let generation=delivery.0,let handler=delivery.1{
            if let retiringURL,let url=URL(string:retiringURL),receipt.nativeRetiredFailures.contains(url),let host=host(retiringURL){
                handler(generation,.audioFailed(host,"timeout"))
            }
            handler(generation,.audioExhausted(receipt,nil))
        }
    }
    private func applyAudioReceipt(_ effect: SharedAudioStartupState.Effect) {
        guard case let .receipt(url,reason,dispose,_) = effect else { return }
        if let reason { noteAudioFailure(url,reason:reason) }
        if dispose { backupProbeLease?.dispose();backupProbeLease=nil }
    }
    /// A verified new same-spec candidate permits requesting retirement of the
    /// sole old pending backup. The serial native queue, not the network task,
    /// owns the ACK and decides whether it can exit the old audio attempt.
    func supersedePendingAudio(expected generation:UUID,oldURL:URL,authorization:@escaping @Sendable()->Bool){
        queue.async{[weak self] in
            guard let self,authorization(),self.generation==generation,let h=self.handle,
                  (self.lateDirectAudioAuthorization?() ?? true),self.retainedAudioToken==nil,self.startupFileLoaded,self.sawRestart,!self.reportedAdvancing,
                  self.stringProperty(h,"path")==self.audioStartup.mediaURL,
                  self.stringProperty(h,"current-tracks/video/selected")=="yes",
                  self.stringProperty(h,"pause")=="yes",self.hasNoSelectedDecodedAudio(h),
                  let command=self.audioStartup.pendingCommand,
                  case .abort=self.audioStartup.reduce(.supersedeBackup(id:command,now:.now(),oldURL:oldURL.absoluteString))
            else{return}
            self.audioCommandAbortReason[command] = "superseded"
            self.emitAudioEvidence(.abortRequested,raw:self.audioStartup.expectedURL,id:command,abort:true,abortReason:"superseded")
            mpv_abort_async_command(h,command)
            self.scheduleAudioCheck()
        }
    }
    /// Same native queue, synchronous handle destruction BEFORE exporting a
    /// possible direct-only rebuild. No local failure enters CDN health or raw
    /// terminal receipts, and no overlapping native handle survives.
    private func finishExperimentalAudioInconclusive(origin:MacExperimentalAudioRecoveryPolicy.FailureOrigin = .unclassified){
        let delivery=(generation,handler)
        let context=experimentalAudioAttachment
        let cap=audioStartup.experimentalOriginalDeadline
        let receipt=audioStartup.attemptReceipt
        let lease=backupProbeLease
        let restart:ExperimentalRawRestart? = {
            guard let context,let cap,let h=handle,let generation,
                  context.owner.attempt == .desktop(generation),context.owner.seekEpoch==audioEvidenceSeekEpoch,
                  MacExperimentalAudioRecoveryPolicy.permitsRebuild(origin:origin,fileLoaded:startupFileLoaded,
                    pathMatches:stringProperty(h,"path")==audioStartup.mediaURL,
                    healthyVideo:hasHealthySelectedVideo(h),
                    ended:stringProperty(h,"eof-reached")=="yes",
                    authorized:context.authorization() && permitsExperimentalStartup(),now:.now(),deadline:cap),
                  let receipt,receipt.isValid,receipt.decodedURL==nil,
                  receipt.nativeSubmittedURLs.isEmpty,context.lease.isLive,
                  PlayURLMediaExpiration.isReusable(expirationDate:context.owner.reusableUntil),
                  SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(context.raw)
            else{return nil}
            return .init(raw:context.raw,receipt:receipt,lease:lease,deadline:cap,openRawAuthorization:context.openRawAuthorization)
        }()
        if restart != nil{backupProbeLease=nil} // transfer, do not dispose in destroy()
        destroy()
        guard let id=delivery.0,let handler=delivery.1 else{restart?.lease?.dispose();return}
        if let restart{handler(id,.experimentalAudioRetired(restart))}
        else{handler(id,.experimentalAudioUnavailable)}
    }

    /// Source of typed local events: actual async submit return, exact command
    /// reply, post-negative complete track-list, and exact selected/sample read.
    private func applyExperimentalAudioEffect(_ effect:SharedAudioStartupState.RelayEffect,
        h:OpaquePointer,experiment:ExperimentalAudioAttachment){
        switch effect {
        case .ignore:return
        case .wait:scheduleAudioCheck()
        case .submitLocal:return // only emitted/consumed by FILE_LOADED branch
        case .abort(let id):
            if audioCommandAbortReason[id] == nil { audioCommandAbortReason[id] = "timeoutAborted" }
            emitAudioEvidence(.abortRequested,raw:experiment.raw.absoluteString,id:id,abort:true,abortReason:audioCommandAbortReason[id])
            mpv_abort_async_command(h,id);scheduleAudioCheck()
        case .awaitExactNegativeRetirement(let id):
            let complete=MPVSharedCommands.completeExternalAudioFilenamesForRetirement(h)
            let next=audioStartup.reduceExperimentalRelay(.negativeRetirement(completeExternalAudioFilenames:complete),
                id:id,now:.now(),current:experiment.owner,mediaMatches:stringProperty(h,"path")==audioStartup.mediaURL)
            applyExperimentalAudioEffect(next,h:h,experiment:experiment)
        case .submitOriginalDirect(let raw,let id):
            guard experiment.authorization(),permitsExperimentalStartup(),
                  startupFileLoaded,stringProperty(h,"path")==audioStartup.mediaURL,
                  hasHealthySelectedVideo(h),stringProperty(h,"eof-reached") != "yes" else {
                finishExperimentalAudioInconclusive();return
            }
            emitAudioEvidence(.experimentalLocalRetirement,raw:raw)
            // Inventory or not-enqueued proof authorizes this exact direct
            // command; cancel the old audio-only route before issuing it.
            experiment.discard();experimentalAudioAttachment=nil
            submitDeferredRaw(h,raw:raw,id:id)
        case .ready(let raw):
            guard experiment.authorization(),permitsExperimentalStartup(),
                  experiment.relay.markExperimentalAudioAccepted(for:experiment.owner),
                  experiment.authorization(),permitsExperimentalStartup() else {
                finishExperimentalAudioInconclusive();return
            }
            let audioVerifiedAt = CACurrentMediaTime()
            emitAudioEvidence(.experimentalLocalVerified,raw:raw) // logical decoded upstream, never local host
            audioTimer?.cancel();audioTimer=nil;backupProbeLease?.dispose();backupProbeLease=nil
            if let host=host(raw),let generation,let handler{handler(generation,.audioReady(host,URL(string:raw),true))}
            let unpauseBeginAt = CACurrentMediaTime()
            _=mpv_set_property_string(h,"pause",pausedIntent ? "yes":"no")
            let unpauseDoneAt = CACurrentMediaTime()
            pendingAudioPostVerifyTiming = MacAudioPostVerifyTiming(
                audioVerifiedAt: audioVerifiedAt, unpauseBeginAt: unpauseBeginAt, unpauseDoneAt: unpauseDoneAt)
            reportReadyIfPossible(h)
            scheduleSurfaceResize()
        case .rebuildInconclusive:finishExperimentalAudioInconclusive(origin:.localAudio)
        }
    }

    /// Existing deferred raw attach path, shared by normal playback and a
    /// single proven local-retirement direct retry. No timing policy change.
    private func submitDeferredRaw(_ h:OpaquePointer,raw:String,id:UInt64,
        authorization:(@Sendable ()->Bool)?=nil){
        if let authorization{retainLateDirectAuthorization(authorization)}
        guard permitsExperimentalStartup() else {finishExperimentalAudioInconclusive();return}
        let rc=MPVSharedCommands.runCommand(h,["audio-add",raw,"select"],asyncID:id)
        guard permitsExperimentalStartup() else{finishExperimentalAudioInconclusive();return}
        emitAudioEvidence(.attachSubmitted,raw:raw,id:id,rc:rc)
        let receipt=audioStartup.reduce(.deferredSubmit(id:id,status:rc,now:.now(),
            verifiedBackup:rc<0 ? backupProbeLease?.verifiedBackupIfCurrent():nil))
        if rc<0{
            applyAudioReceipt(receipt)
            checkAudio(h);if handle==nil{return}
            if audioStartup.active{scheduleAudioCheck()}
        }else{
            let epoch=generation,lease=backupProbeLease
            queue.asyncAfter(deadline:.now()+MPVAudioRecoveryTiming.attachCommandTimeout){[weak self] in
                guard let self,self.generation==epoch,self.audioStartup.awaitingInitial(id),let h=self.handle else{return}
                guard self.lateDirectAudioAuthorization?() ?? true else{self.finishExperimentalAudioInconclusive();return}
                guard case .abort=self.audioStartup.reduce(.initialTimeout(id:id,now:.now(),
                    verifiedBackup:lease?.verifiedBackupIfCurrent())) else{return}
                self.audioCommandAbortReason[id] = "timeoutAborted"
                self.emitAudioEvidence(.abortRequested,raw:self.audioStartup.expectedURL,id:id,abort:true,abortReason:"timeoutAborted")
                mpv_abort_async_command(h,id)
                self.scheduleAudioCheck()
            }
            if audioStartup.deadline != nil {scheduleAudioCheck()}
        }
    }

    private func checkAudio(_ h:OpaquePointer){
        if audioStartup.active,!permitsExperimentalStartup(){finishExperimentalAudioInconclusive();return}
        if let id=audioStartup.experimentalRelayCommandID {
            guard let experiment=experimentalAudioAttachment else{finishExperimentalAudioInconclusive();return}
            let now=DispatchTime.now()
            let matches=stringProperty(h,"path")==audioStartup.mediaURL
            let effect:SharedAudioStartupState.RelayEffect
            if !matches || audioStartup.experimentalOriginalDeadline.map({now >= $0})==true {
                audioCommandAbortReason[id] = matches ? "deadlineExceeded" : "mediaChanged"
                effect=audioStartup.reduceExperimentalRelay(.timeout,id:id,now:now,current:experiment.owner,mediaMatches:matches)
            } else if audioStartup.pendingCommand != nil {
                scheduleAudioCheck();return
            } else {
                let observed=MPVSharedCommands.externalAudioReadinessSnapshot(h,expected:experiment.token.absoluteString)
                effect=audioStartup.reduceExperimentalRelay(.readiness(observedFilename:observed.filename,selected:observed.selected,
                    sampleRate:observed.sampleRate),id:id,now:now,current:experiment.owner,mediaMatches:matches,
                    matchesCurrentToken:{url,owner in experiment.relay.matchesCurrentExperimentalAudioURL(url,for:owner)})
            }
            applyExperimentalAudioEffect(effect,h:h,experiment:experiment)
            return
        }
        let now=DispatchTime.now()
        guard retainedAudioToken==nil else { return }
        let inspectionState=audioStartup
        guard let event=inspectionState.inspectOrdinaryAudio(now:now,
            pathMatches:{ stringProperty(h,"path")==$0 },
            exactReady:{ MPVSharedCommands.externalAudioIsReady(h,expected:$0) },
            audioSelected:{ stringProperty(h,"current-tracks/audio/selected")=="yes" }) else{return}
        let effect=audioStartup.reduce(event)
        let reason: String,failedURL:String?
        switch effect {
        case .ignore: return
        case .wait: scheduleAudioCheck();return
        case .exhausted(_,let failure): finishAudioExhausted(reason:failure,hardDeadline:true);return
        case .ready(let expectedAudio,_):
            guard permitsExperimentalStartup() else{finishExperimentalAudioInconclusive();return}
            let audioVerifiedAt = CACurrentMediaTime()
            emitAudioEvidence(.verifiedReady,raw:expectedAudio,readiness:h)
            audioStartup.markReady();audioTimer?.cancel();audioTimer=nil;backupProbeLease?.dispose();backupProbeLease=nil
            guard permitsExperimentalStartup() else{finishExperimentalAudioInconclusive();return}
            if let host=host(expectedAudio),let generation,let handler{handler(generation,.audioReady(host, URL(string: expectedAudio), false))}
            guard permitsExperimentalStartup() else{finishExperimentalAudioInconclusive();return}
            let unpauseBeginAt = CACurrentMediaTime()
            _=mpv_set_property_string(h,"pause",pausedIntent ? "yes":"no")
            let unpauseDoneAt = CACurrentMediaTime()
            pendingAudioPostVerifyTiming = MacAudioPostVerifyTiming(
                audioVerifiedAt: audioVerifiedAt, unpauseBeginAt: unpauseBeginAt, unpauseDoneAt: unpauseDoneAt)
            guard permitsExperimentalStartup() else{finishExperimentalAudioInconclusive();return}
            reportReadyIfPossible(h)
            scheduleSurfaceResize()
            return
        case .retry(let failed,let failure):
            emitAudioEvidence(.retryDecision,raw:failed,readiness:failed == nil ? nil : h)
            noteAudioFailure(failed,reason:failure);reason=failure;failedURL=failed
        default: return
        }
        directVideoOnlyOpenCandidate=nil;directVideoOnlyOpenEntryID=nil
        audioStartup.promoteVerifiedBackupAfterFailure(backupProbeLease?.verifiedBackupIfCurrent(),failedURL:failedURL)
        let queueSnapshot=audioStartup
        let queued=MPVSharedCommands.attachQueuedAudio(h,from:queueSnapshot,failedURL:failedURL,
            canSubmit:(experimentalStartupFenced || lateDirectAudioAuthorization != nil) ? {self.permitsExperimentalStartup()} : nil,onSubmit:{url,id,rc in self.emitAudioEvidence(.attachSubmitted,raw:url,id:id,rc:rc)},onSubmitFailure:{url,rc in noteAudioFailure(url,reason:"err=\(rc)")})
        audioStartup.commitBackup(remaining:queued.remaining,nextID:queued.nextID,attachedURL:queued.attachment?.url,command:queued.attachment?.id)
        guard permitsExperimentalStartup() else{finishExperimentalAudioInconclusive();return}
        if let next=queued.attachment {
            if !queued.keepsBackupProbe {
                backupProbeLease?.dispose();backupProbeLease=nil
            }
            if let host=host(next.url),let generation,let handler{handler(generation,.audioTrying(host,URL(string:next.url)))}
            let id=next.id,epoch=generation
            queue.asyncAfter(deadline:.now()+MPVAudioRecoveryTiming.attachCommandTimeout){[weak self] in
                guard let self,self.generation==epoch,let h=self.handle else{return}
                guard self.lateDirectAudioAuthorization?() ?? true else{self.finishExperimentalAudioInconclusive();return}
                guard case .abort(_,_,_)=self.audioStartup.reduce(.backupTimeout(id:id)) else{return}
                self.audioCommandAbortReason[id] = "timeoutAborted"
                self.emitAudioEvidence(.abortRequested,raw:self.audioStartup.expectedURL,id:id,abort:true,abortReason:"timeoutAborted") // intent only
                mpv_abort_async_command(h,id)
            };scheduleAudioCheck();return
        }
        finishAudioExhausted(reason:reason)
    }
    /// No second mpv handle or loadfile. All preparation happened in the
    /// window's bounded existing precheck. Only the parked native owner accepts.
    func reattachRetainedCompatibility(token:UUID,generation:UUID,ordered:[URL],declaredAudio:[URL],
        receipt:SharedAudioAttemptReceipt,lease:MPVAudioStartupPrecheck.BackupProbeLease?,outerBudget:TimeInterval,
        authorization:@escaping @Sendable()->Bool,completion:@escaping @Sendable(Bool)->Void){
        queue.async{[self] in
            guard authorization(),lateDirectAudioAuthorization?() ?? true,self.generation==generation,retainedAudioToken==token,let h=handle,
                startupFileLoaded,sawRestart,!reportedAdvancing,audioStartup.pendingCommand==nil,
                let media=audioStartup.mediaURL,stringProperty(h,"path")==media,
                stringProperty(h,"current-tracks/video/selected")=="yes",stringProperty(h,"pause")=="yes",hasNoSelectedDecodedAudio(h),receipt.isValid,
                receipt.admittedURLs==Set(declaredAudio),!ordered.isEmpty,
                ordered.allSatisfy({declaredAudio.contains($0) && DASHAudioRecovery.accepts($0) && !receipt.exactFailedURLs.contains($0) && SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0)}) else{
                    lease?.dispose();completion(false);return
                }
            retainedAudioToken=nil;backupProbeLease=lease
            beginAudioEvidence(declaredAudio)
            audioStartup.begin(mediaURL:media,primary:nil,deferred:nil,fallback:ordered.map(\.absoluteString),
                               outerBudget:outerBudget,isPrimary:false,receipt:receipt)
            let now=DispatchTime.now();audioStartup.loadStart=now
            _=audioStartup.reduce(.fileLoaded(selected:false,now:now))
            completion(true)
            checkAudio(h)
            if handle != nil,audioStartup.active{scheduleAudioCheck()}
        }
    }
    func deliverOverlappedAudioPrecheck(
        expected generation: UUID,
        primary: URL?,
        deferredPrimary: URL?,
        fallback: [URL],
        declaredAudio: [URL],
        receipt: SharedAudioAttemptReceipt?,
        backupProbeLease lease: MPVAudioStartupPrecheck.BackupProbeLease?,
        relay: MPVStableVideoRangeRelay?,
        experimentalAudioLateTake late: ExperimentalAudioLateTake?,
        openRawAuthorization: (@Sendable () -> Bool)?
    ) {
        queue.async { [weak self] in
            guard let self, self.generation == generation, let h = self.handle,
                  self.audioStartup.active, self.audioStartup.awaitingPrecheck
            else {
                lease?.dispose(); late?.discard()
                return
            }
            let proposed = [primary, deferredPrimary].compactMap { $0 } + fallback
            guard proposed.allSatisfy({
                BiliDeclaredMediaPolicy.acceptsRelay($0) && declaredAudio.contains($0)
                    && SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0)
            }), openRawAuthorization?() ?? true else {
                lease?.dispose(); late?.discard()
                self.finishExperimentalAudioInconclusive()
                return
            }
            if let openRawAuthorization { self.retainLateDirectAuthorization(openRawAuthorization) }
            if let late {
                let exactOwner = deferredPrimary != nil && deferredPrimary == late.raw
                    && late.owner.attempt == .desktop(generation)
                    && late.owner.seekEpoch == self.audioEvidenceSeekEpoch
                    && relay === late.relay
                let decision = MacExperimentalAudioRecoveryPolicy.lateNativeAdmission(
                    exactOwner: exactOwner,
                    authorized: late.authorization(),
                    localAllowed: late.localAdmission?() ?? true)
                switch decision {
                case .carry:
                    self.experimentalAudioLateTake = late
                case .rawLocalDisabled, .rawLocalUnavailable:
                    late.discard()
                    self.retainLateDirectAuthorization(late.authorization)
                    guard self.permitsExperimentalStartup() else {
                        lease?.dispose(); self.finishExperimentalAudioInconclusive(); return
                    }
                case .retiredOwner:
                    late.discard(); lease?.dispose(); self.finishExperimentalAudioInconclusive(); return
                }
            }
            self.backupProbeLease?.dispose()
            self.backupProbeLease = lease
            let delivery = self.audioStartup.deliverAudioPrecheckOutcome(
                primary: primary?.absoluteString,
                deferred: deferredPrimary?.absoluteString,
                fallback: fallback.map(\.absoluteString),
                receipt: receipt,
                exhausted: false,
                now: .now())
            switch delivery {
            case .ignore:
                self.experimentalAudioLateTake?.discard(); self.experimentalAudioLateTake = nil
                lease?.dispose()
                if self.backupProbeLease === lease { self.backupProbeLease = nil }
            case .storedForFileLoaded:
                break
            case .attachNow(let chosenPrimary, _):
                self.attachDeferredAudioOnQueue(h, primary: chosenPrimary)
            case .attachBackupQueueNow:
                self.checkAudio(h)
                if self.handle != nil, self.audioStartup.active { self.scheduleAudioCheck() }
            case .recoverOrExhausted:
                self.finishAudioExhausted(reason: "precheckExhausted")
            }
        }
    }

    func cancelOverlappedAudioPrecheck(expected generation: UUID) {
        queue.async { [weak self] in
            guard let self, self.generation == generation else { return }
            _ = self.audioStartup.deliverAudioPrecheckOutcome(
                primary: nil, deferred: nil, fallback: [], receipt: nil, exhausted: true, now: .now())
            self.destroy()
        }
    }

    private func attachDeferredAudioOnQueue(_ h: OpaquePointer, primary: String) {
        guard permitsExperimentalStartup() else{finishExperimentalAudioInconclusive();return}
        var missedLateAuthorization:(@Sendable ()->Bool)?
        var lateLocalAdmission:(@Sendable ()->Bool)?
        if let late=experimentalAudioLateTake {
            experimentalAudioLateTake=nil // one native FILE_LOADED consumer
            guard let nativeID=generation,late.owner.attempt == .desktop(nativeID),
                  late.raw.absoluteString==primary,stringProperty(h,"path")==audioStartup.mediaURL else{
                late.discard();finishExperimentalAudioInconclusive();return
            }
            let decision:MacExperimentalAudioRecoveryPolicy.LateProofDecision
            let attachment:ExperimentalAudioAttachment?
            let disposition:MPVStableVideoRangeRelay.ExperimentalAudioTakeDisposition?
            if late.owner.seekEpoch != audioEvidenceSeekEpoch {
                // This explicit seek retired local proof. Keep the
                // ordinary exact raw audio path only if scope is current.
                late.discard()
                decision=late.authorization() ? .direct:.retire
                attachment=nil;disposition=nil
            }else{
                (decision,attachment,disposition)=late.resolve()
            }
            if let observer=audioEvidenceObserver,var evidence=audioEvidence(.experimentalLateTake,raw:primary) {
                evidence.lateProofDisposition=decision == .retire ? "ownerRetired":(disposition?.rawValue ?? "notTaken")
                evidence.lateProofTokenTransferred=attachment != nil
                if let loadAt=audioStartup.loadStart {
                    evidence.pendingObservations["lateTakeSinceLoadMs"]=Double(DispatchTime.now().uptimeNanoseconds-loadAt.uptimeNanoseconds)/1e6
                }
                observer(nativeID,evidence)
            }
            if decision == .retire{finishExperimentalAudioInconclusive();return}
            experimentalAudioAttachment=attachment
            // Even a successful take may be rejected by actual
            // native reducer admission; raw still needs this fence.
            missedLateAuthorization=late.authorization
            lateLocalAdmission=late.localAdmission
        }
        if let experiment=experimentalAudioAttachment,lateLocalAdmission?() ?? true,
           experiment.raw.absoluteString==primary,
           let nativeID=generation,experiment.owner.attempt == .desktop(nativeID),
           experiment.owner.seekEpoch==audioEvidenceSeekEpoch,experiment.authorization(),
           case .submitLocal(let token,let id)=audioStartup.beginExperimentalRelay(owner:experiment.owner,
            current:experiment.owner,token:experiment.token,now:.now(),
            enabled:MPVAudioStartupPrecheck.experimentalNativeAudioAttachmentEnabled,
            authorizesAudioToken:{url,owner in experiment.relay.authorizesExperimentalAudioURL(url,for:owner)}) {
            // Actual local trial now owns its original cap. Until
            // here the proposal could expire harmlessly to raw.
            experimentalStartupAuthorization=experiment.authorization
            guard permitsExperimentalStartup() else{finishExperimentalAudioInconclusive();return}
            armExperimentalStartupDeadline()
            let rc=MPVSharedCommands.runCommand(h,["audio-add",token.absoluteString,"select"],asyncID:id)
            emitAudioEvidence(.experimentalLocalSubmitted,raw:primary,id:id,rc:rc)
            let effect=audioStartup.reduceExperimentalRelay(.submit(status:rc),id:id,now:.now(),
                current:experiment.owner,mediaMatches:stringProperty(h,"path")==audioStartup.mediaURL)
            applyExperimentalAudioEffect(effect,h:h,experiment:experiment)
            if handle==nil{return}
            if rc>=0{
                let nativeID=generation
                queue.asyncAfter(deadline:.now()+MPVAudioRecoveryTiming.attachCommandTimeout){[weak self] in
                    guard let self,self.generation==nativeID,self.audioStartup.experimentalRelayCommandID==id,
                        self.audioStartup.pendingCommand==id,let h=self.handle,
                        let current=self.experimentalAudioAttachment else{return}
                    self.audioCommandAbortReason[id] = "timeoutAborted"
                    let next=self.audioStartup.reduceExperimentalRelay(.timeout,id:id,now:.now(),
                        current:current.owner,mediaMatches:self.stringProperty(h,"path")==self.audioStartup.mediaURL)
                    self.applyExperimentalAudioEffect(next,h:h,experiment:current)
                }
            }
        }else{
            experimentalAudioAttachment?.discard();experimentalAudioAttachment=nil
            submitDeferredRaw(h,raw:primary,id:audioStartup.nextCommand(),authorization:missedLateAuthorization)
        }
    }

    private func scheduleAudioCheck(){
        audioTimer?.cancel();audioTimer=nil
        guard retainedAudioToken==nil,let when=audioStartup.nextCheck else{return};let epoch=generation
        let job=DispatchWorkItem{[weak self] in guard let self,self.generation==epoch,let h=self.handle else{return};self.audioTimer=nil;self.checkAudio(h)}
        audioTimer=job;queue.asyncAfter(deadline:max(when,.now() + .milliseconds(25)),execute:job)
    }
    private func recordStartupBoundary(_ event:mpv_event) {
        guard nativeStartupMilestones != nil,!sawRestart else{return}
        let boundary:MacNativeStartupMilestones.Boundary
        switch event.event_id {
        case MPV_EVENT_START_FILE: boundary = .startFile
        case MPV_EVENT_FILE_LOADED: boundary = .fileLoaded
        case MPV_EVENT_PLAYBACK_RESTART: boundary = .restart
        case MPV_EVENT_VIDEO_RECONFIG: boundary = .videoReconfig
        case MPV_EVENT_AUDIO_RECONFIG: boundary = .audioReconfig
        case MPV_EVENT_COMMAND_REPLY where event.reply_userdata==1:
            nativeStartupMilestones?.record(.loadfileAck,at:CACurrentMediaTime(),rc:event.error);return
        case MPV_EVENT_PROPERTY_CHANGE where event.reply_userdata==4:
            guard let raw=event.data?.assumingMemoryBound(to:mpv_event_property.self).pointee,
                raw.format==MPV_FORMAT_FLAG,let value=raw.data else{return}
            boundary=value.assumingMemoryBound(to:Int32.self).pointee != 0 ? .cacheEnter : .cacheExit
        default:return
        }
        nativeStartupMilestones?.record(boundary,at:CACurrentMediaTime())
    }
    private func drain(){
        guard let h=handle else{return}
        while let ptr=mpv_wait_event(h,0){
            let event=ptr.pointee
            if event.event_id==MPV_EVENT_NONE{return}
            recordStartupBoundary(event)
            if audioPendingEventTiming != nil,startupFileLoaded,let generation,
               let id=audioStartup.pendingCommand,audioStartup.awaitingInitial(id),let expected=audioStartup.expectedURL {
                audioPendingEventTiming?.observeNative(event,key:.init(attempt:.desktop(generation),seekEpoch:audioEvidenceSeekEpoch,commandID:id),
                    expected:expected,sampleRatePropertyID:2)
            }
            if event.event_id==MPV_EVENT_COMMAND_REPLY{
                if event.reply_userdata==1,event.error<0{fail(event.error);return}
                let id=event.reply_userdata
                if audioStartup.owns(id) {
                    guard permitsExperimentalStartup() else{finishExperimentalAudioInconclusive();return}
                    if audioStartup.experimentalRelayCommandID==id,let experiment=experimentalAudioAttachment {
                        let recordedAbort = audioCommandAbortReason[id]
                        let abortWasRequested = recordedAbort != nil
                        let replyAbortReason = recordedAbort ?? (event.error < 0 ? "mpvError" : "none")
                        emitAudioEvidence(.experimentalLocalReply,raw:experiment.raw.absoluteString,id:id,rc:event.error,
                            abort:abortWasRequested,abortReason:replyAbortReason)
                        let effect=audioStartup.reduceExperimentalRelay(.commandReply(status:event.error),id:id,
                            now:.now(),current:experiment.owner,mediaMatches:stringProperty(h,"path")==audioStartup.mediaURL)
                        applyExperimentalAudioEffect(effect,h:h,experiment:experiment)
                        if handle==nil{return}
                        if audioStartup.shouldInspectExperimentalRelayAfterReply(id:id,effect:effect) {
                            checkAudio(h);if handle==nil{return}
                        }
                        continue
                    }
                    let abortWasRequested = audioStartup.abortWasRequested(for:id)
                    let replyAbortReason = audioCommandAbortReason[id]
                        ?? (abortWasRequested == true ? "timeoutAborted" : (event.error < 0 ? "mpvError" : "none"))
                    emitAudioEvidence(.commandReply,raw:audioStartup.expectedURL,id:id,rc:event.error,
                        abort:abortWasRequested,abortReason:replyAbortReason)
                    audioPendingEventTiming=nil
                    let backup=event.error<0 && audioStartup.awaitingInitial(id) ? backupProbeLease?.verifiedBackupIfCurrent():nil
                    let effect=audioStartup.reduce(.commandReply(id:id,status:event.error,now:.now(),
                        verifiedBackup:backup,policy:.preserveRecordedReason))
                    if case .superseded=effect {
                        // If the old track nevertheless reached exact decoded readiness
                        // before its ACK drained, keep it. A cancelled command alone
                        // is never evidence of an unusable old route.
                        if let expected=audioStartup.expectedURL,MPVSharedCommands.externalAudioIsReady(h,expected:expected) {
                            checkAudio(h);if handle==nil{return}
                            if audioStartup.active{scheduleAudioCheck()}
                        }else{
                            finishAudioExhausted(reason:"supersededByVerifiedSameSpec")
                            return
                        }
                        continue
                    }
                    applyAudioReceipt(effect)
                    checkAudio(h);if handle==nil{return}
                    if audioStartup.active{scheduleAudioCheck()}
                }
            }else if event.event_id==MPV_EVENT_START_FILE{
                let entry=event.data?.assumingMemoryBound(to:mpv_event_start_file.self).pointee.playlist_entry_id ?? 0
                if directVideoOnlyOpenCandidate != nil,entry>0,int64Property(h,"playlist-count")==1,
                   int64Property(h,"playlist/0/id")==entry,
                   directVideoOnlyOpenEntryID==nil || directVideoOnlyOpenEntryID==entry {
                    directVideoOnlyOpenEntryID=entry
                }else{directVideoOnlyOpenCandidate=nil;directVideoOnlyOpenEntryID=nil}
            }else if event.event_id==MPV_EVENT_FILE_LOADED{
                directVideoOnlyOpenCandidate=nil;directVideoOnlyOpenEntryID=nil
                startupFileLoaded=true
                if observesDirectSingleDURLCache {
                    observesDirectSingleDURLCache = false
                    mpv_unobserve_property(h, 6)
                }
                if audioStartup.active{emitAudioEvidence(.fileLoaded,raw:audioStartup.expectedURL)}
                if let generation,let handler{handler(generation,.loaded(nativeStartupMilestones))}
                let effect=audioStartup.reduce(.fileLoaded(selected:audioStartup.needsFileLoadedSelection && stringProperty(h,"current-tracks/audio/selected")=="yes",now:.now()))
                switch effect {
                case .attachDeferred(let primary):
                    attachDeferredAudioOnQueue(h, primary: primary)
                    if handle==nil{return}
                case .armDeadline:
                    checkAudio(h);if handle==nil{return}
                default: break
                }
                scheduleSurfaceResize()
            }else if event.event_id==MPV_EVENT_PLAYBACK_RESTART{
                if observesDirectSingleDURLCache {
                    observesDirectSingleDURLCache = false
                    mpv_unobserve_property(h, 6)
                }
                if !sawRestart,let generation,let handler{handler(generation,.restart(nativeStartupMilestones))};sawRestart=true;checkAudio(h);if handle==nil{return};reportReadyIfPossible(h)
                scheduleSurfaceResize()
            }else if event.event_id==MPV_EVENT_VIDEO_RECONFIG{
                // Wait for the VO to consume the temporary crop before restoring it.
                if let crop = resizeCrop, outputCrop(h) != crop.previousOutputCrop {
                    restoreResizeCrop(h, didReconfigure: true)
                } else {
                    scheduleSurfaceResize()
                }
            }else if event.event_id==MPV_EVENT_PROPERTY_CHANGE,event.reply_userdata==5{
                if let raw=event.data?.assumingMemoryBound(to:mpv_event_property.self).pointee,
                   raw.format==MPV_FORMAT_FLAG,let data=raw.data {
                    let reached=data.assumingMemoryBound(to:Int32.self).pointee != 0
                    if !reached {completionDelivered=false}
                    else if startupFileLoaded,reportedAdvancing,!audioStartup.active,!completionDelivered,
                            stringProperty(h,"eof-reached")=="yes" {
                        completionDelivered=true
                        if mpv_set_property_string(h,"pause","yes")>=0 {pausedIntent=true}
                        if let generation,let handler{handler(generation,.ended)}
                    }
                }
            }else if event.event_id==MPV_EVENT_PROPERTY_CHANGE,event.reply_userdata==4{
                if let raw=event.data?.assumingMemoryBound(to:mpv_event_property.self).pointee,
                   raw.format==MPV_FORMAT_FLAG,let data=raw.data,
                   data.assumingMemoryBound(to:Int32.self).pointee == 0 {
                    scheduleSurfaceResize()
                }
            }else if MPVAudioReadinessObserver.shouldWake(
                propertyID:event.event_id==MPV_EVENT_PROPERTY_CHANGE ? event.reply_userdata:nil,
                audioReconfigured:event.event_id==MPV_EVENT_AUDIO_RECONFIG,
                active:audioStartup.active && audioStartup.deadline != nil && generation != nil,
                fileLoaded:startupFileLoaded,attachPending:audioStartup.pendingCommand != nil){
                checkAudio(h);if handle==nil{return};reportReadyIfPossible(h)
            }else if event.event_id==MPV_EVENT_PROPERTY_CHANGE,event.reply_userdata==2{
                checkAudio(h);if handle==nil{return};reportReadyIfPossible(h)
            }else if event.event_id==MPV_EVENT_PROPERTY_CHANGE,event.reply_userdata==3,observesStartupVideo{
                if let raw=event.data?.assumingMemoryBound(to:mpv_event_property.self).pointee,
                   raw.format==MPV_FORMAT_DOUBLE,let value=raw.data{
                    let pos=value.assumingMemoryBound(to:Double.self).pointee
                    observeStartupVideoProgression(h, position: pos)
                }
            }else if event.event_id==MPV_EVENT_PROPERTY_CHANGE,event.reply_userdata==6,observesDirectSingleDURLCache{
                if sawRestart || startupFileLoaded {
                    observesDirectSingleDURLCache = false
                    mpv_unobserve_property(h, 6)
                } else if let raw=event.data?.assumingMemoryBound(to:mpv_event_property.self).pointee,
                   raw.format==MPV_FORMAT_DOUBLE,let value=raw.data {
                    let duration=value.assumingMemoryBound(to:Double.self).pointee
                    if duration.isFinite,duration>0,let activeGeneration=generation {
                        _ = nativeStartupMilestones?.recordDirectSingleDURLDemuxCache(
                            at: CACurrentMediaTime(),
                            attemptID: activeGeneration,
                            sawRestart: sawRestart
                        )
                        observesDirectSingleDURLCache = false
                        mpv_unobserve_property(h, 6)
                    }
                }
            }else if event.event_id==MPV_EVENT_END_FILE{
                let e=event.data?.assumingMemoryBound(to:mpv_event_end_file.self).pointee
                if let e,e.reason==MPV_END_FILE_REASON_ERROR{
                    if !reportedAdvancing && (audioStartup.experimentalRelayCommandID != nil || audioStartup.acceptedExperimentalRelay != nil) {
                        finishExperimentalAudioInconclusive();return
                    }
                    let receipt=generation.flatMap { owner in
                        MPVDirectVideoOpenReceipt.make(candidate:directVideoOnlyOpenCandidate,
                            attempt:.desktop(owner),expectedEntryID:directVideoOnlyOpenEntryID,
                            activeEntryID:directVideoOnlyOpenEntryID,endingEntryID:e.playlist_entry_id,
                            errorCode:e.error,fileLoaded:startupFileLoaded,externalAttachPending:audioStartup.pendingCommand != nil)
                    }
                    let message = mpv_error_string(e.error).map{String(cString:$0)} ?? "libmpv error (\(e.error))"
                    fail(e.error,message:message,videoReceipt:receipt);return
                }
                if audioStartup.active{finishAudioExhausted(reason:"endBeforeAudioReady");return}
                if let generation,let handler{handler(generation,.closed)};destroy();return
            }else if event.event_id==MPV_EVENT_SHUTDOWN{fail(-1,message:"mpvShutdown");return}
        }
    }
    /// Replace the original load watchdog as soon as an actual local trial
    /// spends its one deadline. Even audio readiness without video restart
    /// cannot reopen the ordinary 20-second recovery budget.
    private func armExperimentalStartupDeadline(){
        guard let deadline=audioStartup.experimentalOriginalDeadline,let id=generation else{return}
        loadDeadline?.cancel()
        let work=DispatchWorkItem{[weak self] in
            guard let self,self.generation==id,self.loadDeadline != nil,
                  self.experimentalStartupFenced,!self.reportedAdvancing else{return}
            self.finishExperimentalAudioInconclusive()
        }
        loadDeadline=work;queue.asyncAfter(deadline:deadline,execute:work)
    }
    private func observeStartupVideoProgression(_ h: OpaquePointer, position pos: Double) {
        guard observesStartupVideo else { return }
        let videoReady = isStartupVideoReady(h)
        let observedAt = CACurrentMediaTime()
        if startupVideoQualification.observe(position: pos, videoReady: videoReady, at: observedAt) {
            observesStartupVideo = false
            mpv_unobserve_property(h, 3)
            if let generation {
                if let onQualified = qualifiedDrawableObserver,
                   let measured = surface?.layer as? MacMeasuredMetalLayer {
                    qualifiedDrawableObserver = nil
                    measured.armQualified(id: generation, at: observedAt) { obsID, presentedAt, obsAt in
                        onQualified(obsID, observedAt, presentedAt, obsAt)
                    }
                }
                if let handler { handler(generation, .qualifiedVideoAdvancing(observedAt)) }
            }
        }
    }
    private func scheduleStartupVideoAdvanceRecheck(for id: UUID, step: Int) {
        let delaysMs: [Int] = [8, 8, 8, 12, 14]
        guard step < delaysMs.count else { return }
        queue.asyncAfter(deadline: .now() + .milliseconds(delaysMs[step])) { [weak self] in
            guard let self, self.generation == id, self.observesStartupVideo, let h = self.handle else { return }
            var pos: Double = 0
            if mpv_get_property(h, "time-pos", MPV_FORMAT_DOUBLE, &pos) >= 0 {
                self.observeStartupVideoProgression(h, position: pos)
            }
            if self.observesStartupVideo {
                self.scheduleStartupVideoAdvanceRecheck(for: id, step: step + 1)
            }
        }
    }
    private func isStartupVideoReady(_ h:OpaquePointer)->Bool {
        startupFileLoaded && sawRestart && reportedAdvancing && !audioStartup.active && !pausedIntent
            && hasHealthySelectedVideo(h)
            && stringProperty(h,"pause")=="no" && stringProperty(h,"seeking")=="no"
    }
    private func reportReadyIfPossible(_ h:OpaquePointer){
        guard sawRestart,!reportedAdvancing,!audioStartup.active else{return}
        // Keep normal local trial logic unchanged; revoked late raw cannot
        // quietly leave an unpaused old owner or publish an advancing event.
        guard lateDirectAudioAuthorization?() ?? true else{finishExperimentalAudioInconclusive();return}
        guard permitsExperimentalStartup() else{return}
        lateDirectAudioAuthorization=nil
        experimentalStartupAuthorization=nil
        reportedAdvancing=true;loadDeadline?.cancel();loadDeadline=nil
        let readyAt=CACurrentMediaTime()
        if var postVerify = pendingAudioPostVerifyTiming {
            postVerify.readyEmittedAt = readyAt
            pendingAudioPostVerifyTiming = nil
            nativeStartupMilestones?.audioPostVerifyTiming = postVerify
            if let generation, let observer = audioPostVerifyObserver {
                observer(generation, postVerify)
            }
        }
        if observesStartupVideo,startupVideoQualification.baseline==nil,isStartupVideoReady(h) {
            var pos:Double=0
            if mpv_get_property(h,"time-pos",MPV_FORMAT_DOUBLE,&pos)>=0 {
                _=startupVideoQualification.seedBaseline(position:pos,videoReady:true)
            }
            if let generation { scheduleStartupVideoAdvanceRecheck(for: generation, step: 0) }
        }
        if let generation,startupFileLoaded,!pausedIntent {
            (surface?.layer as? MacMeasuredMetalLayer)?.markRawReady(id:generation,at:readyAt)
        }
        if let generation,let handler{handler(generation,.advancing(readyAt))}
    }
    private func destroy(){
        if let generation{
            let measured = surface?.layer as? MacMeasuredMetalLayer
            measured?.cancelRaw(id:generation)
            measured?.cancelPrearmedQualified(id:generation)
        }
        resizeWork?.cancel()
        resizeWork = nil
        cropRestoreWork?.cancel()
        cropRestoreWork = nil
        resizeCrop = nil
        activeDemuxerBufferProfile = .nativeDefaults
        lastAppliedDemuxerCacheSecs=nil;lastAppliedDemuxerHysteresisSecs=nil
        drawableSize = nil
        lastResizeSize = .zero
        nativeStartupMilestones=nil;didReadStartupMediaSnapshot=false
        loadDeadline?.cancel();loadDeadline=nil;audioTimer?.cancel();audioTimer=nil
        if let handle,let pendingAudio=audioStartup.pendingCommand{mpv_abort_async_command(handle,pendingAudio)}
        backupProbeLease?.dispose();backupProbeLease=nil
        experimentalAudioAttachment?.discard();experimentalAudioAttachment=nil
        experimentalAudioLateTake?.discard();experimentalAudioLateTake=nil
        lateDirectAudioAuthorization=nil
        experimentalStartupAuthorization=nil
        directVideoOnlyOpenCandidate=nil;directVideoOnlyOpenEntryID=nil
        audioPendingEventTiming=nil;audioEvidenceSeekEpoch=0
        audioEvidenceCommandWallClock=nil;audioCommandAbortReason.removeAll(keepingCapacity:false)
        audioPostVerifyObserver=nil;pendingAudioPostVerifyTiming=nil;observesDirectSingleDURLCache=false
        generation=nil;handler=nil;qualifiedDrawableObserver=nil;audioEvidenceObserver=nil;audioEvidenceCandidates=[];audioEvidenceRound=0;audioEvidenceStart=nil;audioEvidenceCommand=nil;retainedAudioToken=nil;allowsRetainedCompatibility=false;audioStartup.reset();sawRestart=false;reportedAdvancing=false;observesStartupVideo=false;startupFileLoaded=false;startupVideoQualification=StartupDrawableQualification();pausedIntent=false;completionDelivered=false;failureURLs=[]
        if let h=handle{
            mpv_set_wakeup_callback(h,nil,nil)
            handle=nil
            mpv_terminate_destroy(h)
        }
        if let prewarmed=prewarmedHandle{
            prewarmedHandle=nil
            mpv_terminate_destroy(prewarmed.handle)
            let prewarmSurface=prewarmed.surface
            DispatchQueue.main.async{_ = prewarmSurface}
        }
        if let token{Unmanaged<WakeBox>.fromOpaque(token).release();self.token=nil}
        // Release layer on main after mpv teardown; no synchronous main dispatch.
        if let surface{self.surface=nil;DispatchQueue.main.async{_ = surface}}
    }
}
#endif
