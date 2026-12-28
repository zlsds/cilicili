import Foundation

/// One optional, bounded C1 observation. It owns no task, lease, URL or
/// routing authority. Times share the same monotonic clock and attempt.
nonisolated struct MacAudioProofObservation:Sendable {
    enum Phase:String,Sendable {
        case awaitingWinner,noWinner,ownerChanged,bindRejected,tailPreparing,tailReturned,tailTransportError,openInitializerPublished
    }
    let attempt:UUID
    let startedAt:Double
    var phase:Phase = .awaitingWinner
    var winnerDisposition:MPVAudioStartupPrecheck.FirstByteEvidence.PrefixTakeDisposition?
    var prepareDisposition:MPVStableVideoRangeRelay.ExperimentalAudioPreparationDisposition?
    var winnerAt:Double?
    var boundAt:Double?
    var tailAt:Double?
    func fields(nativeGateAt:Double)->[String:Any]{
        var fields:[String:Any]=["c1ObservationPhase":phase.rawValue]
        if let winnerDisposition{fields["c1ProofProducerDisposition"]=winnerDisposition.rawValue}
        if let prepareDisposition{fields["c1PrepareDisposition"]=prepareDisposition.rawValue}
        for (key,value) in [("c1OriginToPrecheckObservedMs",winnerAt),("c1OriginToBoundMs",boundAt),
                            ("c1OriginToTailResultMs",tailAt),("c1OriginToNativeGateMs",Optional(nativeGateAt))]{
            if let value,value.isFinite,startedAt.isFinite,value>=startedAt{fields[key]=(value-startedAt)*1000}
        }
        return fields
    }
}

/// Attempt-local diagnostics. URL itself is never included in the serialized row.
/// Counts cover all unique candidate URLs; emitted detail is capped.
nonisolated enum MacAudioCandidateDiagnostics {
    enum ProbeState: String, Sendable {
        case pendingAtSnapshot, playable, transportFailure, httpFailure, unconfirmed
    }
    static func state(_ result: MPVAudioStartupPrecheck.ProbeDisposition) -> ProbeState {
        switch result {
        case .playable: .playable
        case .transportFailure: .transportFailure
        case .httpFailure: .httpFailure
        case .unconfirmed: .unconfirmed
        }
    }
    /// Fixed-shape, response-only evidence from the existing GET; no extra
    /// network work and no Location / header values / URLs / arbitrary error strings.
    struct ProbeDetail: Sendable {
        let elapsedMs: Double
        let status: Int?
        let bytes: Int?
        let urlErrorCode: Int?
        let urlErrorMatchesRequest: Bool?
        let rangeHeaderPresent: Bool?
        let validPrefixHeaders: Bool?
        let encoding: String?
        let redirectResult: String?
        let targetHost: String?
        let targetScheme: String?
        let responseHost: String?
        var proofStrongETag:Bool?=nil
        var proofExactResponder:Bool?=nil
        var openInitializationPhase:String?=nil
        static func openInitialization(elapsedMs:Double,status:Int?,bytes:Int?,phase:String)->Self {
            .init(elapsedMs:elapsedMs,status:status,bytes:bytes,urlErrorCode:nil,urlErrorMatchesRequest:nil,
                rangeHeaderPresent:nil,validPrefixHeaders:nil,encoding:nil,redirectResult:nil,targetHost:nil,
                targetScheme:nil,responseHost:nil,openInitializationPhase:phase)
        }

        static func response(_ response: HTTPURLResponse, requestedURL: URL, bytes: Int,
                             prefix: Int, elapsedMs: Double, confirmedRedirectStatus:Int?=nil,
                             observesWinnerProof:Bool=false) -> Self {
            let rawEncoding=response.value(forHTTPHeaderField:"Content-Encoding")?.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
            let encoding = (rawEncoding == nil || rawEncoding == "" || rawEncoding == "identity") ? "identityOrAbsent":"other"
            var redirectResult:String?,targetHost:String?,targetScheme:String?
            if [301,302,303,307,308].contains(response.statusCode) {
                if let rawLocation=response.value(forHTTPHeaderField:"Location")?.trimmingCharacters(in:.whitespacesAndNewlines),
                   !rawLocation.isEmpty,let target=URL(string:rawLocation,relativeTo:response.url ?? requestedURL)?.absoluteURL {
                    redirectResult=SharedMediaProbeRedirectFence.permitsRedirect(original:requestedURL,target:target)
                        ? "permittedTargetNotFollowed":"disallowedTarget"
                    targetHost=MPVStableVideoRangeRelay.strictCDNHostLabel(for:target.host)
                    switch target.scheme?.lowercased() {case "https":targetScheme="https";case "http":targetScheme="http";default:targetScheme="other"}
                } else {redirectResult="missingOrInvalidLocation"}
            }
            if confirmedRedirectStatus != nil {redirectResult="observedRedirectDenied"}
            return .init(elapsedMs:elapsedMs,status:response.statusCode,bytes:bytes,urlErrorCode:nil,urlErrorMatchesRequest:nil,
                rangeHeaderPresent:response.value(forHTTPHeaderField:"Content-Range") != nil,
                validPrefixHeaders:SharedBoundedPrefixProbe.expectedPrefixByteCount(response,limit:prefix,requireExactPrefix:prefix>1) != nil,
                encoding:encoding,redirectResult:redirectResult,targetHost:targetHost,targetScheme:targetScheme,
                responseHost:MPVStableVideoRangeRelay.strictCDNHostLabel(for:response.url?.host),
                proofStrongETag:observesWinnerProof ? HLSRemoteObjectIdentityValidator.strongQuotedETag(response.value(forHTTPHeaderField:"ETag")) != nil:nil,
                proofExactResponder:observesWinnerProof ? response.url?.absoluteString==requestedURL.absoluteString:nil)
        }
        static func failure(_ error: Error, elapsedMs: Double,requestedURL:URL?=nil,confirmedRedirectStatus:Int?=nil) -> Self {
            let urlError=error as? URLError
            let match=requestedURL.flatMap{requested in urlError?.failingURL.map{$0==requested}}
            return .init(elapsedMs:elapsedMs,status:confirmedRedirectStatus,bytes:nil,urlErrorCode:urlError?.code.rawValue,
                  urlErrorMatchesRequest:match,rangeHeaderPresent:nil,validPrefixHeaders:nil,encoding:nil,
                  redirectResult:confirmedRedirectStatus == nil ? nil:"observedRedirectDenied",targetHost:nil,targetScheme:nil,responseHost:nil)
        }
        var payload:[String:Any]{
            var values:[String:Any]=["probeMs":elapsedMs]
            if let openInitializationPhase{values["openInitializationPhase"]=openInitializationPhase}
            if let status{values["httpStatus"]=status};if let bytes{values["readBytes"]=bytes}
            if let urlErrorCode{values["urlErrorCode"]=urlErrorCode}
            if let urlErrorMatchesRequest{values["urlErrorMatchesRequest"]=urlErrorMatchesRequest}
            if let rangeHeaderPresent{values["hasContentRange"]=rangeHeaderPresent}
            if let validPrefixHeaders{values["validPrefixHeaders"]=validPrefixHeaders}
            if let encoding{values["encodingKind"]=encoding}
            if let redirectResult{values["redirectResult"]=redirectResult}
            if let targetHost{values["redirectTargetHost"]=targetHost}
            if let targetScheme{values["redirectTargetScheme"]=targetScheme}
            if let responseHost{values["responseHost"]=responseHost}
            if let proofStrongETag{values["proofStrongETag"]=proofStrongETag}
            if let proofExactResponder{values["proofExactResponder"]=proofExactResponder}
            return values
        }
    }
    struct Candidate: Sendable {
        let index: Int, host: String, kind: String, role: String, probe: String
        let detail: ProbeDetail?
        var payload: [String: Any] {
            var row:[String:Any]=["index":index,"host":host,"kind":kind,"role":role,"probe":probe]
            if let detail {row.merge(detail.payload){_,new in new}}
            return row
        }
    }
    struct Summary: Sendable {
        let rows: [Candidate]
        let cleanCount: Int, mcdnCount: Int, knownFailedCount: Int, cleanNotInNativeOutcome: Int, unresolvedCleanNotInNativeOutcome: Int, cappedCount: Int
        var payload: [String: Any] {
            ["candidates":rows.map(\.payload),"cleanCount":cleanCount,"mcdnCount":mcdnCount,
             "knownFailedCount":knownFailedCount,"cleanNotInNativeOutcome":cleanNotInNativeOutcome,"unresolvedCleanNotInNativeOutcome":unresolvedCleanNotInNativeOutcome,"cappedCount":cappedCount]
        }
    }
    static func summarize(runnable: [URL], knownFailed: [URL], observations: [URL: ProbeState],
                          selected: String?, fallback: [String], details:[URL:ProbeDetail]=[:]) -> Summary {
        let urls = (runnable + knownFailed).removingDuplicates()
        let known = Set(knownFailed)
        let fallbackSet = Set(fallback)
        var clean = 0, mcdn = 0, omittedClean = 0, unresolvedOmittedClean = 0
        let rows = urls.enumerated().map { index, url -> Candidate in
            let isMCDN = url.isPCDNOrMCDNURL
            if isMCDN { mcdn += 1 } else { clean += 1 }
            let selectedMatch = selected == url.absoluteString
            let fallbackMatch = fallbackSet.contains(url.absoluteString)
            let role = selectedMatch ? "primary" : fallbackMatch ? "nativeFallback" : known.contains(url) ? "knownFailed" : "notInNativeOutcome"
            if !isMCDN && !selectedMatch && !fallbackMatch {
                omittedClean += 1
                if !known.contains(url), observations[url] != .transportFailure, observations[url] != .httpFailure {
                    unresolvedOmittedClean += 1
                }
            }
            return Candidate(index:index,host:MPVStableVideoRangeRelay.strictCDNHostLabel(for:url.host),
                kind:isMCDN ? "mcdnOrPCDN":"clean",role:role,probe:known.contains(url) ? "knownFailedHost" : observations[url]?.rawValue ?? "notStartedAtSnapshot",detail:details[url])
        }
        return Summary(rows:Array(rows.prefix(32)),cleanCount:clean,mcdnCount:mcdn,knownFailedCount:known.count,
            cleanNotInNativeOutcome:omittedClean,unresolvedCleanNotInNativeOutcome:unresolvedOmittedClean,cappedCount:max(0,rows.count-32))
    }
}

/// One publication for a control-poll diagnostic snapshot. Raw sample cadence,
/// precision and JSONL logging stay unchanged; equal samples don't invalidate UI.
struct MacPlaybackDiagnosticsSnapshot: Equatable {
    var voDrop: Int64?, decDrop: Int64?
    var pausedForCache = false, cacheStallCount = 0
    var cacheBuffering: Double?, cacheDuration: Double?
    var avsyncMs: Double?, maxAvsyncMs: Double?
    var containerFps: Double?, estimatedVfFps: Double?
    var hwdecCurrent: String?
    var presentStats: MacMeasuredMetalLayer.PresentationStats?
}
