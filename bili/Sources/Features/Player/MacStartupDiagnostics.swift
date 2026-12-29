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
        case pendingAtSnapshot, playable, transportFailure, httpFailure, transientUnavailable, unconfirmed
    }
    static func state(_ result: MPVAudioStartupPrecheck.ProbeDisposition) -> ProbeState {
        switch result {
        case .playable: .playable
        case .transportFailure: .transportFailure
        case .httpFailure: .httpFailure
        case .transientUnavailable: .transientUnavailable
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
        var openHeaderMs:Int?=nil
        var openInitializerMs:Int?=nil
        static func openInitialization(elapsedMs:Double,status:Int?,bytes:Int?,phase:String,
                                       headerMs:Int?=nil,initializerMs:Int?=nil)->Self {
            .init(elapsedMs:elapsedMs,status:status,bytes:bytes,urlErrorCode:nil,urlErrorMatchesRequest:nil,
                rangeHeaderPresent:nil,validPrefixHeaders:nil,encoding:nil,redirectResult:nil,targetHost:nil,
                targetScheme:nil,responseHost:nil,openInitializationPhase:phase,openHeaderMs:headerMs,openInitializerMs:initializerMs)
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
            if let openHeaderMs{values["openHeaderMs"]=openHeaderMs}
            if let openInitializerMs{values["openInitializerMs"]=openInitializerMs}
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

#if os(macOS)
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

#endif

/// Immutable JSON-compatible snapshot captured synchronously on the caller's thread
/// so ISO8601 formatting and JSONSerialization run asynchronously off MainActor.
nonisolated enum MacDiagJSONValue: Equatable, Sendable {
    case string(String)
    case bool(Bool)
    case int64(Int64)
    case uint64(UInt64)
    case double(Double)
    case null
    case array([MacDiagJSONValue])
    case object([String: MacDiagJSONValue])

    static func capture(_ raw: Any) -> MacDiagJSONValue? {
        if raw is NSNull {
            return .null
        }
        // Match exact Swift scalar metatypes first so Objective-C NSNumber bridging
        // cannot coerce numeric 0/1 to Bool or Bool true/false to Int/Double.
        switch type(of: raw) {
        case is Bool.Type:
            return .bool(raw as! Bool)
        case is Int.Type:
            return .int64(Int64(raw as! Int))
        case is Int64.Type:
            return .int64(raw as! Int64)
        case is Int32.Type:
            return .int64(Int64(raw as! Int32))
        case is Int16.Type:
            return .int64(Int64(raw as! Int16))
        case is Int8.Type:
            return .int64(Int64(raw as! Int8))
        case is UInt.Type:
            return .uint64(UInt64(raw as! UInt))
        case is UInt64.Type:
            return .uint64(raw as! UInt64)
        case is UInt32.Type:
            return .uint64(UInt64(raw as! UInt32))
        case is UInt16.Type:
            return .uint64(UInt64(raw as! UInt16))
        case is UInt8.Type:
            return .uint64(UInt64(raw as! UInt8))
        case is Double.Type:
            let value = raw as! Double
            return value.isFinite ? .double(value) : nil
        case is Float.Type:
            let value = raw as! Float
            return value.isFinite ? .double(Double(value)) : nil
        default:
            break
        }
        switch raw {
        case let value as String:
            return .string(value)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .bool(number.boolValue)
            }
            switch String(cString: number.objCType) {
            case "d", "f":
                let d = number.doubleValue
                return d.isFinite ? .double(d) : nil
            case "C", "S", "I", "L", "Q":
                return .uint64(number.uint64Value)
            default:
                return .int64(number.int64Value)
            }
        case let array as [Any]:
            var result: [MacDiagJSONValue] = []
            result.reserveCapacity(array.count)
            for item in array {
                guard let captured = capture(item) else { return nil }
                result.append(captured)
            }
            return .array(result)
        case let dict as [String: Any]:
            var result: [String: MacDiagJSONValue] = [:]
            result.reserveCapacity(dict.count)
            for (k, v) in dict {
                guard let captured = capture(v) else { return nil }
                result[k] = captured
            }
            return .object(result)
        default:
            return nil
        }
    }

    func toJSONObject() -> Any {
        switch self {
        case .string(let v): return v
        case .bool(let v): return NSNumber(value: v)
        case .int64(let v): return NSNumber(value: v)
        case .uint64(let v): return NSNumber(value: v)
        case .double(let v): return NSNumber(value: v)
        case .null: return NSNull()
        case .array(let items): return items.map { $0.toJSONObject() }
        case .object(let dict): return dict.mapValues { $0.toJSONObject() }
        }
    }
}

nonisolated struct MacImmutableDiagSnapshot: Equatable, Sendable {
    let capturedAt: Date
    let fields: [String: MacDiagJSONValue]

    static func capture(_ payload: [String: Any], at date: Date = Date()) -> Self? {
        var snapped: [String: MacDiagJSONValue] = [:]
        snapped.reserveCapacity(payload.count)
        for (key, value) in payload {
            guard let captured = MacDiagJSONValue.capture(value) else { return nil }
            snapped[key] = captured
        }
        return Self(capturedAt: date, fields: snapped)
    }

    func encodeJSONData(timestampFormatter: ISO8601DateFormatter) -> Data? {
        var row: [String: Any] = fields.mapValues { $0.toJSONObject() }
        row["ts"] = timestampFormatter.string(from: capturedAt)
        guard JSONSerialization.isValidJSONObject(row) else { return nil }
        return try? JSONSerialization.data(withJSONObject: row)
    }
}

/// Monotonic timestamps across detached preflight workers -> MainActor resume -> native enqueue.
nonisolated struct MacPreflightJoinTelemetry: Equatable, Sendable {
    let attempt: UUID
    var videoWorkerDoneAt: Double? = nil
    var videoActorReturnAt: Double? = nil
    var audioWorkerDoneAt: Double? = nil
    var audioActorReturnAt: Double? = nil
    var nativeEnqueueAt: Double? = nil

    var workerDoneAt: Double? {
        switch (videoWorkerDoneAt, audioWorkerDoneAt) {
        case let (v?, a?): return max(v, a)
        case let (v?, nil): return v
        case let (nil, a?): return a
        case (nil, nil): return nil
        }
    }
    var actorReturnAt: Double? {
        switch (videoActorReturnAt, audioActorReturnAt) {
        case let (v?, a?): return max(v, a)
        case let (v?, nil): return v
        case let (nil, a?): return a
        case (nil, nil): return nil
        }
    }

    private static func offsetMs(_ at: Double?, since base: Double) -> Double? {
        guard let at, at.isFinite, base.isFinite, at >= base else { return nil }
        return (at - base) * 1000
    }

    func evidenceFields(tapAt: Double) -> [String: String] {
        var result: [String: String] = [:]
        let samples: [(String, Double?)] = [
            ("workerDoneMs", workerDoneAt),
            ("actorReturnMs", actorReturnAt),
            ("nativeEnqueueMs", nativeEnqueueAt),
            ("videoWorkerDoneMs", videoWorkerDoneAt),
            ("videoActorReturnMs", videoActorReturnAt),
            ("audioWorkerDoneMs", audioWorkerDoneAt),
            ("audioActorReturnMs", audioActorReturnAt)
        ]
        for (key, value) in samples {
            if let ms = Self.offsetMs(value, since: tapAt) {
                result[key] = String(format: "%.1f", ms)
            }
        }
        if let w = workerDoneAt, let a = actorReturnAt, a >= w {
            result["workerToActorReturnMs"] = String(format: "%.1f", (a - w) * 1000)
        }
        if let a = actorReturnAt, let e = nativeEnqueueAt, e >= a {
            result["actorReturnToNativeEnqueueMs"] = String(format: "%.1f", (e - a) * 1000)
        }
        return result
    }

    func diagPayload(tapAt: Double?) -> [String: Any] {
        var result: [String: Any] = [:]
        if let tapAt {
            let samples: [(String, Double?)] = [
                ("workerDoneMs", workerDoneAt),
                ("actorReturnMs", actorReturnAt),
                ("nativeEnqueueMs", nativeEnqueueAt),
                ("videoWorkerDoneMs", videoWorkerDoneAt),
                ("videoActorReturnMs", videoActorReturnAt),
                ("audioWorkerDoneMs", audioWorkerDoneAt),
                ("audioActorReturnMs", audioActorReturnAt)
            ]
            for (key, value) in samples {
                if let ms = Self.offsetMs(value, since: tapAt) {
                    result[key] = ms
                }
            }
        }
        if let w = workerDoneAt, let a = actorReturnAt, a >= w {
            result["workerToActorReturnMs"] = (a - w) * 1000
        }
        if let a = actorReturnAt, let e = nativeEnqueueAt, e >= a {
            result["actorReturnToNativeEnqueueMs"] = (e - a) * 1000
        }
        return result
    }
}

/// Passive post-audio-verification sub-timestamps for measuring the verify -> unpause -> ready gap.
nonisolated struct MacAudioPostVerifyTiming: Equatable, Sendable {
    let audioVerifiedAt: Double
    let unpauseBeginAt: Double
    let unpauseDoneAt: Double
    var readyEmittedAt: Double? = nil

    private static func offsetMs(_ at: Double?, since base: Double) -> Double? {
        guard let at, at.isFinite, base.isFinite, at >= base else { return nil }
        return (at - base) * 1000
    }

    func evidenceFields(tapAt: Double) -> [String: String] {
        var result: [String: String] = [:]
        let samples: [(String, Double?)] = [
            ("audioVerifiedMs", audioVerifiedAt),
            ("unpauseBeginMs", unpauseBeginAt),
            ("unpauseDoneMs", unpauseDoneAt),
            ("readyEmittedMs", readyEmittedAt)
        ]
        for (key, value) in samples {
            if let ms = Self.offsetMs(value, since: tapAt) {
                result[key] = String(format: "%.1f", ms)
            }
        }
        if unpauseBeginAt >= audioVerifiedAt {
            result["verifiedToUnpauseMs"] = String(format: "%.1f", (unpauseBeginAt - audioVerifiedAt) * 1000)
        }
        if unpauseDoneAt >= unpauseBeginAt {
            result["unpauseDurationMs"] = String(format: "%.1f", (unpauseDoneAt - unpauseBeginAt) * 1000)
        }
        if let readyEmittedAt, readyEmittedAt >= unpauseDoneAt {
            result["unpauseToReadyMs"] = String(format: "%.1f", (readyEmittedAt - unpauseDoneAt) * 1000)
        }
        if let readyEmittedAt, readyEmittedAt >= audioVerifiedAt {
            result["verifiedToReadyMs"] = String(format: "%.1f", (readyEmittedAt - audioVerifiedAt) * 1000)
        }
        return result
    }

    func diagPayload(tapAt: Double?) -> [String: Any] {
        var result: [String: Any] = [:]
        if let tapAt {
            if let ms = Self.offsetMs(audioVerifiedAt, since: tapAt) { result["audioVerifiedMs"] = ms }
            if let ms = Self.offsetMs(unpauseBeginAt, since: tapAt) { result["unpauseBeginMs"] = ms }
            if let ms = Self.offsetMs(unpauseDoneAt, since: tapAt) { result["unpauseDoneMs"] = ms }
            if let ms = Self.offsetMs(readyEmittedAt, since: tapAt) { result["readyEmittedMs"] = ms }
        }
        if unpauseBeginAt >= audioVerifiedAt {
            result["verifiedToUnpauseMs"] = (unpauseBeginAt - audioVerifiedAt) * 1000
        }
        if unpauseDoneAt >= unpauseBeginAt {
            result["unpauseDurationMs"] = (unpauseDoneAt - unpauseBeginAt) * 1000
        }
        if let readyEmittedAt, readyEmittedAt >= unpauseDoneAt {
            result["unpauseToReadyMs"] = (readyEmittedAt - unpauseDoneAt) * 1000
        }
        if let readyEmittedAt, readyEmittedAt >= audioVerifiedAt {
            result["verifiedToReadyMs"] = (readyEmittedAt - audioVerifiedAt) * 1000
        }
        return result
    }
}

/// Passive SF-06 milestone observation for `directSingleDURL` opens.
/// `firstDemuxCacheAt` (`durlFirstDemuxCacheMs`) is strictly a passive libmpv
/// demuxer-cache marker (`demuxer-cache-duration > 0`), NOT a network first-byte
/// timestamp. Any sub-milestone not passively observable from libmpv—or any demux
/// cache observation arriving after `FILE_LOADED` or `PLAYBACK_RESTART`—emits
/// explicit `"unknown"`.
nonisolated struct MacDirectSingleDURLMilestones: Equatable, Sendable {
    static let unobservableValue = "unknown"
    static let directSingleDURLRouteKind = "directSingleDURL"
    static let demuxCacheMarkerSemantics = "demuxerCacheDurationPositiveNotNetworkFirstByte"

    static func routeKind(hasRelay: Bool, isProgressiveFastStart: Bool, isLocalFile: Bool = false) -> String {
        if hasRelay { return "relayDASH" }
        if !isLocalFile, isProgressiveFastStart { return directSingleDURLRouteKind }
        return "directDASH"
    }

    let routeKind: String
    let attemptID: UUID?
    var startFileAt: Double? = nil
    var fileLoadedAt: Double? = nil
    var restartAt: Double? = nil
    var firstDemuxCacheAt: Double? = nil
    var connectAt: Double? = nil
    var firstByteAt: Double? = nil
    var tailIndexAt: Double? = nil
    var retryCount: Int? = nil

    init(
        routeKind: String = directSingleDURLRouteKind,
        attemptID: UUID? = nil,
        startFileAt: Double? = nil,
        fileLoadedAt: Double? = nil,
        restartAt: Double? = nil,
        firstDemuxCacheAt: Double? = nil,
        connectAt: Double? = nil,
        firstByteAt: Double? = nil,
        tailIndexAt: Double? = nil,
        retryCount: Int? = nil
    ) {
        self.routeKind = routeKind
        self.attemptID = attemptID
        self.startFileAt = startFileAt
        self.fileLoadedAt = fileLoadedAt
        self.restartAt = restartAt
        self.firstDemuxCacheAt = firstDemuxCacheAt
        self.connectAt = connectAt
        self.firstByteAt = firstByteAt
        self.tailIndexAt = tailIndexAt
        self.retryCount = retryCount
    }

    func matches(attemptID expectedAttemptID: UUID?, expectedRouteKind: String? = nil) -> Bool {
        guard routeKind == Self.directSingleDURLRouteKind else { return false }
        if let expectedRouteKind, routeKind != expectedRouteKind {
            return false
        }
        if let expectedAttemptID {
            guard self.attemptID == expectedAttemptID else { return false }
        }
        return true
    }

    /// Records the first passive `demuxer-cache-duration > 0` demux-cache marker for
    /// this bound attempt strictly before `FILE_LOADED` and `PLAYBACK_RESTART`.
    @discardableResult
    mutating func recordFirstDemuxCache(
        at: Double,
        attemptID: UUID?,
        sawRestart: Bool = false
    ) -> Bool {
        guard routeKind == Self.directSingleDURLRouteKind,
              at.isFinite,
              firstDemuxCacheAt == nil,
              !sawRestart,
              restartAt == nil,
              fileLoadedAt == nil else { return false }
        if let boundAttempt = self.attemptID, attemptID != boundAttempt {
            return false
        }
        firstDemuxCacheAt = at
        return true
    }

    /// Validated startup demux-cache marker. Any timestamp at/after `restartAt`
    /// or after `fileLoadedAt` is treated as post-startup steady-state and emits `"unknown"`.
    var validFirstDemuxCacheAt: Double? {
        guard routeKind == Self.directSingleDURLRouteKind,
              let at = firstDemuxCacheAt, at.isFinite else { return nil }
        if let restartAt, at >= restartAt { return nil }
        if let fileLoadedAt, at > fileLoadedAt { return nil }
        return at
    }

    private static func formattedOffset(_ at: Double?, since tapAt: Double) -> String {
        guard let at, at.isFinite, tapAt.isFinite, at >= tapAt else { return unobservableValue }
        return String(format: "%.1f", (at - tapAt) * 1000)
    }

    func evidenceFields(tapAt: Double) -> [String: String] {
        var result: [String: String] = [
            "durlRouteKind": routeKind,
            "durlStartFileMs": Self.formattedOffset(startFileAt, since: tapAt),
            "durlFileLoadedMs": Self.formattedOffset(fileLoadedAt, since: tapAt),
            "durlFirstDemuxCacheMs": Self.formattedOffset(validFirstDemuxCacheAt, since: tapAt),
            "durlFirstDemuxCacheKind": Self.demuxCacheMarkerSemantics,
            "durlConnectMs": Self.formattedOffset(connectAt, since: tapAt),
            "durlFirstByteMs": Self.formattedOffset(firstByteAt, since: tapAt),
            "durlTailIndexMs": Self.formattedOffset(tailIndexAt, since: tapAt),
            "durlRetryCount": retryCount.map(String.init) ?? Self.unobservableValue
        ]
        if let startFileAt, let fileLoadedAt, fileLoadedAt >= startFileAt {
            result["durlStartFileToFileLoadedMs"] = String(format: "%.1f", (fileLoadedAt - startFileAt) * 1000)
        }
        return result
    }

    func diagPayload(tapAt: Double?) -> [String: Any] {
        func valueOrUnknown(_ at: Double?) -> Any {
            guard let tapAt, let at, at.isFinite, tapAt.isFinite, at >= tapAt else { return Self.unobservableValue }
            return (at - tapAt) * 1000
        }
        var result: [String: Any] = [
            "durlRouteKind": routeKind,
            "durlStartFileMs": valueOrUnknown(startFileAt),
            "durlFileLoadedMs": valueOrUnknown(fileLoadedAt),
            "durlFirstDemuxCacheMs": valueOrUnknown(validFirstDemuxCacheAt),
            "durlFirstDemuxCacheKind": Self.demuxCacheMarkerSemantics,
            "durlConnectMs": valueOrUnknown(connectAt),
            "durlFirstByteMs": valueOrUnknown(firstByteAt),
            "durlTailIndexMs": valueOrUnknown(tailIndexAt),
            "durlRetryCount": retryCount ?? Self.unobservableValue
        ]
        if let startFileAt, let fileLoadedAt, fileLoadedAt >= startFileAt {
            result["durlStartFileToFileLoadedMs"] = (fileLoadedAt - startFileAt) * 1000
        }
        return result
    }
}

/// Passive monotonic network start/end clocks (`CACurrentMediaTime()`) recorded at
/// existing URLSession task resume and completion boundaries for `/view` and WBI.
/// Performs zero extra requests; any unobserved or pre-tap field emits `"unknown"`.
nonisolated struct MacStartupNetworkClock: Equatable, Sendable {
    static let unobservableValue = "unknown"
    var viewNetworkStartAt: Double? = nil
    var viewNetworkEndAt: Double? = nil
    var wbiNetworkStartAt: Double? = nil
    var wbiNetworkEndAt: Double? = nil

    private static func formattedOffset(_ at: Double?, since tapAt: Double) -> String {
        guard let at, at.isFinite, tapAt.isFinite, at >= tapAt else { return unobservableValue }
        return String(format: "%.1f", (at - tapAt) * 1000)
    }

    private static func formattedDuration(start: Double?, end: Double?) -> String {
        guard let start, let end, start.isFinite, end.isFinite, end >= start else { return unobservableValue }
        return String(format: "%.1f", (end - start) * 1000)
    }

    func evidenceFields(tapAt: Double) -> [String: String] {
        [
            "viewNetworkStartMs": Self.formattedOffset(viewNetworkStartAt, since: tapAt),
            "viewNetworkEndMs": Self.formattedOffset(viewNetworkEndAt, since: tapAt),
            "viewNetworkDurationMs": Self.formattedDuration(start: viewNetworkStartAt, end: viewNetworkEndAt),
            "wbiNetworkStartMs": Self.formattedOffset(wbiNetworkStartAt, since: tapAt),
            "wbiNetworkEndMs": Self.formattedOffset(wbiNetworkEndAt, since: tapAt),
            "wbiNetworkDurationMs": Self.formattedDuration(start: wbiNetworkStartAt, end: wbiNetworkEndAt)
        ]
    }
}
