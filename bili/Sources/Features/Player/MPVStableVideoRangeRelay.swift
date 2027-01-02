import Foundation
import Network
import os
import QuartzCore
import Security
import Synchronization

/// Feature gate for the MPV video-only stable HTTP Range relay.
/// Default is ON; can be disabled via UserDefaults key `storageKey`.
/// Strictly fails closed to direct MPV playback whenever preflight or identity checks fail.
nonisolated enum MPVStableVideoRangeRelayPolicy {
    static let storageKey = "cc.bili.playback.mpvStableVideoRangeRelayEnabled.v1"
    static let defaultIsEnabled = true
    static let maxActiveConnections = 4
    static let maxHeaderBytes = 64 * 1024
    static let headerReadTimeoutNanoseconds: Int = 3_000_000_000
    static let maxTotalSessionResumes = 8
    static let maxNewEpochRescues = 2
    static let budgetReplenishCooldownSeconds: TimeInterval = 10.0
    static let maxRedirects = 5
    static let preflightTimeoutNanoseconds: UInt64 = 2_500_000_000
    static let videoOpenRangeTrialMaxBudgetSeconds: TimeInterval = 0.65
    /// Preflight first-byte latency above this threshold is recorded as a slow startup
    /// so consistently slow CDN mirrors are demoted in route health without hardcoded hostnames.
    static let slowStartupPreflightMilliseconds = 250
    /// Tiered video startup hedge delays (aligned with audio startup hedging):
    /// - Fast stable primary (<130ms, >=2 samples): 130ms (zero extra traffic for fast legs)
    /// - Moderate or single-sample primary (130-179ms or 1 sample): 80ms
    /// - Cold (0 samples) or medium (180-249ms) cross-vendor backup: 40ms
    /// - Slow (>=250ms), degraded, or slow-avoided primary with distinct host backup: 0ms
    static let fastStablePrimaryHedgeDelayNanoseconds: UInt64 = 130_000_000
    static let moderatePrimaryHedgeDelayNanoseconds: UInt64 = 80_000_000
    static let coldOrMediumCrossVendorHedgeDelayNanoseconds: UInt64 = 40_000_000
    static let immediateSlowPrimaryHedgeDelayNanoseconds: UInt64 = 0
    static let slowPrimaryHedgeDelayNanoseconds: UInt64 = 40_000_000
    static let slowPrimaryHedgeThresholdMilliseconds = 250
    /// Minimum remaining budget inside the fixed 2.5s startup deadline before attempting
    /// a single sequential backup anchor probe (leaves headroom for backup probe + listener bind).
    static let minimumBackupProbeRemainingSeconds: TimeInterval = 0.6
    /// Per-leg idle stall timeout (leaves 3.2s failover headroom inside `downstreamSilentDeadlineSeconds`).
    static let remoteStallTimeoutSeconds: TimeInterval = 1.6
    /// Hard total silence deadline from last verified downstream byte (`1.2s` margin below MPV `rw_timeout=6s`).
    static let downstreamSilentDeadlineSeconds: TimeInterval = 4.8
    /// Decoupled CFNetwork safety fallback (NOT clamped to 1.6/4.8s) so local sink backpressure
    /// never triggers a premature URLSession timeout; watchdog enforces 1.6/4.8s separately.
    static let transportSafetyTimeoutSeconds: TimeInterval = 20.0
    static let stableProgressResetBytes: Int64 = 256 * 1024
    static let stableProgressResetSeconds: TimeInterval = 3.0
    /// Streaming resource timeout (7 days): prevents URLSession's shared 18s absolute cap
    /// from aborting healthy long-lived buffered/backpressured MPV video downloads.
    static let streamingResourceTimeoutSeconds: TimeInterval = 604_800

    static func stored(in userDefaults: UserDefaults = .standard) -> Bool {
        userDefaults.object(forKey: storageKey) as? Bool ?? defaultIsEnabled
    }
}

/// A strict bytes=0-0 object proof needs exactly one received byte and normal
/// EOF, not merely a successful Content-Range/ETag header. The existing bounded
/// deadline remains a soft timeout; it is not a deterministic identity rejection.
nonisolated enum MPVRelayAnchorBodyVerifier {
    enum Evidence:Sendable,Equatable { case exactByteEOF,emptyEOF,invalidLength,timedOut }
    static func verify(_ chunks:AsyncThrowingStream<Data,Error>,deadlineAt:CFTimeInterval) async throws -> Evidence {
        try Task.checkCancellation()
        let now=CACurrentMediaTime()
        let bodyDeadline=min(deadlineAt,now+0.35)
        guard bodyDeadline>now else{return .timedOut}
        let nanoseconds=UInt64((bodyDeadline-now)*1_000_000_000)
        let evidence=try await PendingTaskDeadline.value(within:nanoseconds){
            var received=0
            for try await chunk in chunks{
                try Task.checkCancellation()
                guard chunk.count<=1-received else{return Evidence.invalidLength}
                received+=chunk.count
            }
            try Task.checkCancellation()
            return received==1 ? Evidence.exactByteEOF:Evidence.emptyEOF
        }
        try Task.checkCancellation()
        // PendingTaskDeadline uses relative waiters; do not accept evidence
        // delivered after the original absolute deadline if scheduling races.
        guard CACurrentMediaTime()<=bodyDeadline else{return .timedOut}
        return evidence ?? .timedOut
    }
}

/// Local proof deadline expired after strict response headers were validated.
/// This is not a CFNetwork request timeout or evidence of a failed CDN host.
nonisolated struct MPVRelayAnchorBodyProofTimeout: Error, Sendable {}

/// Strict 206 bytes=0-0 headers followed by a normal, byte-empty EOF.
/// Evidence against this exact URL for the attempt, never an entire CDN host.
nonisolated struct MPVRelayAnchorEmptyBodyEOF: Error, Sendable {}

/// Explicit representation and session scope bound to a single relay instance.
/// Approved URLs come strictly from the selected `DASHStream` representation.
nonisolated struct MPVStableVideoRangeRelayScope: Equatable, Sendable {
    struct RouteSummary: Equatable, Sendable {
        let preferredHostMissing: Bool
        let declaredCount: Int
        let eligibleCount: Int
        let mode: String
        let hintAgeSeconds: TimeInterval?
        let scopeSummary: String
    }

    let sessionID: String
    let accountScope: String?
    let representationID: String
    let approvedURLs: [URL]
    var isAutomaticSelection: Bool = false
    var routeSummary: RouteSummary? = nil

    enum Rejection: String, Error {
        case disabled, notVideo, live, noRepresentation, selectedURLDisallowed, selectedNotAdvertised
    }

    static func declaredRepresentationID(_ stream:DASHStream)->String {
        "id=\(stream.id.map(String.init) ?? "-");codecs=\(stream.codecs ?? "-");bw=\(stream.bandwidth.map(String.init) ?? "-")"
    }

#if os(iOS)
    @MainActor
    static func make(
        source: PlayerStreamSource,
        selectedVideoURL: URL,
        sessionID: String = UUID().uuidString,
        accountScope: String? = nil,
        approvedDeclaredOrder: [URL]? = nil,
        routeSummary: RouteSummary? = nil
    ) -> MPVStableVideoRangeRelayScope? {
        try? resolve(
            source: source, selectedVideoURL: selectedVideoURL, sessionID: sessionID,
            accountScope: accountScope, approvedDeclaredOrder: approvedDeclaredOrder,
            routeSummary: routeSummary).get()
    }

    @MainActor
    static func resolve(
        source: PlayerStreamSource, selectedVideoURL: URL, sessionID: String, accountScope: String? = nil,
        approvedDeclaredOrder: [URL]? = nil,
        routeSummary: RouteSummary? = nil,
        excludedFailedURLs: Set<URL> = []
    ) -> Result<Self, Rejection> {
        guard source.playbackContentMode == .video else { return .failure(.notVideo) }
        guard !source.isLiveStream else { return .failure(.live) }
        guard let stream = source.videoStream else { return .failure(.noRepresentation) }
        return resolveDeclaredVideo(stream:stream, selectedVideoURL:selectedVideoURL,
          sessionID:sessionID, accountScope:accountScope, cdnPreference:source.cdnPreference,
          usesAutomaticSelection:source.usesAutomaticCDNSelection, approvedDeclaredOrder:approvedDeclaredOrder,
          routeSummary:routeSummary,
          excludedFailedURLs:excludedFailedURLs)
    }
#endif
    /// A single declared integrated A/V object is not a DASH representation.
    /// Speculative native standby may pin exactly this signed object, never
    /// synthesize an alternate route or a separate audio declaration.
    static func resolveDeclaredProgressive(plan:MacDeclaredPlaybackPlan,sessionID:String,now:Date=Date())->Self? {
        guard let manifest=plan.manualManifest,manifest.cid>0,!manifest.bvid.isEmpty,
              let video=plan.variant.videoURL,
              let exact=SharedReferenceDASHPreparation.progressiveDeclaredURL(video,plan:plan,now:now),
              plan.scope.isCurrent() else{return nil}
        return .init(sessionID:sessionID,
            accountScope:"\(plan.accountMID.map(String.init) ?? "guest")|\(plan.credentialVersion)",
            representationID:"progressive:durl1;\(manifest.bvid);\(manifest.cid);q=\(plan.variant.quality)",
            approvedURLs:[exact],isAutomaticSelection:false)
    }

    /// Shared renderer-independent scope factory. Caller supplies the exact declared video
    /// representation and account-scoped route plan, never an arbitrary host.
    static func resolveDeclaredVideo(
        stream:DASHStream, selectedVideoURL:URL, sessionID:String,accountScope:String?=nil,
        cdnPreference:PlaybackCDNPreference,usesAutomaticSelection:Bool,
        approvedDeclaredOrder:[URL]?=nil,
        routeSummary:RouteSummary?=nil,
        excludedFailedURLs:Set<URL>=[],
        excludeBiliMCDN:Bool=SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN(),
        allowSameOriginEstgMirrorAcceleration:Bool=SharedDeclaredPlaybackNetworkSelection.allowsSameOriginEstgMirrorAcceleration()
    )->Result<Self,Rejection>{
        func allowed(_ url:URL)->Bool { DASHAudioRecovery.accepts(url) && SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(url,excludeBiliMCDN:excludeBiliMCDN) }
        guard allowed(selectedVideoURL) else { return .failure(.selectedURLDisallowed) }

        let advertised = ([URL(string: stream.baseURL)].compactMap { $0 } + stream.backupPlayURLs)
        let admittedSet = SameOriginEstgMirrorAcceleration.admittedURLSet(
            for: stream,
            excludeBiliMCDN: excludeBiliMCDN,
            enabled: usesAutomaticSelection && allowSameOriginEstgMirrorAcceleration)
        // An earlier host hint (or legacy approved-rescue argument) is
        // not declaration authority. Only intact current representation URLs
        // (plus opt-in same-origin estg* mirrors when explicitly enabled)
        // are permitted as relay origins. Restore an actual same-origin
        // declared manual route rather than playing a rewritten signature.
        let anchor: URL
        if admittedSet.contains(selectedVideoURL) {
            anchor = selectedVideoURL
        } else {
            guard !usesAutomaticSelection,
                  let selected = URLComponents(url: selectedVideoURL, resolvingAgainstBaseURL: false),
                  let preferredHost = cdnPreference.host?.lowercased(),
                  preferredHost == selectedVideoURL.host?.lowercased(),
                  let declared = advertised.first(where: { candidate in
                    guard allowed(candidate),
                          let item = URLComponents(url: candidate, resolvingAgainstBaseURL: false)
                    else { return false }
                    return item.host?.lowercased() == preferredHost
                        && (item.port ?? 443) == (selected.port ?? 443)
                        && item.percentEncodedPath == selected.percentEncodedPath
                  })
            else { return .failure(.selectedNotAdvertised) }
            anchor = declared
        }

        let preferredOrder: [URL]
        if let approvedDeclaredOrder {
            preferredOrder = approvedDeclaredOrder.filter { admittedSet.contains($0) }
        } else {
            preferredOrder = stream.playbackURLCandidates(cdnPreference: cdnPreference,excludeBiliMCDN:excludeBiliMCDN)
                .filter { admittedSet.contains($0) }
        }
        let restoredManualAnchor = anchor != selectedVideoURL && !usesAutomaticSelection
        let shouldFilterFailed = usesAutomaticSelection && !excludedFailedURLs.isEmpty
        var seen = Set<URL>()
        let approved = ([anchor] + preferredOrder + advertised).filter {
            allowed($0)
                && (!shouldFilterFailed || $0 == anchor || !excludedFailedURLs.contains($0))
                && (!restoredManualAnchor || ($0.host?.lowercased() == anchor.host?.lowercased() && ($0.port ?? 443) == (anchor.port ?? 443)))
                && seen.insert($0).inserted
        }

        let repID = declaredRepresentationID(stream)
        return .success(MPVStableVideoRangeRelayScope(
            sessionID: sessionID,
            accountScope: accountScope,
            representationID: repID,
            approvedURLs: approved,
            isAutomaticSelection: usesAutomaticSelection,
            routeSummary: routeSummary))
    }
}

nonisolated struct MPVRelayHealthLeg: Sendable {
    let url: URL
    let scope: PlaybackCDNRouteHealthScope
    enum ResponderEvidence: Sendable, Equatable { case notObserved, sameEndpoint, differentOrUnknown }
    var responderEvidence: ResponderEvidence = .notObserved
    var nativeVideoLegToFirstObservedBodyMilliseconds: Int? = nil

    static func sameEndpoint(_ requested:URL,_ observed:URL?)->Bool {
        guard let observed,let requestedHost=requested.host?.lowercased().trimmingCharacters(in:CharacterSet(charactersIn:".")),
              let observedHost=observed.host?.lowercased().trimmingCharacters(in:CharacterSet(charactersIn:".")),
              !requestedHost.isEmpty,requestedHost==observedHost,
              let scheme=requested.scheme?.lowercased(),scheme==observed.scheme?.lowercased() else{return false}
        let defaultPort=scheme=="https" ? 443 : 80
        return (requested.port ?? defaultPort)==(observed.port ?? defaultPort)
    }

    enum Outcome: Sendable {
        case delivered
        case upstreamError(Error)
    }

    func verdict(
        _ outcome: Outcome, current: PlaybackCDNRouteHealthScope, offline: Bool, cancelled: Bool
    ) -> Bool? {
        // This verdict feeds a host-level store, not the exact requested-URL
        // route state. A valid redirect may succeed as a route but is not proof
        // that the source host served (or failed to serve) this media.
        guard !cancelled,!offline,scope==current,responderEvidence != .differentOrUnknown else{return nil}
        switch outcome {
        case .delivered: return responderEvidence == .sameEndpoint ? true:nil
        case .upstreamError(let error):
            guard !(error is MPVRelayAnchorBodyProofTimeout),
                  !(error is MPVRelayAnchorEmptyBodyEOF),
                  let urlError = error as? URLError else { return nil }
            let failingURL = urlError.failingURL
                ?? (urlError.userInfo[NSURLErrorFailingURLStringErrorKey] as? String).flatMap(URL.init(string:))
            if let failingURL {
                guard Self.sameEndpoint(url, failingURL) else { return nil }
            } else {
                guard responderEvidence == .sameEndpoint else { return nil }
            }
            switch urlError.code {
            case .timedOut,
                 .cannotFindHost,
                 .cannotConnectToHost,
                 .networkConnectionLost,
                 .dnsLookupFailed,
                 .secureConnectionFailed,
                 .serverCertificateHasBadDate,
                 .serverCertificateUntrusted,
                 .serverCertificateHasUnknownRoot,
                 .serverCertificateNotYetValid:
                return false
            default: return nil
            }
        }
    }
}

/// One optional, one-shot exact native startup admission on an existing relay.
nonisolated struct MPVNativeVideoBodyHealthAdmission: Equatable, Sendable {
    let sessionID: String
    let scope: PlaybackCDNRouteHealthScope
    let deadline: CFTimeInterval
    static func permitsSource(automatic:Bool,usedRescue:Bool)->Bool { automatic && !usedRescue }
    func permitsFirstGET(sessionID:String,epoch:UInt64,now:CFTimeInterval,getCount:Int,start:Int64,openEnded:Bool)->Bool {
        self.sessionID==sessionID && scope.networkGeneration==epoch && now.isFinite && now<=deadline &&
            getCount==1 && start==0 && openEnded
    }
    func permitsDelivery(epoch:UInt64,sequence:UInt64,handoff:Bool,cancelled:Bool)->Bool {
        scope.networkGeneration==epoch && sequence==1 && !handoff && !cancelled
    }
}

/// One per downstream GET. Only upstream reads can report failures. Validator,
/// loopback writes and switching to another declared host never enter this path.
nonisolated final class MPVRelayHealthTransport: HLSRemoteRangeTransport {
    let upstream: any HLSRemoteRangeTransport
    private struct Attempt: Sendable {
        let leg: MPVRelayHealthLeg
        let probeBytes = OSAllocatedUnfairLock(initialState: 0)
        let responder = OSAllocatedUnfairLock(initialState:MPVRelayHealthLeg.ResponderEvidence.notObserved)
        func observe(_ response:URLResponse){
            responder.withLock{$0=MPVRelayHealthLeg.sameEndpoint(leg.url,response.url) ? .sameEndpoint:.differentOrUnknown}
        }
        func observedLeg()->MPVRelayHealthLeg{
            var snapshot=leg;snapshot.responderEvidence=responder.withLock{$0};return snapshot
        }
    }
    private let active = OSAllocatedUnfairLock<Attempt?>(initialState: nil)
    private let record: (@Sendable (MPVRelayHealthLeg, MPVRelayHealthLeg.Outcome) -> Void)?

    init(upstream: any HLSRemoteRangeTransport,
         record: (@Sendable (MPVRelayHealthLeg, MPVRelayHealthLeg.Outcome) -> Void)? = nil) {
        self.upstream = upstream
        self.record = record
    }

    func start(request: URLRequest) -> any HLSRemoteRangeTransportStream {
        wrap(request:request,maximumParkedBytes:nil)!
    }
    func startParked(request:URLRequest,maximumBytes:Int)->(any HLSRemoteRangeTransportStream)? {
        wrap(request:request,maximumParkedBytes:maximumBytes)
    }
    private func wrap(request:URLRequest,maximumParkedBytes:Int?)->(any HLSRemoteRangeTransportStream)? {
        let attempt = request.url.map { Attempt(leg: MPVRelayHealthLeg(url: $0, scope: .current())) }
        active.withLock { $0 = attempt }
        let stream:any HLSRemoteRangeTransportStream
        if let maximumParkedBytes {
            guard let parked=upstream.startParked(request:request,maximumBytes:maximumParkedBytes) else{return nil}
            stream=parked
        } else{stream=upstream.start(request:request)}
        guard let attempt else { return stream }
        return Stream(upstream:stream,probeBytes:record==nil ? attempt.probeBytes:nil,
                      observeResponse:{attempt.observe($0)},
                      failure:{[record] in record?(attempt.observedLeg(),.upstreamError($0))})
    }

    // Anchor attempts are sequential. A validated header alone cannot establish delivery:
    // the probe may have returned on its drain deadline without receiving the byte.
    func probeLeg(url: URL, requiresDelivery: Bool) -> MPVRelayHealthLeg? {
        guard let attempt = active.withLock({ $0 }), attempt.leg.url == url,
              !requiresDelivery || attempt.probeBytes.withLock({ $0 == 1 }) else { return nil }
        // Keep the exact URL and its actual network generation available for
        // anchor evidence and epoch guards even when host scoring is suppressed.
        return attempt.observedLeg()
    }

    func verifiedDelivery(url: URL, epoch: UInt64,
        nativeBodyScope: PlaybackCDNRouteHealthScope? = nil, nativeBodyMilliseconds: Int? = nil) {
        guard let attempt=active.withLock({$0}),attempt.leg.url==url,
              attempt.leg.scope.networkGeneration==epoch else{return}
        var leg=attempt.observedLeg()
        if let nativeBodyScope,nativeBodyScope == leg.scope { leg.nativeVideoLegToFirstObservedBodyMilliseconds=nativeBodyMilliseconds }
        record?(leg,.delivered)
    }

    private struct Stream: HLSRemoteRangeTransportStream {
        let upstream: any HLSRemoteRangeTransportStream
        let probeBytes: OSAllocatedUnfairLock<Int>?
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let observeResponse:@Sendable(URLResponse)->Void
        let failure: @Sendable (Error) -> Void

        func response() async throws -> URLResponse {
            do {
                let response=try await upstream.response()
                observeResponse(response)
                return response
            }
            catch {
                if !cancelled.withLock({ $0 }) { failure(error) }
                throw error
            }
        }

        private final class IteratorBox: @unchecked Sendable {
            var iterator: AsyncThrowingStream<Data, Error>.Iterator
            init(_ source: AsyncThrowingStream<Data, Error>) { self.iterator = source.makeAsyncIterator() }
        }

        var chunks: AsyncThrowingStream<Data, Error> {
            // Pull one chunk at a time, retaining the handler's backpressure and cancellation.
            // AsyncThrowingStream(unfolding:) serializes calls, so IteratorBox is never accessed concurrently.
            let box = IteratorBox(upstream.chunks)
            return AsyncThrowingStream(unfolding: {
                do {
                    let data = try await box.iterator.next()
                    if let data { probeBytes?.withLock { $0 += data.count } }
                    return data
                } catch {
                    if !cancelled.withLock({ $0 }) { failure(error) }
                    throw error
                }
            })
        }

        var observedNoRedirects:Bool? {upstream.observedNoRedirects}
        var didExceedParkedLimit:Bool {upstream.didExceedParkedLimit}
        func releaseParkedLimit()->Bool {upstream.releaseParkedLimit()}
        func cancel() {
            cancelled.withLock { $0 = true }
            upstream.cancel()
        }
    }
}

/// Geometry only: a hypothetical contiguous prefix beginning at object byte zero.
nonisolated struct MPVRelayStartupRangeShape: Sendable {
    let range: HTTPByteRange
    let requested: HTTPByteRange?
    var kind: String {
        guard let requested else { return "whole" }
        if requested.start < 0 { return "suffix" }
        return requested.endInclusive == .max ? "openEnded" : "closed"
    }
    func overlap(prefixBytes: Int64) -> Int64 {
        max(0, min(range.endInclusive + 1, prefixBytes) - range.start)
    }
}

/// Per sampled request, diagnostic-only, no payload retained.
private nonisolated struct MPVRelayStartupRangeSample: Sendable {
    let metricsID: String
    let index: Int
    let requestAt: CFTimeInterval
    let requestSinceRelayMilliseconds: Int64

    func emit(phase: String, fields: [String: Int64], kind: String? = nil, head: Bool? = nil) {
        let elapsed = Int64(max(0, (CACurrentMediaTime() - requestAt) * 1_000))
        Task { @MainActor in
#if os(macOS)
            // Mac passes the existing native attempt UUID as metricsID; never emit other IDs here.
            guard let attempt = UUID(uuidString: metricsID) else { return }
            var row: [String: Any] = ["event": "relayStartupRangeV1", "phase": phase,
                "nativeAttemptID": attempt.uuidString, "rangeSampleIndex": index, "rangeRequestElapsedMs": elapsed,
                "rangeRequestSinceRelayMs": requestSinceRelayMilliseconds]
            for (key, value) in fields { row[key] = value }
            if let kind { row["rangeKind"] = kind }
            if let head { row["rangeHEAD"] = head }
            MacPlaybackDiagLogger.write(row)
#else
            let numbers = fields.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
            let extras = kind.map { " rangeKind=\($0)" } ?? ""
            let method = head.map { " rangeHEAD=\($0 ? 1 : 0)" } ?? ""
            SharedRelayMetrics.record(.manifestStage, metricsID: metricsID,
                message: "relayStartupRangeV1 phase=\(phase) rangeSampleIndex=\(index) rangeRequestElapsedMs=\(elapsed) rangeRequestSinceRelayMs=\(requestSinceRelayMilliseconds) \(numbers)\(extras)\(method)")
#endif
        }
    }
}

/// Minimal video-only loopback HTTP Range relay for MPV.
/// Reuses `HLSLoopbackEndpointPolicy`, `HLSProxyRequest`, `HLSProxyHTTPResponseBuilder`, `HTTPByteRange`,
/// `HLSRemoteRangeStreamer.streamResilient`, `HLSRemoteRangeSystemTransport`, `HLSRemoteObjectIdentityValidator`,
/// and `DASHAudioRecovery` (no duplicated URLSession delegate, parser, or cache; `cacheLimit: 0`).
/// Audio token lifetime is distinct from the original immutable binding owner.
/// Once native proves selection, never admit another startup-prefix claim.
nonisolated struct MPVExperimentalAudioRouteLifetime: Sendable, Equatable {
    private(set) var seekEpoch: UInt64
    private(set) var accepted = false
    var mayAdmitStartupPrefix: Bool { !accepted }
    init(seekEpoch: UInt64) { self.seekEpoch = seekEpoch }
    mutating func markAccepted() -> Bool {
        guard !accepted else { return false }
        accepted = true
        return true
    }
    mutating func advanceSeek(to next: UInt64) -> Bool {
        guard accepted, next > seekEpoch else { return false }
        seekEpoch = next
        return true
    }
}

/// Existing listener's exact open-audio leg. No cold retry before native
/// selected/decoded acceptance; later seeks use the same pinned object.
nonisolated struct MPVOpenAudioRequestTransport:HLSRemoteRangeTransport {
    let lease:MPVVideoOpenRangeHandoff
    let base:any HLSRemoteRangeTransport
    let initial:Bool
    let ownsRequest:@Sendable ()->Bool
    let permitsNewRequest:@Sendable ()->Bool
    /// Optional dynamic initial-lease gate so leg 1 consumes the parked startup
    /// stream while post-acceptance mid-stream resumes open a fresh range leg.
    var usesInitialLease:(@Sendable ()->Bool)?=nil
    /// Allows pre-acceptance non-zero Range GETs (e.g., `resume > 0` leg-2 seek
    /// after reading `moov`/`sidx` from byte 0) to route directly through warm
    /// upstream `base` with strict strong-ETag `If-Range` enforcement.
    var allowsPreAcceptedRangeSeek:Bool=false
    /// Permits policy-approved signed redirects (e.g., official UPOS -> edge partner).
    var allowPermittedRedirects:Bool=false
    private struct Cancelled:HLSRemoteRangeTransportStream {
        func response() async throws -> URLResponse {throw CancellationError()}
        var chunks:AsyncThrowingStream<Data,Error>{AsyncThrowingStream{$0.finish(throwing:CancellationError())}}
        func cancel(){}
    }
    func start(request:URLRequest)->any HLSRemoteRangeTransportStream {
        let descriptor=lease.descriptor
        let parsedRange=HTTPByteRange(httpHeaderValue:request.value(forHTTPHeaderField:"Range"))
        let useInitial:Bool
        if allowsPreAcceptedRangeSeek,let parsedRange,parsedRange.start>0 {
            useInitial=false
        } else {
            useInitial=usesInitialLease?() ?? initial
        }
        let hasStrongETag = !descriptor.strongETag.isEmpty
        let expectedIfRange: String? = hasStrongETag ? descriptor.strongETag : nil
        guard !Task.isCancelled,ownsRequest(),permitsNewRequest(),
              (useInitial || hasStrongETag),
              request.url?.absoluteString==descriptor.anchorURL.absoluteString,
              request.httpMethod=="GET",request.httpBody==nil,request.httpBodyStream==nil,
              !request.httpShouldHandleCookies,
              request.value(forHTTPHeaderField:"Accept-Encoding")=="identity",
              request.value(forHTTPHeaderField:"If-Range")==expectedIfRange,
              let range=parsedRange,
              range.start>=0,range.endInclusive>=range.start,range.endInclusive<descriptor.totalLength,
              request.value(forHTTPHeaderField:"Range")=="bytes=\(range.start)-\(range.endInclusive)",
              ["Cookie","Authorization","Proxy-Authorization","Host"].allSatisfy({request.value(forHTTPHeaderField:$0)==nil})
        else{if useInitial{lease.cancelUnused()};return Cancelled()}
        let stream:any HLSRemoteRangeTransportStream
        if useInitial {
            stream=lease.start(request:request)
        }else{
            lease.cancelUnused()
            guard !Task.isCancelled,permitsNewRequest() else{return Cancelled()}
            stream=base.start(request:request)
        }
        guard !Task.isCancelled,ownsRequest() else{stream.cancel();return Cancelled()}
        return HLSAudioTailHandoffExperiment.ExactResponderStream(upstream:stream,
            expectedURL:descriptor.anchorURL,ownsRequest:ownsRequest,
            allowPermittedRedirects:allowPermittedRedirects)
    }
}

/// A single waiter can admit one already-approved alternate. Headers alone do
/// not signal progress: only the prepare path's verified, owned body proof does.
nonisolated final class MPVOpenRangeHedgeGate: Sendable {
    static let defaultHedgeDelayNanoseconds: UInt64 = 150_000_000
    nonisolated enum BackupStartReason: String, Equatable, Sendable {
        case hedgeDelayElapsed
        case primaryAttemptEnded
        case notStartedPrimaryProven
        case notStartedCancelled
        var shouldStartBackup: Bool {
            self == .hedgeDelayElapsed || self == .primaryAttemptEnded
        }
    }
    nonisolated private enum WakeReason: Sendable { case timer, primaryEnded }
    nonisolated private struct GateState: Sendable {
        nonisolated enum Phase: Sendable { case waiting, primaryProven, backupStarted }
        var phase: Phase = .waiting
        var wakeReason: WakeReason? = nil
    }
    private let state = OSAllocatedUnfairLock(initialState: GateState())
    private let wake = AsyncStream<Void>.makeStream()

    func primaryProven() {
        state.withLock { if $0.phase == .waiting { $0.phase = .primaryProven } }
        wake.continuation.finish()
    }

    func primaryAttemptEnded() {
        state.withLock { if $0.wakeReason == nil { $0.wakeReason = .primaryEnded } }
        wake.continuation.finish()
    }

    func waitForBackupWithReason(
        after delay: @escaping @Sendable () async throws -> Void = { try await Task.sleep(nanoseconds: defaultHedgeDelayNanoseconds) }
    ) async -> BackupStartReason {
        guard !Task.isCancelled else { return .notStartedCancelled }
        let timer = Task { [wake, state] in
            do {
                try await delay()
                try Task.checkCancellation()
                state.withLock { if $0.wakeReason == nil { $0.wakeReason = .timer } }
                wake.continuation.finish()
            } catch {}
        }
        defer { timer.cancel() }
        var iterator = wake.stream.makeAsyncIterator()
        _ = await iterator.next()
        guard !Task.isCancelled else { return .notStartedCancelled }
        return state.withLock { gate in
            guard gate.phase == .waiting else { return .notStartedPrimaryProven }
            gate.phase = .backupStarted
            return gate.wakeReason == .primaryEnded ? .primaryAttemptEnded : .hedgeDelayElapsed
        }
    }
}

/// One confirmed-demand original upstream stream, never a second media cache.
/// Admission proves the response and first bytes, NOT a complete object/EOF.
nonisolated final class MPVVideoOpenRangeHandoff: HLSRemoteRangeTransport, @unchecked Sendable {
    static let maximumInitialBytes = 1024 * 1024
    /// The same proven single-request path; Debug retains explicit A/B control.
    static func policyEnabled(debug:Bool,explicitDebug:Bool)->Bool {
        debug ? explicitDebug:true
    }
    static var enabled: Bool {
        #if DEBUG
        policyEnabled(debug:true,explicitDebug:UserDefaults.standard.bool(forKey:"experimentalVideoOpenRangeHandoff"))
        #else
        policyEnabled(debug:false,explicitDebug:false)
        #endif
    }
    // The normal, unmetered, confirmed startup only. Platform callers still
    // have to supply the exact signed declaration and their current owner.
    static func permitsPath(scope:PlaybackCDNRouteHealthScope,selection:SharedDeclaredPlaybackNetworkSelection,
                            environment:PlaybackEnvironment = .current)->Bool {
        selection.isAutomatic && selection.excludeBiliMCDN && !scope.isUnknown && scope.isCurrent() &&
            scope.networkClass=="wifi" && environment.networkClass == .wifi && !environment.isLowPowerModeEnabled &&
            !environment.isThermallyConstrained && !environment.isLowDataModeEnabled &&
            !NetworkPathSnapshot.shared.usesCellular && NetworkPathSnapshot.shared.networkUnavailable != true
    }
    static func signedURLHasReusableExpiry(_ url:URL,now:Date=Date())->Bool {
        guard let expiry=PlayURLMediaExpiration.expirationTimestamp(in:url.absoluteString),expiry.isFinite else{return false}
        return expiry-now.timeIntervalSince1970>PlayURLMediaExpiration.safetyMargin
    }
    struct Authorization: Sendable {
        let networkGeneration: UInt64
        let reusableUntil: Date
        let isCurrent: @Sendable () -> Bool
        // Security scope outlives loss of an optional optimization (network
        // pressure/foreground/TTL); absent explicit split, fail closed on the
        // original owner predicate.
        var isSecurityOwnerCurrent:(@Sendable ()->Bool)? = nil
        var leaseClock:@Sendable ()->CFTimeInterval = {CACurrentMediaTime()}
        // Optional relay-owned fence, injected only by the existing listener.
        // A retired startup lease is distinct from stopping the ordinary relay.
        var canOffer:@Sendable ()->Bool = {true}
        var claim:@Sendable ()->Bool = {true}
        var claimIsCurrent:@Sendable ()->Bool = {true}
        var relayAlive:@Sendable ()->Bool = {true}
        func securityPermits(_ url:URL)->Bool {
            guard isSecurityOwnerCurrent?() ?? isCurrent(),
                  PlayURLMediaExpiration.isReusable(expirationDate:reusableUntil),
                  BiliDeclaredMediaPolicy.acceptsRelay(url),
                  SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(url),
                  !SharedDeclaredPlaybackNetworkSelection.isBiliMCDNURL(url) else{return false}
            if let expiry=PlayURLMediaExpiration.expirationTimestamp(in:url.absoluteString) {
                return expiry.isFinite && expiry-Date().timeIntervalSince1970>PlayURLMediaExpiration.safetyMargin
            }
            return true
        }
        func permits(_ url:URL)->Bool {
            isCurrent() && NetworkPathSnapshot.shared.networkGeneration==networkGeneration && securityPermits(url)
        }
    }
    /// The single downstream consumer reads the already-advanced iterator.
    private final class ReplayStream: HLSRemoteRangeTransportStream, @unchecked Sendable {
        let upstream:any HLSRemoteRangeTransportStream
        let header:HTTPURLResponse
        private var iterator:AsyncThrowingStream<Data,Error>.Iterator
        private var first:Data?
        // Only the audio experiment needs this additional post-claim fence.
        // Already accepted bytes are not invalidated by offer TTL or path policy.
        private let audioClaimIsCurrent:(@Sendable ()->Bool)?
        private let audioRetired=OSAllocatedUnfairLock(initialState:false)
        init(_ upstream:any HLSRemoteRangeTransportStream,header:HTTPURLResponse,
             iterator:AsyncThrowingStream<Data,Error>.Iterator,first:Data,
             audioClaimIsCurrent:(@Sendable ()->Bool)?=nil) {
            self.upstream=upstream;self.header=header;self.iterator=iterator;self.first=first
            self.audioClaimIsCurrent=audioClaimIsCurrent
        }
        private func checkDelivery() throws {
            if let audioClaimIsCurrent,
               Task.isCancelled || audioRetired.withLock({$0}) || !audioClaimIsCurrent(){
                cancel()
                throw CancellationError()
            }
            try Task.checkCancellation()
        }
        func response() async throws -> URLResponse {try checkDelivery();return header}
        var observedNoRedirects:Bool? {upstream.observedNoRedirects}
        var chunks:AsyncThrowingStream<Data,Error> {AsyncThrowingStream(unfolding:{[self] in
            try checkDelivery()
            if let first {self.first=nil;return first}
            // Preserve the existing video path exactly. An audio tail may
            // finish (or throw) after its account/seek/claim was invalidated.
            guard audioClaimIsCurrent != nil else{return try await iterator.next()}
            let next:Data?
            do {next=try await iterator.next()}
            catch{try checkDelivery();throw error}
            try checkDelivery()
            return next
        })}
        func cancel(){
            if audioClaimIsCurrent != nil,
               !audioRetired.withLock({value in guard !value else{return false};value=true;return true}){return}
            upstream.cancel()
        }
    }
    /// One opt-in audio initialization slot belongs to the existing same-
    /// spec precheck owner. It replaces one selected candidate's probe; it
    /// cannot mint a second open-ended request or select a different candidate.
    nonisolated final class AudioInitializationSlot:@unchecked Sendable {
        let owner:MPVAudioRelayBindingExperiment.Owner
        let source:URL
        private struct State {
            var spent=false
            var sealed=false
            var proof:AudioInitializationProof?
            var inFlightCancel:(@Sendable ()->Void)?
        }
        private let state=OSAllocatedUnfairLock(initialState:State())
        init(owner:MPVAudioRelayBindingExperiment.Owner,source:URL){self.owner=owner;self.source=source}
        fileprivate func reserve()->Bool{
            state.withLock{value in guard !value.spent,!value.sealed else{return false};value.spent=true;return true}
        }
        fileprivate func registerInFlightCancel(_ cancel:@escaping @Sendable ()->Void)->Bool {
            let alreadySealed=state.withLock{value -> Bool in
                if value.sealed {return true}
                value.inFlightCancel=cancel
                return false
            }
            if alreadySealed {
                cancel()
                return false
            }
            return true
        }
        fileprivate func clearInFlightCancel() {
            state.withLock{ $0.inFlightCancel=nil }
        }
        /// Publish BEFORE the existing probe returns playable. The ordinary
        /// scheduler can freeze a different winner concurrently; late offers
        /// then cancel their one opened task instead of surviving the outcome.
        func offer(_ proof:AudioInitializationProof)->Bool {
            let accepted=state.withLock{value in
                guard value.spent,!value.sealed,value.proof==nil,proof.owner==owner,
                      proof.source.absoluteString==source.absoluteString else{return false}
                value.proof=proof;return true
            }
            if !accepted{proof.discard()}
            return accepted
        }
        func freeze(deferredWinner:String?)->AudioInitializationProof? {
            let (proof,cancel)=state.withLock{value -> (AudioInitializationProof?, (@Sendable ()->Void)?) in
                value.sealed=true
                let proof=value.proof;value.proof=nil
                let cancel=value.inFlightCancel;value.inFlightCancel=nil
                return (proof,cancel)
            }
            guard deferredWinner==source.absoluteString else{
                cancel?()
                proof?.discard()
                return nil
            }
            return proof
        }
        deinit{_ = freeze(deferredWinner:nil)}
    }
    enum AudioPreparationResult:Sendable {
        case notStarted // Ordinary bounded probe may still own this candidate.
        case spentUnconfirmed(reason:String="other") // Do NOT repeat the already attempted probe.
        case confirmedHTTP(Int)
        case ready(AudioInitializationProof)
    }
    /// Not a validated complete prefix object/EOF. This is the same actual
    /// already-open parked stream, with the full initialization byte count
    /// received. It may transfer once only when the existing precheck froze
    /// this exact deferred raw winner; selection and native ACK remain separate.
    nonisolated final class AudioInitializationProof:@unchecked Sendable {
        let owner:MPVAudioRelayBindingExperiment.Owner
        let requiredInitializationBytes:Int
        let receivedInitializationBytes:Int
        private let lease:MPVVideoOpenRangeHandoff
        private let pending=OSAllocatedUnfairLock(initialState:true)
        fileprivate init(owner:MPVAudioRelayBindingExperiment.Owner,required:Int,lease:MPVVideoOpenRangeHandoff){
            self.owner=owner;requiredInitializationBytes=required
            receivedInitializationBytes=lease.initialBodyBytes;self.lease=lease
        }
        var source:URL{lease.descriptor.anchorURL}
        func take(currentOwner:MPVAudioRelayBindingExperiment.Owner,deferredWinner:URL?,
            receipt:SharedAudioAttemptReceipt)->MPVVideoOpenRangeHandoff? {
            guard pending.withLock({value in guard value else{return false};value=false;return true}) else{return nil}
            guard currentOwner==owner,deferredWinner?.absoluteString==source.absoluteString,
                  receipt.isValid,receipt.decodedURL==nil,receipt.nativeSubmittedURLs.isEmpty,
                  receipt.matchesDeclaredStream(owner.selectedAudio),
                  receipt.admittedURLs.contains(where:{$0.absoluteString==source.absoluteString}),
                  !receipt.exactFailedURLs.contains(source),lease.hasUnclaimedPreparedStream else{
                lease.cancelUnused();return nil
            }
            return lease
        }
        func discard(){if pending.withLock({value in guard value else{return false};value=false;return true}){lease.cancelUnused()}}
        deinit{discard()}
    }
    /// Offline/Debug checkpoint only; callers must supply the already-owned
    /// Relay transport and actual precheck's absolute budget. No new session,
    /// background prefetch, production caller or second open after a miss.
    static func prepareAudioInitialization(slot:AudioInitializationSlot,videoScope:MPVStableVideoRangeRelayScope,
        requiredBytes:Int,headers:[String:String],base:any HLSRemoteRangeTransport,
        authorization:Authorization,deadlineAt:CFTimeInterval,enabled:Bool=false,
        onTiming:(@Sendable (PrepareTiming)->Void)?=nil) async -> AudioPreparationResult {
        // A duplicate call must never masquerade as a new ordinary probe.
        guard slot.reserve() else{return .spentUnconfirmed(reason:"duplicateReserve")}
        let owner=slot.owner,url=slot.source,audioScope=owner.relayScope
        let now=CACurrentMediaTime(),deadline=max(now,deadlineAt)
        guard enabled,!Task.isCancelled,deadlineAt.isFinite,deadline>now,owner.seekEpoch==0,owner.cid>0,
              !owner.mediaBVID.isEmpty,!owner.sourceScope.accountScope.isEmpty,
              owner.sourceScope.accountScope==audioScope.accountScope,audioScope.accountScope==videoScope.accountScope,
              owner.sourceScope.networkGeneration==authorization.networkGeneration,
              owner.reusableUntil==authorization.reusableUntil,authorization.isSecurityOwnerCurrent != nil,
              audioScope.sessionID==videoScope.sessionID,!audioScope.sessionID.isEmpty,
              audioScope.isAutomaticSelection,videoScope.isAutomaticSelection,
              audioScope.representationID==MPVStableVideoRangeRelay.experimentalAudioRepresentationID(owner.selectedAudio),
              audioScope.approvedURLs.map(\.absoluteString)==[url.absoluteString],
              owner.selectedAudio.codecs?.lowercased().hasPrefix("mp4a.")==true,
              owner.selectedAudio.id != nil,(owner.selectedAudio.bandwidth ?? 0)>0,
              ([owner.selectedAudio.baseURL]+(owner.selectedAudio.backupURL ?? [])).contains(url.absoluteString),
              let initialization=owner.selectedAudio.segmentBase?.initializationByteRange,
              initialization.start==0,initialization.endInclusive>0,
              initialization.endInclusive<Int64(requiredBytes),
              requiredBytes>1,requiredBytes<=MPVAudioStartupPrecheck.maxInitializationProbeBytes,
              !url.isPCDNOrMCDNURL,BiliDeclaredMediaPolicy.acceptsRelay(url),
              signedURLHasReusableExpiry(url),authorization.permits(url),authorization.canOffer(),
              !headers.keys.contains(where:{["cookie","authorization","proxy-authorization","host"].contains($0.lowercased())})
        else{return .notStarted}
        let started=OSAllocatedUnfairLock(initialState:false)
        let confirmedStatus=OSAllocatedUnfairLock<Int?>(initialState:nil)
        let rejectionReason=OSAllocatedUnfairLock<String?>(initialState:nil)
        let recordRejection:@Sendable (String)->Void={reason in
            rejectionReason.withLock{if $0==nil{$0=reason}}
        }
        defer { slot.clearInFlightCancel() }
        let lease=await prepare(url:url,headers:headers,base:base,authorization:authorization,
            deadlineAt:deadline,onDisallowedRedirect:{error in
                if !error.excludedByMCDNPolicy{confirmedStatus.withLock{$0=error.statusCode}}
                else{recordRejection("redirectExcludedByPolicy")}
            },onFailure:{error,_ in
                if let failure=error as? HLSBridgeRemoteFailure,!failure.isPolicyExclusion,let status=failure.statusCode{
                    confirmedStatus.withLock{$0=status}
                }
            },minimumInitialBytes:requiredBytes,maximumParkedBytes:HLSAudioTailHandoffExperiment.maximumParkedBytes,
            initialOnly:true,onStarted:{started.withLock{$0=true}},onRejection:recordRejection,onTiming:onTiming,
            onInFlightCancel:{cancel in slot.registerInFlightCancel(cancel)})
        if let lease,authorization.permits(url),authorization.canOffer() {
            return .ready(.init(owner:owner,required:requiredBytes,lease:lease))
        }
        lease?.cancelUnused()
        guard started.withLock({$0}) else{return .notStarted}
        if !Task.isCancelled,authorization.permits(url),authorization.canOffer(),CACurrentMediaTime()<deadline,
           let status=confirmedStatus.withLock({$0}){return .confirmedHTTP(status)}
        let fallbackReason:String = {
            if let recorded=rejectionReason.withLock({$0}){return recorded}
            if Task.isCancelled{return "cancelled"}
            if !authorization.permits(url) || !authorization.canOffer(){return "ownerOrRelayClosed"}
            if CACurrentMediaTime()>=deadline{return "deadlineExceeded"}
            return "other"
        }()
        return .spentUnconfirmed(reason:fallbackReason)
    }

    /// The exact single-open leg is executed by the same worker on both
    /// platforms. nil means no actual producer started and ordinary probing
    /// is still authorized. Any spent leg, including an unconfirmed one,
    /// returns a real disposition: callers must not probe it again.
    struct OpenAudioCandidateObservation: Sendable {
        let disposition: MPVAudioStartupPrecheck.ProbeDisposition
        let elapsedMs: Double
        let status: Int?
        let bytes: Int?
        let phase: String
        let headerValidatedMs: Int?
        let initializerVerifiedMs: Int?
    }
    static func runAudioCandidate(slot:AudioInitializationSlot,videoScope:MPVStableVideoRangeRelayScope,
        requiredBytes:Int,headers:[String:String],base:any HLSRemoteRangeTransport,
        authorization:Authorization,deadlineAt:CFTimeInterval) async -> OpenAudioCandidateObservation? {
        let begin=CACurrentMediaTime()
        let timing=OSAllocatedUnfairLock<PrepareTiming?>(initialState:nil)
        let prepared=await prepareAudioInitialization(slot:slot,videoScope:videoScope,
            requiredBytes:requiredBytes,headers:headers,base:base,authorization:authorization,
            deadlineAt:deadlineAt,enabled:true,onTiming:{sample in timing.withLock{$0=sample}})
        func observed(_ disposition:MPVAudioStartupPrecheck.ProbeDisposition,
                      status:Int?=nil,bytes:Int?=nil,phase:String) -> OpenAudioCandidateObservation {
            let sample=timing.withLock{$0}
            return .init(disposition:disposition,elapsedMs:(CACurrentMediaTime()-begin)*1000,
                status:status,bytes:bytes,phase:phase,
                headerValidatedMs:sample.map{Int(max(0,($0.headerValidatedAt-begin)*1000).rounded())},
                initializerVerifiedMs:sample?.bodyVerifiedAt.map{Int(max(0,($0-begin)*1000).rounded())})
        }
        switch prepared {
        case .notStarted:
            if CACurrentMediaTime()>=deadlineAt { return observed(.unconfirmed,phase:"notStartedDeadlineExpired") }
            if !Task.isCancelled,authorization.permits(slot.source),authorization.canOffer() { return nil }
            return observed(.unconfirmed,phase:"notStartedOwnerChanged")
        case .spentUnconfirmed(let reason):
            return observed(.unconfirmed,phase:"spentUnconfirmed:\(reason)")
        case .confirmedHTTP(let status):
            return observed(.httpFailure(host:slot.source.host?.lowercased() ?? "unknown",statusCode:status),
                status:status,bytes:0,phase:"confirmedHTTP")
        case .ready(let proof):
            // Offer before returning playable. One scheduler winner consumes
            // only its own proof; rejected backup offers close their stream.
            let accepted=slot.offer(proof)
            return observed(Task.isCancelled ? .unconfirmed:.playable,status:206,
                bytes:proof.receivedInitializationBytes,
                phase:accepted ? "verifiedInitializer":"verifiedBackupDiscarded")
        }
    }

    let descriptor: MPVStableVideoRangeRelay.PinnedObjectDescriptor
    private let initialBodyBytes:Int
    private let initialOnly:Bool
    private let authorization:Authorization
    private let originalRequest:URLRequest
    private let base:any HLSRemoteRangeTransport
    private let pending:OSAllocatedUnfairLock<ReplayStream?>
    private let deadline:CFTimeInterval
    private enum Delivery:Sendable,Equatable {case pending,replayed,cold,cancelled}
    private let delivery=OSAllocatedUnfairLock(initialState:Delivery.pending)
    private let expiryTask=OSAllocatedUnfairLock<Task<Void,Never>?>(initialState:nil)
    private let onDecision:@Sendable (Int64)->Void
    #if DEBUG
    var didClaim:Bool{delivery.withLock{$0 == .replayed}}
    #endif
    fileprivate var hasUnclaimedPreparedStream:Bool {
        authorization.leaseClock()<deadline && authorization.permits(descriptor.anchorURL) && authorization.canOffer() &&
            delivery.withLock{$0 == .pending} && pending.withLock{$0 != nil}
    }
    private init(descriptor:MPVStableVideoRangeRelay.PinnedObjectDescriptor,authorization:Authorization,
                 request:URLRequest,base:any HLSRemoteRangeTransport,replay:ReplayStream,initialBodyBytes:Int,
                 initialOnly:Bool,onDecision:@escaping @Sendable (Int64)->Void) {
        self.descriptor=descriptor;self.authorization=authorization;originalRequest=request;self.base=base;self.onDecision=onDecision
        self.initialBodyBytes=initialBodyBytes;self.initialOnly=initialOnly
        pending=OSAllocatedUnfairLock(initialState:Optional(replay));deadline=authorization.leaseClock()+(initialOnly ? 2.5:1.0)
    }
    private func cancelExpiryTask(){expiryTask.withLock{task in let current=task;task=nil;return current}?.cancel()}
    deinit {cancelExpiryTask();cancelUnused()}
    func cancelUnused(reason:Int64=4){cancelExpiryTask();if let stream=pending.withLock({state in let stream=state;state=nil;return stream}){onDecision(reason);stream.cancel()}}
    /// Passive timing observations from an existing open-range prepare request.
    nonisolated struct PrepareTiming: Equatable, Sendable {
        let headerValidatedAt: CFTimeInterval
        let bodyVerifiedAt: CFTimeInterval?
    }
    static func prepare(url:URL,headers:[String:String],base:any HLSRemoteRangeTransport,
                        authorization:Authorization,deadlineAt:CFTimeInterval,
                        probeTransport:(any HLSRemoteRangeTransport)?=nil,approvedURLs:Set<URL>?=nil,
                        onDisallowedRedirect:@Sendable (MPVStableVideoRangeRelay.HLSRemoteDisallowedRedirectError)->Void={_ in},
                        onFailure:@Sendable (Error,Bool)->Void={_,_ in},
                        onDecision:@escaping @Sendable (Int64)->Void={_ in},
                        minimumInitialBytes:Int=1,maximumParkedBytes:Int=maximumInitialBytes,
                        initialOnly:Bool=false,onStarted:@Sendable ()->Void={},
                        hedgeGate:MPVOpenRangeHedgeGate?=nil,
                        onRejection:(@Sendable (String)->Void)?=nil,
                        onTiming:(@Sendable (PrepareTiming)->Void)?=nil,
                        onInFlightCancel:((@escaping @Sendable ()->Void)->Bool)?=nil) async -> Self? {
        guard minimumInitialBytes>0,minimumInitialBytes<=maximumParkedBytes,
              maximumParkedBytes<=maximumInitialBytes,
              !Task.isCancelled,authorization.permits(url),authorization.canOffer(),deadlineAt>CACurrentMediaTime(),
              !headers.keys.contains(where:{["cookie","authorization","proxy-authorization"].contains($0.lowercased())}) else{return nil}
        var request=HLSRemoteRangeStreamer.makeRangeRequest(url:url,range:.init(start:0,endInclusive:0),headers:headers,
            forceIdentityEncoding:true,requestTimeoutInterval:MPVStableVideoRangeRelayPolicy.transportSafetyTimeoutSeconds)
        request.setValue("bytes=0-",forHTTPHeaderField:"Range")
        guard let stream=(probeTransport ?? base).startParked(request:request,maximumBytes:maximumParkedBytes) else{return nil}
        onStarted()
        // Only an actual started leg can trigger an early alternate. Admission
        // denial, task cancellation and an unstarted transport are not failures.
        defer { if !Task.isCancelled { hedgeGate?.primaryAttemptEnded() } }
        let transferred=OSAllocatedUnfairLock(initialState:false)
        let abandon:@Sendable ()->Void={
            if transferred.withLock({state in guard !state else{return false};state=true;return true}){stream.cancel()}
        }
        if let onInFlightCancel, !onInFlightCancel(abandon) {
            onRejection?("cancelled")
            abandon()
            return nil
        }
        // Audio inherits the caller's bounded round deadline; the
        // parked task must stop even when the header/body does not arrive.
        // The video caller already owns its existing independent deadline.
        let timer:Task<Void,Never>? = initialOnly ? Task.detached{
            do {
                try await Task.sleep(for:.seconds(max(0,deadlineAt-CACurrentMediaTime())))
                onRejection?("deadlineExceeded")
                abandon()
            }catch{}
        }:nil
        defer{timer?.cancel()}
        return await withTaskCancellationHandler { () -> Self? in
            defer{abandon()}
            func abortReason() -> String? {
                if Task.isCancelled { return "cancelled" }
                if !authorization.permits(url) || !authorization.canOffer() { return "ownerOrRelayClosed" }
                if CACurrentMediaTime() >= deadlineAt { return "deadlineExceeded" }
                return nil
            }
            do {
                guard let response=try await stream.response() as? HTTPURLResponse else{
                    onRejection?(stream.didExceedParkedLimit ? "parkedLimitExceeded":"nonHTTPResponse")
                    return nil
                }
                if let reason = abortReason() { onRejection?(reason); return nil }
                let responderURL=response.url
                let exactResponder=responderURL?.absoluteString==url.absoluteString
                let permittedRedirectResponder=stream.observedNoRedirects==false && responderURL != nil &&
                    SharedMediaProbeRedirectFence.permitsRedirect(original:url,target:responderURL)
                guard exactResponder || permittedRedirectResponder else{onRejection?("foreignResponderURL");return nil}
                if MPVStableVideoRangeRelay.isDisallowedRedirectResponse(response,requestURL:url) {
                    let target=response.value(forHTTPHeaderField:"Location").flatMap{URL(string:$0.trimmingCharacters(in:.whitespacesAndNewlines),relativeTo:response.url ?? url)?.absoluteURL}
                    if exactResponder,stream.observedNoRedirects==true,abortReason()==nil {
                        let error=MPVStableVideoRangeRelay.HLSRemoteDisallowedRedirectError(statusCode:response.statusCode,targetHostLabel:SharedAudioProbeTransportTrace.redirectPublicFamily(target?.host),
                            excludedByMCDNPolicy:target.map{!SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0)}==true,
                            redirectDiagnostics:SharedAudioProbeTransportTrace.strictRelayRedirectFields(original:url,approved:approvedURLs,response:response))
                        onDisallowedRedirect(error);onFailure(error,false)
                    } else {
                        onRejection?(stream.observedNoRedirects==true ? "ownerOrRelayClosed":"redirectUnverified")
                    }
                    return nil
                }
                if response.statusCode>=400 {
                    if exactResponder,stream.observedNoRedirects==true,abortReason()==nil {
                        onFailure(HLSBridgeRemoteFailure.httpStatus(response.statusCode,url:response.url,range:.init(start:0,endInclusive:0)),false)
                    } else {
                        onRejection?("httpStatusUnverified")
                    }
                    return nil
                }
                func reportDeterministicIfExact() {
                    if exactResponder, stream.observedNoRedirects == true, abortReason() == nil {
                        onFailure(HLSRemoteDeterministicIdentityError(
                            underlying: .invalidRangeResponse(statusCode: response.statusCode, url: responderURL ?? url, range: .init(start: 0, endInclusive: 0))), true)
                    }
                }
                guard response.statusCode==206 else{reportDeterministicIfExact();onRejection?("statusNot206");return nil}
                guard let parsed=HLSRemoteObjectIdentityValidator.strictContentRange(response.value(forHTTPHeaderField:"Content-Range")),
                      parsed.range.start==0,parsed.range.endInclusive==parsed.totalLength-1 else{
                    reportDeterministicIfExact();onRejection?("invalidContentRange");return nil
                }
                // Single-open audio leg 1 streams contiguously from byte 0 on one open TLS connection;
                // accept absent, weak, or unquoted ETag headers (strongETag = "") while still validating
                // HTTP 206, Content-Range, Content-Length, identity encoding, and exact URL. Post-leg1
                // If-Range resume and advanceExperimentalAudioSeek stay disabled when strongETag is empty.
                // Video relays (initialOnly == false) still strictly require a strong quoted ETag.
                let requireStrongETag = !initialOnly
                guard let valid=try? HLSRemoteObjectIdentityValidator.validateStrict(response,requestedRange:parsed.range,
                    expectedTotalLength:parsed.totalLength,expectedStrongETag:nil,requireStrongETag:requireStrongETag),
                      (!requireStrongETag || valid.strongETag != nil) else{reportDeterministicIfExact();onRejection?("invalidIdentityOrETag");return nil}
                let etag = valid.strongETag ?? ""
                let headerValidatedAt = CACurrentMediaTime()
                onTiming?(PrepareTiming(headerValidatedAt: headerValidatedAt, bodyVerifiedAt: nil))
                var iterator=stream.chunks.makeAsyncIterator()
                guard let initial=try await iterator.next(),!initial.isEmpty else{
                    onRejection?(stream.didExceedParkedLimit ? "parkedLimitExceeded":"shortBody")
                    return nil
                }
                guard initial.count<=maximumParkedBytes else{onRejection?("parkedLimitExceeded");return nil}
                guard Int64(initial.count)<=parsed.totalLength else{onRejection?("shortBody");return nil}
                var first=initial
                // Audio needs the complete declared initializer's contiguous
                // positive bytes, not merely header/first-byte proof. This
                // is still an in-progress full object, not complete EOF.
                if initialOnly {
                    guard Int64(minimumInitialBytes)<parsed.totalLength else{onRejection?("shortBody");return nil}
                    while first.count<minimumInitialBytes {
                        if let reason = abortReason() { onRejection?(reason); return nil }
                        guard let next=try await iterator.next(),!next.isEmpty else{
                            onRejection?(stream.didExceedParkedLimit ? "parkedLimitExceeded":"shortBody")
                            return nil
                        }
                        guard next.count<=maximumParkedBytes-first.count else{onRejection?("parkedLimitExceeded");return nil}
                        guard Int64(next.count)<=parsed.totalLength-Int64(first.count) else{onRejection?("shortBody");return nil}
                        first.append(next)
                    }
                }
                guard let noRedirects=stream.observedNoRedirects,
                      (noRedirects ? exactResponder : permittedRedirectResponder) else{
                    onRejection?(stream.observedNoRedirects==nil ? "unverifiedNoRedirects":"foreignResponderURL")
                    return nil
                }
                if let reason = abortReason() { onRejection?(reason); return nil }
                guard transferred.withLock({state in guard !state else{return false};state=true;return true}) else{
                    onRejection?("transferRace");return nil
                }
                let bodyVerifiedAt = CACurrentMediaTime()
                onTiming?(PrepareTiming(headerValidatedAt: headerValidatedAt, bodyVerifiedAt: bodyVerifiedAt))
                hedgeGate?.primaryProven()
                let descriptor=MPVStableVideoRangeRelay.PinnedObjectDescriptor(anchorURL:url,totalLength:parsed.totalLength,
                    strongETag:etag,contentType:valid.contentType)
                let audioClaimIsCurrent:(@Sendable ()->Bool)?
                if initialOnly {
                    audioClaimIsCurrent={
                        authorization.isSecurityOwnerCurrent?()==true && authorization.claimIsCurrent() && authorization.relayAlive()
                    }
                }else{audioClaimIsCurrent=nil}
                let lease=Self(descriptor:descriptor,authorization:authorization,request:request,base:base,
                    replay:.init(stream,header:response,iterator:iterator,first:first,audioClaimIsCurrent:audioClaimIsCurrent),
                    initialBodyBytes:first.count,initialOnly:initialOnly,onDecision:onDecision)
                onDecision(0)
                let expiryDelay:Double=initialOnly ? 2.5 : 1.0
                let scheduledExpiry=Task.detached{[weak lease] in
                    try? await Task.sleep(for:.seconds(expiryDelay))
                    guard !Task.isCancelled else{return}
                    lease?.cancelUnused(reason:3)
                }
                lease.expiryTask.withLock{$0=scheduledExpiry}
                return lease
            }catch let error as URLError{
                if stream.didExceedParkedLimit{onRejection?("parkedLimitExceeded")}
                else if error.code == .cancelled{onRejection?(Task.isCancelled ? "cancelled":"ownerOrRelayClosed")}
                else{onRejection?("transportError")}
                if stream.observedNoRedirects==true,error.code != .cancelled,!Task.isCancelled,authorization.permits(url),authorization.canOffer(),CACurrentMediaTime()<deadlineAt{onFailure(error,false)}
                return nil
            }catch{
                if stream.didExceedParkedLimit{onRejection?("parkedLimitExceeded")}
                else if error is CancellationError{onRejection?(Task.isCancelled ? "cancelled":"ownerOrRelayClosed")}
                else{onRejection?("other")}
                return nil
            }
        }onCancel:{onRejection?("cancelled");abandon()}
    }
    private static func normalizedHeaders(_ request:URLRequest)->[String:String] {
        (request.allHTTPHeaderFields ?? [:]).reduce(into:[:]){
            let key=$1.key.lowercased();if key != "range" && key != "if-range" {$0[key]=$1.value}
        }
    }
    private struct Cancelled:HLSRemoteRangeTransportStream {
        func response() async throws -> URLResponse {throw CancellationError()}
        var chunks:AsyncThrowingStream<Data,Error> {
            AsyncThrowingStream{$0.finish(throwing:CancellationError())}
        }
        func cancel(){}
    }
    private func cold(_ request:URLRequest)->any HLSRemoteRangeTransportStream {
        guard !initialOnly,!Task.isCancelled,authorization.relayAlive() else{return Cancelled()}
        return base.start(request:request)
    }
    private func permitsInitialDelivery(_ request:URLRequest,claimed:Bool)->Bool {
        guard !Task.isCancelled,authorization.relayAlive(),
              claimed ? authorization.claimIsCurrent():authorization.canOffer(),
              authorization.securityPermits(descriptor.anchorURL),
              let url=request.url,authorization.securityPermits(url),
              !Task.isCancelled,authorization.relayAlive(),
              claimed ? authorization.claimIsCurrent():authorization.canOffer() else{return false}
        return true
    }
    private func cancelInitialDelivery(_ replay:ReplayStream?,decision:Int64?=4)->any HLSRemoteRangeTransportStream {
        if let decision{onDecision(decision)}
        replay?.cancel();delivery.withLock{$0 = .cancelled};return Cancelled()
    }
    private func coldInitialDelivery(_ request:URLRequest,replay:ReplayStream?,claimed:Bool,
                                     decision:Int64?)->any HLSRemoteRangeTransportStream {
        // Cancellation of the parked leg may run an owner invalidation callback.
        // Recheck after abandoning it, immediately before opening any raw leg.
        replay?.cancel()
        // The audio proof is one actual initial GET only. Never open another
        // upstream leg here; current ordinary fallback belongs to the existing
        // native/Relay owner after local retirement.
        if initialOnly{return cancelInitialDelivery(nil,decision:decision)}
        guard permitsInitialDelivery(request,claimed:claimed) else{return cancelInitialDelivery(nil)}
        if let decision{onDecision(decision)}
        guard permitsInitialDelivery(request,claimed:claimed) else{return cancelInitialDelivery(nil)}
        delivery.withLock{$0 = .cold}
        return cold(request)
    }
    func start(request:URLRequest)->any HLSRemoteRangeTransportStream {
        cancelExpiryTask()
        let replay=pending.withLock{state in let replay=state;state=nil;return replay}
        guard let replay else {
            if initialOnly{return Cancelled()} // Do not disturb another actual claimant.
            switch delivery.withLock({$0}) {
            case .pending: // Timer may have expired the offer before the first GET.
                return coldInitialDelivery(request,replay:nil,claimed:false,decision:nil)
            case .cancelled:return Cancelled()
            case .cold,.replayed:return cold(request) // Ordinary downstream range/seek.
            }
        }
        // The streamer asks for the concrete complete interval and If-Range;
        // the prefetched open-ended response already proves that same interval.
        let expectedIfRange: String? = descriptor.strongETag.isEmpty ? nil : descriptor.strongETag
        guard !Task.isCancelled,authorization.leaseClock()<deadline,authorization.permits(descriptor.anchorURL),authorization.canOffer(),
              request.url?.absoluteString==descriptor.anchorURL.absoluteString,
              request.httpMethod==originalRequest.httpMethod,
              request.value(forHTTPHeaderField:"Range")=="bytes=0-\(descriptor.totalLength-1)",
              request.value(forHTTPHeaderField:"If-Range")==expectedIfRange,
              Self.normalizedHeaders(request)==Self.normalizedHeaders(originalRequest),
              request.httpShouldHandleCookies==originalRequest.httpShouldHandleCookies,
              request.cachePolicy==originalRequest.cachePolicy,request.timeoutInterval==originalRequest.timeoutInterval,
              request.networkServiceType==originalRequest.networkServiceType,
              request.allowsCellularAccess==originalRequest.allowsCellularAccess,
              request.allowsExpensiveNetworkAccess==originalRequest.allowsExpensiveNetworkAccess,
              request.allowsConstrainedNetworkAccess==originalRequest.allowsConstrainedNetworkAccess,
              request.assumesHTTP3Capable==originalRequest.assumesHTTP3Capable,
              request.httpBody==nil,request.httpBodyStream==nil else{
            return coldInitialDelivery(request,replay:replay,claimed:false,decision:authorization.leaseClock()>=deadline ? 3:2)
        }
        // Atomically accept this first GET against the current listener owner.
        // A failed claim may use the ordinary path only if retirement did not win.
        guard authorization.claim() else{
            return coldInitialDelivery(request,replay:replay,claimed:false,decision:2)
        }
        // Security revocation/retirement is terminal for this delivery; a
        // healthy signed owner losing just the one-second lease or path
        // eligibility is not a failure, and can use its normal exact request.
        guard permitsInitialDelivery(request,claimed:true) else{return cancelInitialDelivery(replay)}
        guard authorization.leaseClock()<deadline,authorization.permits(descriptor.anchorURL) else{
            return coldInitialDelivery(request,replay:replay,claimed:true,decision:authorization.leaseClock()>=deadline ? 3:2)
        }
        let released=replay.upstream.releaseParkedLimit()
        guard permitsInitialDelivery(request,claimed:true) else{return cancelInitialDelivery(replay)}
        guard authorization.leaseClock()<deadline,authorization.permits(descriptor.anchorURL) else{
            return coldInitialDelivery(request,replay:replay,claimed:true,decision:authorization.leaseClock()>=deadline ? 3:2)
        }
        guard released else{return coldInitialDelivery(request,replay:replay,claimed:true,decision:5)}
        delivery.withLock{$0 = .replayed};onDecision(1)
        return replay
    }
}

nonisolated final class MPVStableVideoRangeRelay: @unchecked Sendable {
    let scope: MPVStableVideoRangeRelayScope
    private let metricsID: String?
    private let routePath: String
    private let upstreamHeaders: [String: String]
    private let listener: NWListener
    private let queue: DispatchQueue
    private let transport: MPVRelayHealthTransport
    private let ownedTransport: MPVRelayRangeTransport?
    private weak var speculativeProgressiveLease:SharedSpeculativeProgressiveRelayLease?
    private let isSpeculativeProgressiveRelay:Bool
    private let experimentalVideoAuthorization:MPVVideoOpenRangeHandoff.Authorization?
    private let videoHandoff=OSAllocatedUnfairLock<MPVVideoOpenRangeHandoff?>(initialState:nil)

    /// Immutable identity pinned once from the approved anchor URL before exposing the local relay URL.
    nonisolated struct PinnedObjectDescriptor: Equatable, Sendable {
        let anchorURL: URL
        let totalLength: Int64
        let strongETag: String
        let contentType: String?
    }

    nonisolated fileprivate struct StartupLegTiming: Equatable, Sendable {
        var host: String?
        var startedMs: Int?
        var headerMs: Int?
        var bodyMs: Int?
        var endedMs: Int?
        var outcome: String?

        mutating func finish(at elapsed: Int, outcome: String) {
            guard startedMs != nil, endedMs == nil else { return }
            endedMs = elapsed
            self.outcome = outcome
        }

        func addFields(to fields: inout [String: Any], prefix: String) {
            if let host { fields[prefix + "Host"] = host }
            if let startedMs { fields[prefix + "StartedMs"] = startedMs }
            if let headerMs { fields[prefix + "HeaderMs"] = headerMs }
            if let bodyMs { fields[prefix + "BodyMs"] = bodyMs }
            if let endedMs { fields[prefix + "EndedMs"] = endedMs }
            if let outcome { fields[prefix + "Outcome"] = outcome }
        }
    }

    /// Passive telemetry from the existing video relay preflight and backup hedge.
    nonisolated struct HedgeTelemetry: Equatable, Sendable {
        var primaryHeaderValidatedMs: Int? = nil
        var primaryBodyVerifiedMs: Int? = nil
        var backupTriggerReason: String = "none"
        var backupStartedMs: Int? = nil
        var backupHeaderValidatedMs: Int? = nil
        var backupBodyVerifiedMs: Int? = nil
        var winnerRole: String = "none"
        var backupCancelReason: String = "none"
        var hedgeLoserRecorded: Bool = false
        fileprivate var openRangePrimary = StartupLegTiming()
        fileprivate var openRangeBackup = StartupLegTiming()
        fileprivate var strictPrimary = StartupLegTiming()
        fileprivate var sequentialBackup = StartupLegTiming()

        var diagFields: [String: Any] {
            var fields: [String: Any] = [
                "backupTriggerReason": backupTriggerReason,
                "hedgeWinner": winnerRole,
                "backupCancelReason": backupCancelReason,
                "hedgeLoserRecorded": hedgeLoserRecorded ? 1 : 0,
            ]
            if let primaryHeaderValidatedMs { fields["primaryHeaderMs"] = primaryHeaderValidatedMs }
            if let primaryBodyVerifiedMs { fields["primaryBodyMs"] = primaryBodyVerifiedMs }
            if let backupStartedMs { fields["backupStartedMs"] = backupStartedMs }
            if let backupHeaderValidatedMs { fields["backupHeaderMs"] = backupHeaderValidatedMs }
            if let backupBodyVerifiedMs { fields["backupBodyMs"] = backupBodyVerifiedMs }
            openRangePrimary.addFields(to: &fields, prefix: "openRangePrimary")
            openRangeBackup.addFields(to: &fields, prefix: "openRangeBackup")
            strictPrimary.addFields(to: &fields, prefix: "strictPrimary")
            sequentialBackup.addFields(to: &fields, prefix: "sequentialBackup")
            return fields
        }
    }

    /// Passive byte-delivery progress observed on the local experimental audio route.
    nonisolated struct ExperimentalAudioByteProgress: Equatable, Sendable {
        var routeID: UUID? = nil
        var seekEpoch: UInt64 = 0
        var connectionID: UInt64? = nil
        var requestCount: Int = 0
        var requestedStartByte: Int64? = nil
        var requestedLengthBytes: Int64? = nil
        var firstChunkBytes: Int? = nil
        var totalDeliveredBytes: Int64 = 0
        var firstByteDeliveredAt: CFTimeInterval? = nil
        var lastByteDeliveredAt: CFTimeInterval? = nil
        var phase: String = "awaitingRequest"
    }

    /// Lock-isolated passive audio byte progress tracker kept off relay `stateLock`.
    private nonisolated final class ExperimentalAudioProgressTracker: Sendable {
        private let routeID: UUID
        private let lock: OSAllocatedUnfairLock<ExperimentalAudioByteProgress>

        init(routeID: UUID, seekEpoch: UInt64) {
            self.routeID = routeID
            self.lock = OSAllocatedUnfairLock(initialState: ExperimentalAudioByteProgress(routeID: routeID, seekEpoch: seekEpoch))
        }

        func resetForSeekEpoch(_ nextSeekEpoch: UInt64) {
            lock.withLock { $0 = ExperimentalAudioByteProgress(routeID: routeID, seekEpoch: nextSeekEpoch) }
        }

        func beginGET(connectionID: UInt64, seekEpoch: UInt64, requestedStartByte: Int64, requestedLengthBytes: Int64) {
            lock.withLock { progress in
                guard progress.seekEpoch == seekEpoch else { return }
                let nextCount = progress.routeID == routeID ? progress.requestCount + 1 : 1
                progress = ExperimentalAudioByteProgress(
                    routeID: routeID,
                    seekEpoch: seekEpoch,
                    connectionID: connectionID,
                    requestCount: nextCount,
                    requestedStartByte: requestedStartByte,
                    requestedLengthBytes: requestedLengthBytes,
                    phase: "headersReceived")
            }
        }

        func recordBodyChunk(connectionID: UInt64, seekEpoch: UInt64, byteCount: Int, at now: CFTimeInterval) {
            guard byteCount > 0 else { return }
            lock.withLock { progress in
                guard progress.seekEpoch == seekEpoch, progress.connectionID == connectionID else { return }
                if progress.firstByteDeliveredAt == nil {
                    progress.firstByteDeliveredAt = now
                    progress.firstChunkBytes = byteCount
                    if progress.phase == "headersReceived" { progress.phase = "firstBytesDelivered" }
                }
                progress.lastByteDeliveredAt = now
                progress.totalDeliveredBytes += Int64(byteCount)
            }
        }

        func finish(connectionID: UInt64, seekEpoch: UInt64, phase: String) {
            lock.withLock { progress in
                guard progress.seekEpoch == seekEpoch, progress.connectionID == connectionID else { return }
                progress.phase = phase
            }
        }

        func snapshot(expectedSeekEpoch: UInt64? = nil) -> ExperimentalAudioByteProgress? {
            lock.withLock { progress in
                if let expectedSeekEpoch, progress.seekEpoch != expectedSeekEpoch { return nil }
                return progress
            }
        }
    }

    nonisolated struct ObservingAudioRangeSink: HLSRangeOutputSink {
        let inner: any HLSRangeOutputSink
        private let remainingHeaderBytes: OSAllocatedUnfairLock<Int>
        let onBodyChunk: @Sendable (Int) -> Void

        init(
            inner: any HLSRangeOutputSink,
            headerByteCount: Int,
            onBodyChunk: @escaping @Sendable (Int) -> Void
        ) {
            self.inner = inner
            self.remainingHeaderBytes = OSAllocatedUnfairLock(initialState: max(0, headerByteCount))
            self.onBodyChunk = onBodyChunk
        }

        func write(_ data: Data) async throws {
            try await inner.write(data)
            let n = data.count
            guard n > 0 else { return }
            let bodyBytes = remainingHeaderBytes.withLock { remaining -> Int in
                let headerConsumed = min(remaining, n)
                remaining -= headerConsumed
                return n - headerConsumed
            }
            if bodyBytes > 0 {
                onBodyChunk(bodyBytes)
            }
        }
        func close() { inner.close() }
    }

    /// Immutable non-sensitive aggregated telemetry snapshot for `relayStart`/`relayStop` logs.
    nonisolated struct TelemetrySnapshot: Equatable, Sendable {
        var startOutcome: String = "pending"
        var fallbackReason: String = "none"
        var backupState: String = "none"
        var hedgeTelemetry = HedgeTelemetry()
        var primaryStatusCode: Int? = nil
        var primaryURLErrorCode: Int? = nil
        var backupHost: String? = nil
        var backupReason: String? = nil
        var backupStatusCode: Int? = nil
        var backupURLErrorCode: Int? = nil
        var primaryCDN: String = "unknown"
        var selectedCDN: String = "none"
        var verifiedTransferHost: String? = nil
        var startElapsedMs: Int = 0
        var candidateCount: Int = 0
        var modeLabel: String = "relay"
        var preferredHostMissing: Bool? = nil
        var declaredCount: Int? = nil
        var declaredEligible: Int? = nil
        var scopeSummary: String? = nil
        var hintAgeSeconds: TimeInterval? = nil
        var getCount: Int = 0
        var headCount: Int = 0
        var httpErrorCount: Int = 0
        var streamAbortCount: Int = 0
        var resumes: Int = 0
        var budgetDenied: Int = 0
        var newEpochCount: Int = 0
        var validatorRejects: Int = 0
        var etagReanchors: Int = 0
        var stickySwitches: Int = 0
        var replenishes: Int = 0
        func startLogMessage(isAutomatic: Bool) -> String {
            var parts = [
                "relayStart",
                "state=\(startOutcome)",
                "reason=\(fallbackReason)",
                "ms=\(startElapsedMs)",
                "primary=\(primaryCDN)",
                "selected=\(selectedCDN)",
                "auto=\(isAutomatic ? 1 : 0)",
                "backup=\(backupState)",
                "candidateCount=\(candidateCount)",
                "mode=\(modeLabel)",
            ]
            if let preferredHostMissing { parts.append("preferredHostMissing=\(preferredHostMissing ? 1 : 0)") }
            if let declaredCount { parts.append("declaredCount=\(declaredCount)") }
            if let declaredEligible { parts.append("declaredEligible=\(declaredEligible)") }
            if let scopeSummary { parts.append("scope=\(scopeSummary)") }
            if let hintAgeSeconds { parts.append("hintAge=\(Int(hintAgeSeconds.rounded()))s") }
            if let primaryStatusCode { parts.append("primaryStatus=\(primaryStatusCode)") }
            if let primaryURLErrorCode { parts.append("primaryURLError=\(primaryURLErrorCode)") }
            if let backupHost { parts.append("backupHost=\(backupHost)") }
            if let backupReason { parts.append("backupReason=\(backupReason)") }
            if let backupStatusCode { parts.append("backupStatus=\(backupStatusCode)") }
            if let backupURLErrorCode { parts.append("backupURLError=\(backupURLErrorCode)") }
            for (key,value) in hedgeTelemetry.diagFields.sorted(by:{$0.key<$1.key}) {
                parts.append("\(key)=\(value)")
            }
            parts.append("origin=\(selectedCDN != "none" ? selectedCDN : primaryCDN)")
            return parts.joined(separator: " ")
        }
        func startDiagFields(isAutomatic: Bool) -> [String: Any] {
            var fields: [String: Any] = [
                "event": "relayStart",
                "state": startOutcome,
                "reason": fallbackReason,
                "ms": startElapsedMs,
                "primary": primaryCDN,
                "selected": selectedCDN,
                "origin": selectedCDN != "none" ? selectedCDN : primaryCDN,
                "auto": isAutomatic ? 1 : 0,
                "backup": backupState,
                "candidateCount": candidateCount,
                "mode": modeLabel,
                "validatorReject": validatorRejects,
            ]
            if let preferredHostMissing { fields["preferredHostMissing"] = preferredHostMissing ? 1 : 0 }
            if let declaredCount { fields["declaredCount"] = declaredCount }
            if let declaredEligible { fields["declaredEligible"] = declaredEligible }
            if let scopeSummary { fields["scope"] = scopeSummary }
            if let hintAgeSeconds { fields["hintAge"] = Int(hintAgeSeconds.rounded()) }
            if let primaryStatusCode { fields["primaryStatus"] = primaryStatusCode }
            if let primaryURLErrorCode { fields["primaryURLError"] = primaryURLErrorCode }
            if let backupHost { fields["backupHost"] = backupHost }
            if let backupReason { fields["backupReason"] = backupReason }
            if let backupStatusCode { fields["backupStatus"] = backupStatusCode }
            if let backupURLErrorCode { fields["backupURLError"] = backupURLErrorCode }
            for (key, value) in hedgeTelemetry.diagFields {
                fields[key] = value
            }
            return fields
        }
        var stopLogMessage: String {
            "relayStop state=\(startOutcome) reason=\(fallbackReason) get=\(getCount) head=\(headCount) httpErr=\(httpErrorCount) streamAbort=\(streamAbortCount) resumes=\(resumes) budgetDenied=\(budgetDenied) newEpoch=\(newEpochCount) validatorReject=\(validatorRejects) etagReanchor=\(etagReanchors) stickySwitch=\(stickySwitches) replenish=\(replenishes) selected=\(selectedCDN)"
        }
    }

    /// Route-level atomic claim for the single parked open-range leg-1 stream.
    /// Shared across all loopback connections on the same `ExperimentalAudioRoute`.
    private final class OpenRangeInitialLeaseClaim: @unchecked Sendable {
        private let claimed = OSAllocatedUnfairLock(initialState: false)
        func tryClaim() -> Bool {
            claimed.withLock { already in
                guard !already else { return false }
                already = true
                return true
            }
        }
        func markConsumed() {
            claimed.withLock { $0 = true }
        }
    }

    /// One optional, separately pinned single-open audio representation on this existing listener.
    private struct ExperimentalAudioBody:Sendable {
        let lease:MPVVideoOpenRangeHandoff
        let initialLeaseClaim:OpenRangeInitialLeaseClaim
        var descriptor:PinnedObjectDescriptor { lease.descriptor }
        var hasUnclaimedPreparedStream:Bool { lease.hasUnclaimedPreparedStream }
        func cancelUnused(){ lease.cancelUnused() }
    }
    private struct ExperimentalAudioRoute:Sendable {
        let id:UUID
        let owner:MPVAudioRelayBindingExperiment.Owner
        let path:String
        let body:ExperimentalAudioBody
        let isCurrentOwner:@Sendable ()->Bool
        var lifetime:MPVExperimentalAudioRouteLifetime
        var exposed=false
        var resumes=0
        var lastReplenishAt:CFTimeInterval=0
        let progressTracker: ExperimentalAudioProgressTracker
        func permitsNewRequest()->Bool {
            let anchor=body.lease.descriptor.anchorURL
            if lifetime.mayAdmitStartupPrefix {
                // Before native acceptance, enforce the startup network generation
                // and startup cache freshness fence.
                return isCurrentOwner() && NetworkPathSnapshot.shared.networkGeneration==owner.sourceScope.networkGeneration &&
                    HLSVerifiedStartupPrefix.Owner(scope:owner.relayScope,networkGeneration:owner.sourceScope.networkGeneration,
                        seekGeneration:owner.seekEpoch,reusableUntil:owner.reusableUntil).permits(anchor)
            }
            // Once accepted for ongoing playback, authorize against the actual
            // signed media URL expiry (typically 1-2h), not the 90s startup cache
            // TTL, and allow mid-playback resumes/seeks across network ticks.
            return isCurrentOwner() &&
                !owner.relayScope.sessionID.isEmpty && !owner.relayScope.representationID.isEmpty &&
                !(owner.relayScope.accountScope ?? "").isEmpty &&
                owner.relayScope.approvedURLs.contains(where:{$0.absoluteString==anchor.absoluteString}) &&
                DASHAudioRecovery.accepts(anchor) &&
                SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(anchor) &&
                MPVVideoOpenRangeHandoff.signedURLHasReusableExpiry(anchor)
        }
    }
    private enum VideoStartupHandoffState:Sendable,Equatable {case available,claimed,retired}
    private struct State: Sendable {
        var isClosed = false
        var isStarted = false
        var didLogStart = false
        var didLogStop = false
        var telemetry = TelemetrySnapshot()
        var nextConnectionID: UInt64 = 1
        var listenerPort: NWEndpoint.Port?
        var listenerError: Error?
        var startContinuation: CheckedContinuation<NWEndpoint.Port, Error>?
        var startDeadlineTask: Task<Void, Never>?
        var activeTasks: [UInt64: Task<Void, Never>] = [:]
        var activeConnections: [UInt64: NWConnection] = [:]
        var headerTimeouts: [UInt64: Task<Void, Never>] = [:]
        var pinnedDescriptor: PinnedObjectDescriptor?
        var activeVideoStrongETag: String?
        var stickyURL: URL?
        var stickyEpoch: UInt64 = 0
        var stickySequence: UInt64 = 0
        var nextAttemptSequence: UInt64 = 0
        var budgetEpoch: UInt64 = 0
        var totalSessionResumes = 0
        var lastReplenishAt: CFTimeInterval = 0
        var lastEpochResetAt: CFTimeInterval = 0
        var newEpochRescuesUsed = 0
        var invalidCandidateEpochs: [URL: UInt64] = [:]
        var structurallyInvalidCandidateEpochs: [URL: UInt64] = [:]
        var candidateEvidence: [URL: RelayStartCandidateEvidence] = [:]
        var startupRangeSamplingAt: CFTimeInterval?
        var startupRangeSampleCount = 0
        var nativeBodyHealthAdmission: MPVNativeVideoBodyHealthAdmission?
        var nativeBodyHealthSpent = false
        var videoStartupHandoffState:VideoStartupHandoffState = .available
        var audioPreparationSpent=false
        var audioReservation:(id:UUID,owner:MPVAudioRelayBindingExperiment.Owner)?
        var audioReservedOpenOwners:[MPVAudioRelayBindingExperiment.Owner]=[]
        var audioRoute:ExperimentalAudioRoute?
        var audioConnections=Set<UInt64>()
    }
    private let localPaceMeter = HLSTransferPaceMeter()
    private let hasSessionResumes = Atomic<Bool>(false)
    private let stateLock = OSAllocatedUnfairLock(initialState: State())

    init(
        scope: MPVStableVideoRangeRelayScope,
        httpHeaders: [String: String],
        transport: (any HLSRemoteRangeTransport)? = nil,
        metricsID: String? = nil, experimentalVideoAuthorization:MPVVideoOpenRangeHandoff.Authorization?=nil,
        speculativeProgressiveLease:SharedSpeculativeProgressiveRelayLease?=nil,relaySessionPool:MPVRelaySharedSessionPool = .shared
    ) throws {
        precondition(speculativeProgressiveLease == nil || (transport == nil && experimentalVideoAuthorization == nil))
        self.speculativeProgressiveLease=speculativeProgressiveLease
        self.isSpeculativeProgressiveRelay=speculativeProgressiveLease != nil
        self.scope = scope
        self.metricsID = metricsID
        self.experimentalVideoAuthorization=experimentalVideoAuthorization
        self.routePath = "/mpv-video/\(try Self.generateToken()).mp4"
        self.upstreamHeaders = DASHAudioRecovery.mediaHeaders(httpHeaders)
        self.listener = try NWListener(using: HLSLoopbackEndpointPolicy.tcpListenerParameters(), on: .any)
        self.queue = DispatchQueue(label: "cc.bili.mpv-range-relay", qos: .userInitiated)
        if let transport {
            self.transport = MPVRelayHealthTransport(upstream: transport)
            self.ownedTransport = nil
        } else {
            let relayTransport = MPVRelayRangeTransport(pool:relaySessionPool,speculativeProgressiveLease:speculativeProgressiveLease)
            self.transport = MPVRelayHealthTransport(upstream: relayTransport)
            self.ownedTransport = relayTransport
        }
        let primaryCDN = Self.strictCDNHostLabel(for: scope.approvedURLs.first?.host)
        let candidateCount = scope.approvedURLs.count
        let modeLabel: String = {
            if let explicit = scope.routeSummary?.mode, !explicit.isEmpty {
                return explicit
            }
            return candidateCount <= 1 ? "relaySingleNoBackup" : "relayMulti"
        }()
        stateLock.withLock {
            $0.telemetry.primaryCDN = primaryCDN
            $0.telemetry.candidateCount = candidateCount
            $0.telemetry.modeLabel = modeLabel
            if let summary = scope.routeSummary {
                $0.telemetry.preferredHostMissing = summary.preferredHostMissing
                $0.telemetry.declaredCount = summary.declaredCount
                $0.telemetry.declaredEligible = summary.eligibleCount
                $0.telemetry.scopeSummary = summary.scopeSummary
                $0.telemetry.hintAgeSeconds = summary.hintAgeSeconds
            }
        }
    }

    private static let allowedCDNSuffixes = [
        ".bilivideo.com", ".bilivideo.cn", ".bilivideo.net",
        ".biliapi.net", ".hdslb.com", ".acgvideo.com",
    ]
    static func strictCDNHostLabel(for host: String?) -> String {
        guard let raw = host?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return "unknown"
        }
        guard allowedCDNSuffixes.contains(where: { raw.hasSuffix($0) }) else {
            return "other"
        }
        return SharedRelayHostLabel.cdnHostLabel(raw)
    }

    /// Last verified delivery for this relay's currently accepted route and network epoch.
    /// A preflight-selected anchor, stale epoch or deterministically rejected URL is not evidence.
    var currentVerifiedTransferHost: String? {
        let epoch = NetworkPathSnapshot.shared.networkGeneration
        return stateLock.withLock { state in
            guard !state.isClosed, state.stickyEpoch == epoch,
                  let url = state.stickyURL, state.invalidCandidateEpochs[url] != epoch,
                  let verified = state.telemetry.verifiedTransferHost,
                  verified == url.host?.lowercased() else { return nil }
            return verified
        }
    }

    /// Pinned strict 206 + actual anchor body proof, NOT native playback or
    /// throughput evidence. Rank a declared same-host audio route only.
    var currentVerifiedAnchorHostForAudioPreference:String? {
        let epoch=NetworkPathSnapshot.shared.networkGeneration
        return stateLock.withLock {state in
            guard !state.isClosed,state.stickyEpoch==epoch,let anchor=state.pinnedDescriptor?.anchorURL,
                  state.invalidCandidateEpochs[anchor] != epoch else{return nil}
            return anchor.host?.lowercased()
        }
    }

    var isClosed: Bool {
        stateLock.withLock { $0.isClosed }
    }

    var telemetrySnapshot: TelemetrySnapshot {
        stateLock.withLock { $0.telemetry }
    }

    private func areAllApprovedURLsExpired(now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        guard !scope.approvedURLs.isEmpty else { return false }
        var sawExpiration = false
        for url in scope.approvedURLs {
            guard let expiry = PlayURLMediaExpiration.expirationTimestamp(in: url.absoluteString), expiry.isFinite else {
                return false
            }
            sawExpiration = true
            if expiry > now { return false }
        }
        return sawExpiration
    }

    private static func emitLog(metricsID: String?, message: String) {
        guard let metricsID, !metricsID.isEmpty else { return }
        Task { @MainActor in
            SharedRelayMetrics.record(.manifestStage, metricsID: metricsID, message: message)
        }
    }

    func hasPinnedProgressiveObject(_ url:URL)->Bool {
        let epoch=NetworkPathSnapshot.shared.networkGeneration
        return stateLock.withLock { state in
            guard !state.isClosed,state.stickyEpoch==epoch,let object=state.pinnedDescriptor else{return false}
            return object.anchorURL==url && object.totalLength>0 && !object.strongETag.isEmpty
        }
    }

    private func recordRouteHealth(
        _ leg: MPVRelayHealthLeg, _ outcome: MPVRelayHealthLeg.Outcome,
        isStartup: Bool = false, startupMilliseconds: Int? = nil
    ) {
        guard !isSpeculativeProgressiveRelay || speculativeProgressiveLease?.isPromoted==true else{return}
        guard let succeeded = leg.verdict(
            outcome, current: .current(), offline: NetworkPathSnapshot.shared.networkUnavailable == true,
            cancelled: Task.isCancelled || stateLock.withLock({ $0.isClosed }))
        else { return }
        PlaybackCDNRouteHealthStore.shared.record(
            url: leg.url, scope: leg.scope, succeeded: succeeded, isStartup: isStartup,
            slowStartup: (startupMilliseconds ?? 0) >= MPVStableVideoRangeRelayPolicy.slowStartupPreflightMilliseconds,
            startupMilliseconds: startupMilliseconds,
            nativeVideoLegToFirstObservedBodyMilliseconds: succeeded ? leg.nativeVideoLegToFirstObservedBodyMilliseconds : nil)
        if succeeded, isStartup, let startupMilliseconds {
            MPVSlowStartupHostAvoidance.shared.recordVerifiedStartup(
                host: leg.url.host, startupMilliseconds: startupMilliseconds, scope: leg.scope)
        }
    }

    static func fallbackReasonCategory(for error: Error?) -> String {
        guard let error else { return "preflightEmpty" }
        if error is CancellationError { return "cancelled" }
        if error is MPVRelayAnchorBodyProofTimeout { return "anchorBodyTimeout" }
        if error is MPVRelayAnchorEmptyBodyEOF { return "anchorBodyEmptyEOF" }
        if error is HLSRemoteDeterministicIdentityError { return "deterministicIdentity" }
        if let failure = error as? HLSBridgeRemoteFailure {
            switch failure.category {
            case .rangeUnsupported: return "rangeUnsupported"
            case .invalidResponse: return "invalidResponse"
            case .serverUnavailable: return "serverUnavailable"
            default: return "networkError"
            }
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            if ns.code == URLError.cancelled.rawValue { return "cancelled" }
            if ns.code == URLError.timedOut.rawValue { return "timeout" }
            return "networkError"
        }
        return "networkError"
    }

    static func redactedURLErrorCode(for error: Error) -> Int? {
        if error is HLSRemoteDeterministicIdentityError
            || error is HLSRemoteDisallowedRedirectError
            || error is CancellationError
            || error is HLSBridgeRemoteFailure
            || error is MPVRelayAnchorBodyProofTimeout
            || error is MPVRelayAnchorEmptyBodyEOF
        { return nil }
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain else { return nil }
        return ns.code
    }

    static func isDisallowedRedirectResponse(_ response: HTTPURLResponse, requestURL: URL) -> Bool {
        guard [301, 302, 303, 307, 308].contains(response.statusCode),
              let rawLocation = response.value(forHTTPHeaderField: "Location")?
                  .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawLocation.isEmpty,
              let targetURL = URL(string: rawLocation, relativeTo: response.url ?? requestURL)?.absoluteURL
        else { return false }
        return !SharedMediaProbeRedirectFence.permitsRedirect(original: requestURL, target: targetURL)
    }

    struct HLSRemoteDisallowedRedirectError: Error, Equatable, Sendable {
        let statusCode: Int
        var targetHostLabel: String? = nil
        var excludedByMCDNPolicy:Bool = false
        var redirectDiagnostics:[String:String]? = nil
    }

    private func recordStartSummaryIfNeeded(
        outcome: String, reason: String, selectedURL: URL?, elapsedMs: Int
    ) {
        let summary: (logLine: String, snapshot: TelemetrySnapshot)? = stateLock.withLock { state in
            guard !state.didLogStart else { return nil }
            state.didLogStart = true
            state.telemetry.startOutcome = outcome
            state.telemetry.fallbackReason = reason
            state.telemetry.startElapsedMs = max(0, elapsedMs)
            if outcome == "on" || outcome == "backupProbe" {
                state.startupRangeSamplingAt = CACurrentMediaTime()
            }
            state.telemetry.selectedCDN = selectedURL.map { Self.strictCDNHostLabel(for: $0.host) } ?? "none"
            return (state.telemetry.startLogMessage(isAutomatic: scope.isAutomaticSelection), state.telemetry)
        }
        if let summary {
            Self.emitLog(metricsID: metricsID, message: summary.logLine)
            #if os(macOS)
            if MacPlaybackDiagLogger.isEnabled, let metricsID, !metricsID.isEmpty {
                var payload = summary.snapshot.startDiagFields(isAutomatic: scope.isAutomaticSelection)
                if let attempt = UUID(uuidString: metricsID) {
                    payload["nativeAttemptID"] = attempt.uuidString
                } else {
                    payload["bvid"] = metricsID
                }
                MacPlaybackDiagLogger.write(payload)
            }
            #endif
        }
    }

    deinit { stop() }

    @discardableResult
    private func finishStart(
        _ result: Result<NWEndpoint.Port, Error>,
        beforeResume: (() -> Void)? = nil
    ) -> Bool {
        let claimed = stateLock.withLock { state -> (CheckedContinuation<NWEndpoint.Port, Error>?, Task<Void, Never>?) in
            let cont = state.startContinuation
            state.startContinuation = nil
            let task = state.startDeadlineTask
            state.startDeadlineTask = nil
            return (cont, task)
        }
        claimed.1?.cancel()
        guard let continuation = claimed.0 else { return false }
        beforeResume?()
        continuation.resume(with: result)
        return true
    }

    enum RelayURLProbeDisposition: String, Sendable, Equatable {
        case confirmedPlayable
        case validatorIncompatible
        case confirmedUnplayable
        case transientUnavailable
        case timedOut
        case cancelled

        /// Both terminal and transient failures skip this attempt's direct
        /// open. Only confirmedUnplayable is carried across attempts.
        var blocksDirectFallbackThisAttempt: Bool {
            self == .confirmedUnplayable || self == .transientUnavailable
        }
    }

    struct RelayStartCandidateEvidence: Sendable, Equatable {
        let url: URL
        let disposition: RelayURLProbeDisposition
        let reason: String
        let statusCode: Int?
        var elapsedMilliseconds: Int? = nil
        var redirectDiagnostics:[String:String]? = nil
    }

    /// Returns per-URL probe evidence recorded during this relay start only.
    /// Unprobed URLs are intentionally absent so unknown candidates are never treated as failed.
    func startCandidateEvidenceSnapshot() -> [URL: RelayStartCandidateEvidence] {
        stateLock.withLock { $0.candidateEvidence }
    }

    static func selectDirectFallbackURL(
        primaryURL: URL,
        approvedURLs: [URL],
        evidence: [URL: MPVStableVideoRangeRelay.RelayStartCandidateEvidence],
        excludedURLs: Set<URL> = [],
        isAutomaticSelection: Bool = true,
        excludeBiliMCDN: Bool = SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN()
    ) -> URL? {
        let primaryAllowed=approvedURLs.contains(where:{$0.absoluteString==primaryURL.absoluteString})
            && BiliDeclaredMediaPolicy.acceptsRelay(primaryURL)
            && SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(primaryURL,excludeBiliMCDN:excludeBiliMCDN)
            && !excludedURLs.contains(primaryURL)
        if primaryAllowed,evidence[primaryURL]?.disposition.blocksDirectFallbackThisAttempt != true { return primaryURL }
        guard isAutomaticSelection else { return nil }
        let eligible = approvedURLs.filter { url in
            url != primaryURL && BiliDeclaredMediaPolicy.acceptsRelay(url) && SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(url,excludeBiliMCDN:excludeBiliMCDN)
                && !excludedURLs.contains(url)
                && evidence[url]?.disposition.blocksDirectFallbackThisAttempt != true
        }
        guard !eligible.isEmpty else { return nil }
        let clean = eligible.filter { !$0.isPCDNOrMCDNURL }
        let pcdn = eligible.filter(\.isPCDNOrMCDNURL)
        return (clean + pcdn).first
    }

    /// Same-quality clean alternative is eligible only after an authoritative
    /// redirect rejection has removed all clean choices. An unverified MCDN
    /// may be skipped; if no declared candidate remains, the same policy applies.
    static let redirectMCDNTrapReason = "disallowedRedirectMCDNOnlyCleanAlternative"
    static func shouldSkipRedirectMCDNTrap(
        primaryURL: URL, directURL: URL?, approvedURLs: [URL],
        evidence: [URL: RelayStartCandidateEvidence], excludedURLs: Set<URL>,
        isAutomaticSelection: Bool, hasSameQualityCleanAlternative: Bool,
        excludeBiliMCDN: Bool = SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN()
    ) -> Bool {
        guard isAutomaticSelection, hasSameQualityCleanAlternative, approvedURLs.contains(primaryURL),
              let rejected = evidence[primaryURL],
              rejected.disposition == .confirmedUnplayable, rejected.reason == "disallowedRedirect",
              rejected.statusCode.map({ [301, 302, 303, 307, 308].contains($0) }) == true
        else { return false }
        if let directURL {
            guard directURL.isPCDNOrMCDNURL, approvedURLs.contains(directURL),
                  evidence[directURL]?.disposition != .confirmedPlayable,
                  evidence[directURL]?.disposition != .validatorIncompatible,
                  evidence[directURL]?.disposition != .confirmedUnplayable,
                  !excludedURLs.contains(directURL) else { return false }
        } else {
            // A nil supplied by a caller is not proof of exhaustion by itself.
            guard selectDirectFallbackURL(primaryURL: primaryURL, approvedURLs: approvedURLs,
                evidence: evidence, excludedURLs: excludedURLs, isAutomaticSelection: isAutomaticSelection,excludeBiliMCDN:excludeBiliMCDN) == nil
            else { return false }
        }
        return !approvedURLs.contains { url in
            url != primaryURL && !url.isPCDNOrMCDNURL && !excludedURLs.contains(url)
                && evidence[url]?.disposition != .confirmedUnplayable
        }
    }

    /// Only this listener's unguessable path and actual port can be passed to a renderer.
    /// Do not accept an arbitrary http://127.0.0.1 address from a media payload.
    /// Reuse only a completed strict one-byte anchor on this same unsubmitted
    /// listener. A partial first-byte experiment, native GET/HEAD or any open
    /// connection cannot transfer proof to another audio round.
    func preNativeRetainedPlaybackURL(networkGeneration:UInt64)->URL? {
        guard networkGeneration==NetworkPathSnapshot.shared.networkGeneration else{return nil}
        let retained:URL? = stateLock.withLock {state in
            guard !state.isClosed,state.isStarted,state.stickyEpoch==networkGeneration,
                  state.telemetry.getCount==0,state.telemetry.headCount==0,
                  state.activeConnections.isEmpty,state.activeTasks.isEmpty,
                  let port=state.listenerPort,let descriptor=state.pinnedDescriptor,
                  state.stickyURL==descriptor.anchorURL,state.invalidCandidateEpochs[descriptor.anchorURL] != networkGeneration,
                  let evidence=state.candidateEvidence[descriptor.anchorURL],evidence.disposition == .confirmedPlayable,
                  (evidence.reason=="ok" || evidence.reason=="openRangeFirstBytes"),evidence.statusCode==206 else{return nil}
            return URL(string:"http://127.0.0.1:\(port.rawValue)\(routePath)")
        }
        if retained != nil { discardVideoStartupHandoff() }
        return retained
    }
    func admitNativeBodyHealthSample(sessionID:String,planScope:PlaybackCDNRouteHealthScope,playbackURL:URL,usedRescue:Bool=false) {
        guard sessionID==scope.sessionID, MPVNativeVideoBodyHealthAdmission.permitsSource(automatic:scope.isAutomaticSelection,usedRescue:usedRescue),
              !planScope.isUnknown,
              planScope.isCurrent(), authorizesLocalPlaybackURL(playbackURL),
              NetworkPathSnapshot.shared.networkUnavailable != true else {return}
        stateLock.withLock {
            guard !$0.isClosed, !$0.nativeBodyHealthSpent, $0.telemetry.getCount==0,
                  $0.budgetEpoch==planScope.networkGeneration else {return}
            $0.nativeBodyHealthSpent=true
            $0.nativeBodyHealthAdmission = .init(sessionID:sessionID,scope:planScope,deadline:CACurrentMediaTime()+3)
        }
    }
    func cancelNativeBodyHealthSample() {
        stateLock.withLock { $0.nativeBodyHealthAdmission=nil; $0.nativeBodyHealthSpent=true }
    }

    func authorizesLocalPlaybackURL(_ url:URL)->Bool{
        guard url.scheme=="http",url.host=="127.0.0.1",url.user==nil,url.password==nil,
              url.query==nil,url.fragment==nil,url.path==routePath,
              let port=listener.port, url.port==Int(port.rawValue) else{return false}
        return stateLock.withLock{!$0.isClosed}
    }

    /// Exact current anchor for the already authorized local video listener.
    /// No host inference or URL rewrite; callers use it only for admission.
    func pinnedDeclaredVideoURL(for localURL:URL)->URL? {
        guard authorizesLocalPlaybackURL(localURL) else{return nil}
        return stateLock.withLock {state in
            guard !state.isClosed,let anchor=state.pinnedDescriptor?.anchorURL,
                  scope.approvedURLs.contains(where:{$0.absoluteString==anchor.absoluteString}) else{return nil}
            return anchor
        }
    }

    static func experimentalAudioRepresentationID(_ stream:DASHStream)->String {
        "audio;id=\(stream.id.map(String.init) ?? "-");codecs=\(stream.codecs ?? "-");bw=\(stream.bandwidth.map(String.init) ?? "-")"
    }

    enum ExperimentalAudioPreparationDisposition:String,Sendable {
        case ineligible, reservationUnavailable, tailNotPrepared, ownerChanged, publicationRejected, ready
    }
    enum ExperimentalAudioTakeDisposition:String,Sendable {
        case missingReservation, tailPending, alreadyExposed, ownerChanged, tailExpired, listenerUnavailable, publicationRejected, ready
    }

    /// Retired prefix-retention entrypoint kept as `.ineligible` for Mac desktop compatibility.
    func prepareExperimentalAudioRoute(prefix _:HLSVerifiedStartupPrefix,owner _:MPVAudioRelayBindingExperiment.Owner,
        deadlineAt _:CFTimeInterval,enabled _:Bool=false,isCurrentOwner _:@escaping @Sendable ()->Bool,
        isCurrentAdmission _:(@Sendable ()->Bool)?=nil) async throws -> ExperimentalAudioPreparationDisposition {
        .ineligible
    }

    /// The first-wave parallel audio precheck candidates belong to this existing
    /// listener, even before its port/strict video proof arrives. Each reserved
    /// candidate substitutes its own single bounded probe (zero extra requests);
    /// at most one winning stream survives freeze/publication.
    struct OpenAudioReservation:Sendable {
        fileprivate let id:UUID
        fileprivate let path:String
        let slots:[MPVVideoOpenRangeHandoff.AudioInitializationSlot]
        fileprivate let authorization:MPVVideoOpenRangeHandoff.Authorization
        var slot:MPVVideoOpenRangeHandoff.AudioInitializationSlot { slots[0] }
        func slot(for url:URL)->MPVVideoOpenRangeHandoff.AudioInitializationSlot? {
            slots.first{ $0.source.absoluteString==url.absoluteString }
        }
        func candidateIndex(for url:URL)->Int? {
            slots.firstIndex{ $0.source.absoluteString==url.absoluteString }
        }
        func freeze(deferredWinner:String?)->MPVVideoOpenRangeHandoff.AudioInitializationProof? {
            var winnerProof:MPVVideoOpenRangeHandoff.AudioInitializationProof?
            for candidate in slots {
                if let proof=candidate.freeze(deferredWinner:deferredWinner) {
                    if winnerProof == nil { winnerProof=proof }
                    else { proof.discard() }
                }
            }
            return winnerProof
        }
    }
    func reserveOpenAudioInitializations(owners:[MPVAudioRelayBindingExperiment.Owner],
        isCurrentOwner:@escaping @Sendable ()->Bool,isCurrentAdmission:@escaping @Sendable ()->Bool,
        enabled:Bool=MPVAudioStartupPrecheck.experimentalSingleOpenAudioEnabled)->OpenAudioReservation? {
        guard enabled,!owners.isEmpty,owners.count<=MPVAudioStartupPrecheck.maxConcurrency,
              isCurrentOwner(),isCurrentAdmission(),
              let firstOwner=owners.first,
              let token=try? Self.generateToken() else{return nil}
        var seenSources=Set<String>()
        var slots:[MPVVideoOpenRangeHandoff.AudioInitializationSlot]=[]
        slots.reserveCapacity(owners.count)
        for owner in owners {
            guard owner.seekEpoch==0,
                  owner.relayScope.sessionID==scope.sessionID,owner.relayScope.accountScope==scope.accountScope,
                  owner.sourceScope.networkGeneration==firstOwner.sourceScope.networkGeneration,
                  owner.reusableUntil==firstOwner.reusableUntil,
                  owner.relayScope.approvedURLs.count==1,
                  let source=owner.relayScope.approvedURLs.first,
                  seenSources.insert(source.absoluteString).inserted else{return nil}
            slots.append(.init(owner:owner,source:source))
        }
        let id=UUID()
        guard stateLock.withLock({state in
            guard !state.isClosed,!state.audioPreparationSpent,state.audioReservation==nil else{return false}
            state.audioPreparationSpent=true
            state.audioReservation=(id,firstOwner)
            state.audioReservedOpenOwners=owners
            return true
        }) else{return nil}
        let current:@Sendable ()->Bool={[weak self] in
            guard let self,isCurrentOwner() else{return false}
            return self.stateLock.withLock{!$0.isClosed && $0.audioReservation?.id==id}
        }
        let pending:@Sendable ()->Bool={[weak self] in
            guard let self,current(),isCurrentAdmission() else{return false}
            return self.stateLock.withLock{state in
                !state.isClosed && state.audioReservation?.id==id &&
                    (state.audioRoute==nil || (state.audioRoute?.id==id &&
                        state.audioRoute?.lifetime.mayAdmitStartupPrefix==true))
            }
        }
        let claimCurrent:@Sendable ()->Bool={[weak self] in
            guard let self,current() else{return false}
            return self.stateLock.withLock{state in
                !state.isClosed && state.audioRoute?.id==id && state.audioRoute?.exposed==true &&
                    state.audioRoute?.lifetime.seekEpoch==firstOwner.seekEpoch
            }
        }
        let authorization=MPVVideoOpenRangeHandoff.Authorization(
            networkGeneration:firstOwner.sourceScope.networkGeneration,reusableUntil:firstOwner.reusableUntil,
            isCurrent:{current() && isCurrentAdmission()},isSecurityOwnerCurrent:current,
            canOffer:pending,claim:{pending() && claimCurrent()},claimIsCurrent:claimCurrent,relayAlive:current)
        return .init(id:id,path:"/mpv-audio/\(token).m4s",
            slots:slots,authorization:authorization)
    }
    /// True when the relay's loopback listener is live and holding an audio reservation
    /// (even if video anchor preflight fell back to `.direct` without `pinnedDescriptor`).
    var isAliveForAudioOnly: Bool {
        stateLock.withLock { !$0.isClosed && $0.isStarted && $0.listenerError == nil && $0.audioReservation != nil }
    }
    /// True when the relay is still open (`!isClosed`) and held an audio reservation on this
    /// session — remains true across `discardExperimentalAudioRoute` (which clears `audioReservation`
    /// before raw fallback/rebuild runs) and becomes `false` immediately on `relay.stop()`.
    var isAliveForAudioOnlyRetirement: Bool {
        stateLock.withLock { !$0.isClosed && $0.isStarted && $0.listenerError == nil && $0.audioPreparationSpent }
    }

    func runOpenAudioCandidate(_ reservation:OpenAudioReservation,source:URL,
        requiredBytes:Int,deadlineAt:CFTimeInterval) async -> MPVVideoOpenRangeHandoff.OpenAudioCandidateObservation? {
        guard let slot=reservation.slot(for:source) else{return nil}
        return await MPVVideoOpenRangeHandoff.runAudioCandidate(slot:slot,videoScope:scope,
            requiredBytes:requiredBytes,headers:upstreamHeaders,base:transport.upstream,
            authorization:reservation.authorization,deadlineAt:deadlineAt)
    }
    /// Existing scheduler's exact deferred winner has frozen. Synchronous
    /// publication of the same actual task; never start a second tail.
    func publishOpenAudioInitialization(_ reservation:OpenAudioReservation,
        proof:MPVVideoOpenRangeHandoff.AudioInitializationProof,winner:URL,receipt:SharedAudioAttemptReceipt)->Bool {
        let owner=proof.owner
        guard !receipt.exactFailedURLs.contains(winner),
              reservation.slot(for:winner)?.owner==owner,
              let current=reservation.authorization.isSecurityOwnerCurrent,
              reservation.authorization.permits(winner),reservation.authorization.canOffer(),
              let lease=proof.take(currentOwner:owner,deferredWinner:winner,receipt:receipt) else{
            proof.discard();return false
        }
        let published=stateLock.withLock{state in
            guard !state.isClosed,state.isStarted,state.audioReservation?.id==reservation.id,
                  state.audioReservedOpenOwners.contains(owner) || state.audioReservation?.owner==owner,
                  state.audioRoute==nil else{return false}
            state.audioReservation=(reservation.id,owner)
            state.audioReservedOpenOwners=[]
            state.audioRoute = .init(id:reservation.id,owner:owner,path:reservation.path,
                body:.init(lease:lease,initialLeaseClaim:OpenRangeInitialLeaseClaim()),
                isCurrentOwner:current,lifetime:.init(seekEpoch:owner.seekEpoch),
                progressTracker:.init(routeID:reservation.id,seekEpoch:owner.seekEpoch))
            return true
        }
        if !published{lease.cancelUnused();return false}
        guard reservation.authorization.permits(winner) else{discardExperimentalAudioRoute(for:owner);return false}
        return true
    }

    /// Non-consuming snapshot for transferring an ALREADY reserved preparation
    /// to the FILE_LOADED gate. Never starts a new tail or proves native readiness.
    func experimentalAudioReservationDisposition(for owner:MPVAudioRelayBindingExperiment.Owner)->ExperimentalAudioTakeDisposition {
        let captured=stateLock.withLock {state -> (ExperimentalAudioRoute?,ExperimentalAudioTakeDisposition) in
            guard !state.isClosed,state.audioReservation?.owner==owner else{return(nil,.missingReservation)}
            guard let route=state.audioRoute else{return(nil,.tailPending)}
            return route.exposed ? (nil,.alreadyExposed):(route,.ready)
        }
        guard let route=captured.0 else{return captured.1}
        return route.body.hasUnclaimedPreparedStream ? .ready:.tailExpired
    }

    /// Ready-only handoff. Taking while preparation is pending abandons that
    /// exact reservation; native keeps the original direct route. No wait.
    func takeReadyExperimentalAudioResult(for owner:MPVAudioRelayBindingExperiment.Owner)
        -> (url:URL?,disposition:ExperimentalAudioTakeDisposition) {
        let captured=stateLock.withLock {state -> (ExperimentalAudioRoute?,ExperimentalAudioTakeDisposition) in
            guard state.audioReservation?.owner==owner else{return(nil,.missingReservation)}
            guard let route=state.audioRoute else{state.audioReservation=nil;return(nil,.tailPending)}
            return route.exposed ? (nil,.alreadyExposed):(route,.ready)
        }
        guard let route=captured.0 else{return(nil,captured.1)}
        guard route.permitsNewRequest() else{discardExperimentalAudioRoute(for:owner);return(nil,.ownerChanged)}
        guard route.body.hasUnclaimedPreparedStream else{discardExperimentalAudioRoute(for:owner);return(nil,.tailExpired)}
        guard let port=listener.port,
              let url=URL(string:"http://127.0.0.1:\(port.rawValue)"+route.path) else {
            discardExperimentalAudioRoute(for:owner);return(nil,.listenerUnavailable)
        }
        let exposed=stateLock.withLock {state in
            guard !state.isClosed,state.audioRoute?.id==route.id,state.audioRoute?.exposed==false else{return false}
            state.audioRoute?.exposed=true
            return true
        }
        guard exposed else{return(nil,.publicationRejected)}
        guard route.permitsNewRequest() else{discardExperimentalAudioRoute(for:owner);return(nil,.ownerChanged)}
        return(url,.ready)
    }

    private func matchingExperimentalAudioRoute(_ url:URL,for owner:MPVAudioRelayBindingExperiment.Owner)->ExperimentalAudioRoute? {
        guard url.scheme=="http",url.host=="127.0.0.1",url.user==nil,url.password==nil,
              url.query==nil,url.fragment==nil,
              let port=listener.port,url.port==Int(port.rawValue),
              let route=stateLock.withLock({$0.isClosed ? nil:$0.audioRoute}),
              route.exposed,route.owner==owner,
              url.absoluteString=="http://127.0.0.1:\(port.rawValue)"+route.path,
              Self.constantTimeEquals(url.path,route.path)
        else{return nil}
        return route
    }

    /// Before submitting a new local token, require the exact still-valid
    /// declaration and epoch, not only the URL identity.
    func authorizesExperimentalAudioURL(_ url:URL,for owner:MPVAudioRelayBindingExperiment.Owner)->Bool {
        guard let route=matchingExperimentalAudioRoute(url,for:owner),
              route.lifetime.mayAdmitStartupPrefix else{return false}
        return route.permitsNewRequest()
    }

    /// Only for mapping a positive already-submitted native ACK/decoded result.
    /// The native reducer must separately prove that exact command and selection;
    /// an accepted body is not revoked merely because its signed URL expires.
    func matchesCurrentExperimentalAudioURL(_ url:URL,for owner:MPVAudioRelayBindingExperiment.Owner)->Bool {
        matchingExperimentalAudioRoute(url,for:owner)?.isCurrentOwner()==true
    }

    /// An exact positive native ACK and decoded selection consumes startup
    /// admission. Keep the already running audio request; future GETs are cold.
    func markExperimentalAudioAccepted(for owner:MPVAudioRelayBindingExperiment.Owner)->Bool {
        guard let route=stateLock.withLock({state in
            state.audioReservation?.owner==owner && state.audioRoute?.owner==owner ? state.audioRoute:nil
        }),route.exposed,route.isCurrentOwner() else{return false}
        let marked=stateLock.withLock {state in
            guard !state.isClosed,state.audioRoute?.id==route.id,
                  state.audioReservation?.owner==owner,state.audioRoute?.exposed==true,
                  state.audioRoute?.lifetime==route.lifetime,
                  state.audioRoute?.lifetime.markAccepted()==true else{return false}
            return true
        }
        if marked {route.body.cancelUnused()}
        return marked
    }

    /// Same path, same immutable native binding; only a real accepted seek may
    /// advance the epoch. Old audio activity cannot open another upstream leg.
    /// Leave video tasks, resume budget, and health untouched.
    func advanceExperimentalAudioSeek(for owner:MPVAudioRelayBindingExperiment.Owner,to seekEpoch:UInt64)->Bool {
        guard let route=stateLock.withLock({state in
            state.audioReservation?.owner==owner && state.audioRoute?.owner==owner ? state.audioRoute:nil
        }),route.exposed,route.permitsNewRequest(),!route.body.descriptor.strongETag.isEmpty else{return false}
        let retired=stateLock.withLock {state -> [UInt64]? in
            guard !state.isClosed,state.audioRoute?.id==route.id,
                  state.audioReservation?.owner==owner,state.audioRoute?.exposed==true,
                  state.audioRoute?.lifetime==route.lifetime,
                  state.audioRoute?.lifetime.advanceSeek(to:seekEpoch)==true else{return nil}
            state.audioRoute?.progressTracker.resetForSeekEpoch(seekEpoch)
            let ids=Array(state.audioConnections)
            state.audioConnections.removeAll()
            return ids
        }
        guard let retired else{return false}
        route.body.cancelUnused()
        for id in retired {releaseConnection(id)}
        // A concurrent owner/network invalidation cannot authorize a new seek.
        return route.permitsNewRequest()
    }

    /// Navigation/owner loss (including a pre-acceptance seek) explicitly
    /// retires only this audio token. Expiry of new requests is separate.
    func discardExperimentalAudioRoute(for owner:MPVAudioRelayBindingExperiment.Owner) {
        let retired=stateLock.withLock {state -> (ExperimentalAudioBody?,[UInt64]) in
            guard state.audioReservation?.owner==owner || state.audioReservedOpenOwners.contains(owner) else{return(nil,[])}
            let route=state.audioRoute
            state.audioReservation=nil;state.audioReservedOpenOwners=[];state.audioRoute=nil
            let ids=Array(state.audioConnections);state.audioConnections.removeAll()
            return(route?.body,ids)
        }
        retired.0?.cancelUnused()
        for id in retired.1 {releaseConnection(id)}
    }

    /// Distinguishes relay-only validator incompatibilities and cancellations/timeouts from
    /// authoritative HTTP >= 400 or completed transport failures where direct libmpv open would stall.
    static func classifyProbeError(
        _ error: Error,
        isDeterministicIdentity: Bool
    ) -> (disposition: RelayURLProbeDisposition, reason: String, statusCode: Int?) {
        let identityError = error as? HLSRemoteDeterministicIdentityError
        let failure = startupHTTPFailure(for: error)
        if (isDeterministicIdentity || identityError != nil),
           failure?.statusCode.map({ (400...599).contains($0) }) != true {
            return (.validatorIncompatible, "deterministicIdentity", identityError?.underlying.statusCode)
        }
        if let redirect = error as? HLSRemoteDisallowedRedirectError {
            return (.confirmedUnplayable, "disallowedRedirect", redirect.statusCode)
        }
        if error is CancellationError {
            return (.cancelled, "cancelled", nil)
        }
        if error is MPVRelayAnchorBodyProofTimeout {
            return (.timedOut, "anchorBodyTimeout", nil)
        }
        if error is MPVRelayAnchorEmptyBodyEOF {
            return (.confirmedUnplayable, "anchorBodyEmptyEOF", 206)
        }
        if let failure {
            let reason = fallbackReasonCategory(for: failure)
            if failure.category == .rangeUnsupported {
                return (.validatorIncompatible, reason, failure.statusCode)
            }
            if let code = failure.statusCode {
                if !failure.isPolicyExclusion, PlaybackTransientRouteEvidence.isTemporaryHTTPStatus(code) {
                    return (.transientUnavailable, reason, code)
                }
                if (400...599).contains(code) {
                    return (.confirmedUnplayable, reason, code)
                }
                return (.validatorIncompatible, reason, code)
            }
            if !failure.isPolicyExclusion, failure.isTransientTransportFailure {
                return (.transientUnavailable, reason, nil)
            }
            switch failure.category {
            case .timeout:
                return (.timedOut, "timeout", nil)
            case .cancelled:
                return (.cancelled, "cancelled", nil)
            case .invalidResponse, .serverUnavailable, .network:
                return (.confirmedUnplayable, reason, nil)
            default:
                return (.timedOut, reason, nil)
            }
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain, let code = URLError.Code(rawValue: ns.code) as URLError.Code? {
            switch code {
            case .cancelled:
                return (.cancelled, "cancelled", nil)
            case .timedOut:
                return (.timedOut, "timeout", nil)
            case .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet:
                return (.transientUnavailable, "networkError", nil)
            case .resourceUnavailable, .internationalRoamingOff,
                 .dataNotAllowed, .badServerResponse, .zeroByteResource,
                 .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
                 .clientCertificateRejected, .clientCertificateRequired:
                return (.confirmedUnplayable, "networkError", nil)
            default:
                return (.timedOut, "networkError", nil)
            }
        }
        return (.timedOut, fallbackReasonCategory(for: error), nil)
    }

    private func recordCandidateEvidence(
        url: URL,
        disposition: RelayURLProbeDisposition,
        reason: String,
        statusCode: Int?, error: Error? = nil, elapsedMilliseconds: Int? = nil
    ) {
        let redirect=error as? HLSRemoteDisallowedRedirectError
        if let redirect {
            let details=(redirect.redirectDiagnostics ?? [:]).sorted{$0.key<$1.key}.map{"\($0.key)=\($0.value)"}.joined(separator:" ")
            Self.emitLog(metricsID: metricsID, message: "relayPolicyReject kind=\(redirect.excludedByMCDNPolicy ? "excludedBiliMCDN" : "disallowedRedirect") status=\(redirect.statusCode) source=\(SharedAudioProbeTransportTrace.redirectPublicFamily(url.host)) target=\(redirect.redirectDiagnostics?["targetPublicFamily"] ?? "unknown") \(details)")
        }
        let entry = RelayStartCandidateEvidence(
            url: url, disposition: disposition, reason: reason, statusCode: statusCode, elapsedMilliseconds: elapsedMilliseconds,
            redirectDiagnostics:redirect?.redirectDiagnostics)
        stateLock.withLock { $0.candidateEvidence[url] = entry }
    }

    /// Passive snapshot of bytes already served to local mpv on this audio route.
    /// When `seekEpoch` is specified, only returns progress matching that exact seek epoch.
    func experimentalAudioByteProgressSnapshot(
        for owner: MPVAudioRelayBindingExperiment.Owner,
        seekEpoch: UInt64? = nil
    ) -> ExperimentalAudioByteProgress? {
        let captured: (ExperimentalAudioProgressTracker, UInt64)? = stateLock.withLock { state in
            guard !state.isClosed, let route = state.audioRoute, route.owner == owner else { return nil }
            let expectedEpoch = seekEpoch ?? route.lifetime.seekEpoch
            guard route.lifetime.seekEpoch == expectedEpoch else { return nil }
            return (route.progressTracker, expectedEpoch)
        }
        guard let (tracker, expectedEpoch) = captured else { return nil }
        return tracker.snapshot(expectedSeekEpoch: expectedEpoch)
    }

    private struct ProbeResult: Sendable {
        var descriptor: PinnedObjectDescriptor?
        var rejectedPrimaryURL: URL?
        var rejectedPrimaryEpoch: UInt64? = nil
        var failureCategory: String = "none"
        var backupState: String = "none"
        var primaryStatusCode: Int? = nil
        var primaryURLErrorCode: Int? = nil
        var backupHost: String? = nil
        var backupReason: String? = nil
        var backupStatusCode: Int? = nil
        var backupURLErrorCode: Int? = nil
        var hedgeTelemetry = HedgeTelemetry()
    }

    private enum SingleProbeOutcome: Sendable {
        case success(PinnedObjectDescriptor, headerValidatedAt: CFTimeInterval, bodyVerifiedAt: CFTimeInterval)
        case failure(error: Error, isDeterministicIdentity: Bool, headerValidatedAt: CFTimeInterval?)
    }

    func start() async throws -> URL {
        let claimedStart = stateLock.withLock { state -> Bool in
            guard !state.isClosed, !state.isStarted else { return false }
            state.isStarted = true
            return true
        }
        guard claimedStart else {
            throw CancellationError()
        }
        let startClock = CACurrentMediaTime()
        let wholeStartDeadlineAt = startClock + (Double(MPVStableVideoRangeRelayPolicy.preflightTimeoutNanoseconds) / 1_000_000_000)

        // Start loopback NWListener concurrently with the remote `bytes=0-0` anchor probe.
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                let resolution = self.stateLock.withLock { s -> (isClosed: Bool, port: NWEndpoint.Port?) in
                    guard !s.isClosed else { return (true, nil) }
                    if let port = self.listener.port {
                        s.listenerPort = port
                        return (false, port)
                    }
                    s.listenerError = PlayerEngineError.unsupportedMedia
                    return (false, nil)
                }
                guard !resolution.isClosed else { return }
                if let port = resolution.port {
                    _ = self.finishStart(.success(port))
                } else {
                    _ = self.finishStart(.failure(PlayerEngineError.unsupportedMedia))
                    self.recordStartSummaryIfNeeded(
                        outcome: "directFallback", reason: "listenerError", selectedURL: nil,
                        elapsedMs: Int(((CACurrentMediaTime() - startClock) * 1_000).rounded()))
                    self.stop()
                }
            case .failed(let error):
                self.stateLock.withLock { s in
                    s.listenerPort = nil
                    if s.listenerError == nil { s.listenerError = error }
                }
                _ = self.finishStart(.failure(error))
                self.recordStartSummaryIfNeeded(
                    outcome: "directFallback", reason: "listenerError", selectedURL: nil,
                    elapsedMs: Int(((CACurrentMediaTime() - startClock) * 1_000).rounded()))
                self.stop()
            case .waiting(let error):
                self.stateLock.withLock { s in
                    s.listenerPort = nil
                    if s.listenerError == nil { s.listenerError = error }
                }
                _ = self.finishStart(.failure(error))
                self.recordStartSummaryIfNeeded(
                    outcome: "directFallback", reason: "listenerError", selectedURL: nil,
                    elapsedMs: Int(((CACurrentMediaTime() - startClock) * 1_000).rounded()))
                self.stop()
            case .cancelled:
                self.stateLock.withLock { s in
                    s.listenerPort = nil
                    if s.listenerError == nil { s.listenerError = CancellationError() }
                }
                if self.finishStart(.failure(CancellationError())) {
                    self.recordStartSummaryIfNeeded(
                        outcome: "cancelled", reason: "cancelled", selectedURL: nil,
                        elapsedMs: Int(((CACurrentMediaTime() - startClock) * 1_000).rounded()))
                }
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] in self?.handleConnection($0) }
        listener.start(queue: queue)

        // Probe the app-selected URL first under the fixed 2.5s total startup deadline.
        // In automatic mode only, a prompt terminal route/identity failure may try at most
        // one distinct declared backup candidate sequentially within the remaining budget.
        var probeResult = ProbeResult()
        do {
            let timed = try await withTaskCancellationHandler {
                try await PendingTaskDeadline.value(within: MPVStableVideoRangeRelayPolicy.preflightTimeoutNanoseconds) {
                    await self.probeAnchor(deadlineAt: wholeStartDeadlineAt)
                }
            } onCancel: {
                self.stop()
            }
            if let outer = timed {
                probeResult = outer
            } else {
                probeResult.failureCategory = "timeout"
            }
        } catch {
            probeResult = ProbeResult(failureCategory: Self.fallbackReasonCategory(for: error))
        }
        stateLock.withLock { state in
            state.telemetry.backupState = probeResult.backupState
            state.telemetry.hedgeTelemetry = probeResult.hedgeTelemetry
            state.telemetry.primaryStatusCode = probeResult.primaryStatusCode
            state.telemetry.primaryURLErrorCode = probeResult.primaryURLErrorCode
            state.telemetry.backupHost = probeResult.backupHost
            state.telemetry.backupReason = probeResult.backupReason
            state.telemetry.backupStatusCode = probeResult.backupStatusCode
            state.telemetry.backupURLErrorCode = probeResult.backupURLErrorCode
        }
        guard let descriptor = probeResult.descriptor else {
            let elapsedMs = Int(((CACurrentMediaTime() - startClock) * 1_000).rounded())
            let isCancelled = probeResult.failureCategory == "cancelled" || Task.isCancelled
            recordStartSummaryIfNeeded(
                outcome: isCancelled ? "cancelled" : "directFallback",
                reason: isCancelled ? "cancelled" : (probeResult.failureCategory == "none" ? "preflightEmpty" : probeResult.failureCategory),
                selectedURL: nil, elapsedMs: elapsedMs)
            // Keep the already-bound loopback NWListener alive when video falls back to `.direct`
            // on a non-cancelled, non-listener-error failure so `serveExperimentalAudio` can serve
            // a verified single-open audio initializer independently of `pinnedDescriptor`.
            let preserveAudioOnlyListener = !isCancelled && stateLock.withLock { state in
                !state.isClosed && state.listenerError == nil && state.audioReservation != nil
            }
            if !preserveAudioOnlyListener {
                stop()
            }
            throw PlayerEngineError.unsupportedMedia
        }
        let rejectedPrimaryURL = probeResult.rejectedPrimaryURL
        let rejectedPrimaryEpoch = probeResult.rejectedPrimaryEpoch
        let remainingNanoseconds = UInt64(max(0.05, wholeStartDeadlineAt - CACurrentMediaTime()) * 1_000_000_000)

        let port: NWEndpoint.Port
        do {
            port = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<NWEndpoint.Port, Error>) in
                    enum ListenerCheck {
                        case ready(NWEndpoint.Port)
                        case failed(Error)
                        case cancelled
                        case pending
                    }
                    let check: ListenerCheck = stateLock.withLock { state in
                        guard !state.isClosed, !Task.isCancelled, state.pinnedDescriptor == nil else {
                            return .cancelled
                        }
                        state.pinnedDescriptor = descriptor
                        state.activeVideoStrongETag = descriptor.strongETag
                        state.stickyURL = descriptor.anchorURL
                        state.stickyEpoch = NetworkPathSnapshot.shared.networkGeneration
                        state.budgetEpoch = state.stickyEpoch
                        if let rejectedPrimaryURL, rejectedPrimaryURL != descriptor.anchorURL,
                           rejectedPrimaryEpoch.map({ $0 == state.stickyEpoch }) ?? true {
                            state.invalidCandidateEpochs[rejectedPrimaryURL] = state.stickyEpoch
                        }
                        if let existingError = state.listenerError {
                            return .failed(existingError)
                        }
                        if let existingPort = state.listenerPort {
                            return .ready(existingPort)
                        }
                        state.startContinuation = continuation
                        state.startDeadlineTask = Task { [weak self] in
                            try? await Task.sleep(nanoseconds: remainingNanoseconds)
                            guard !Task.isCancelled, let self else { return }
                            // Atomically claim & nil startContinuation via finishStart; record timeout telemetry
                            // before resuming the continuation so `start()` cannot misattribute it as `cancelled`.
                            guard self.finishStart(.failure(CancellationError()), beforeResume: {
                                self.recordStartSummaryIfNeeded(
                                    outcome: "directFallback", reason: "timeout", selectedURL: nil,
                                    elapsedMs: Int(((CACurrentMediaTime() - startClock) * 1_000).rounded()))
                            }) else { return }
                            self.stop()
                        }
                        return .pending
                    }
                    switch check {
                    case .ready(let existingPort):
                        continuation.resume(returning: existingPort)
                    case .failed(let existingError):
                        continuation.resume(throwing: existingError)
                    case .cancelled:
                        continuation.resume(throwing: CancellationError())
                    case .pending:
                        break
                    }
                }
            } onCancel: {
                self.recordStartSummaryIfNeeded(
                    outcome: "cancelled", reason: "cancelled", selectedURL: nil,
                    elapsedMs: Int(((CACurrentMediaTime() - startClock) * 1_000).rounded()))
                self.stop()
            }
        } catch {
            let isCancelled = error is CancellationError || Task.isCancelled
            recordStartSummaryIfNeeded(
                outcome: isCancelled ? "cancelled" : "directFallback",
                reason: isCancelled ? "cancelled" : "listenerError",
                selectedURL: nil,
                elapsedMs: Int(((CACurrentMediaTime() - startClock) * 1_000).rounded()))
            stop()
            throw error
        }

        let isClosed = stateLock.withLock { $0.isClosed }
        guard !isClosed,
              let url = URL(string: "http://127.0.0.1:\(port.rawValue)\(routePath)")
        else {
            recordStartSummaryIfNeeded(
                outcome: "directFallback", reason: "listenerError", selectedURL: nil,
                elapsedMs: Int(((CACurrentMediaTime() - startClock) * 1_000).rounded()))
            stop()
            throw PlayerEngineError.unsupportedMedia
        }
        let startState = probeResult.backupState == "ok" ? "backupProbe" : "on"
        recordStartSummaryIfNeeded(
            outcome: startState, reason: "none", selectedURL: descriptor.anchorURL,
            elapsedMs: Int(((CACurrentMediaTime() - startClock) * 1_000).rounded()))
        return url
    }

    func discardVideoStartupHandoff(){
        // Same stateLock order as publish and the first GET. A concurrent
        // seek/owner retirement also invalidates offers not yet published.
        let lease=stateLock.withLock {state in
            state.videoStartupHandoffState = .retired
            return videoHandoff.withLock{pending in let lease=pending;pending=nil;return lease}
        }
        lease?.cancelUnused()
    }
    func stop() {
        let toCancel = stateLock.withLock { state -> (
            [Task<Void, Never>], [NWConnection], CheckedContinuation<NWEndpoint.Port, Error>?, Task<Void, Never>?, [Task<Void, Never>], String?, ExperimentalAudioBody?
        ) in
            guard !state.isClosed else { return ([], [], nil, nil, [], nil,nil) }
            state.isClosed = true
            // Atomically finalize pending start state before building relayStop and closing/resuming.
            if state.isStarted && state.telemetry.startOutcome == "pending" {
                state.telemetry.startOutcome = "cancelled"
                if state.telemetry.fallbackReason == "none" {
                    state.telemetry.fallbackReason = "cancelled"
                }
            }
            let stopLog: String?
            if state.isStarted && !state.didLogStop {
                state.didLogStop = true
                stopLog = state.telemetry.stopLogMessage
            } else {
                stopLog = nil
            }
            let tasks = Array(state.activeTasks.values)
            let conns = Array(state.activeConnections.values)
            let hdrTimers = Array(state.headerTimeouts.values)
            state.activeTasks.removeAll(keepingCapacity: false)
            state.activeConnections.removeAll(keepingCapacity: false)
            state.headerTimeouts.removeAll(keepingCapacity: false)
            let cont = state.startContinuation
            state.startContinuation = nil
            let deadlineTask = state.startDeadlineTask
            state.startDeadlineTask = nil
            let audioTail=state.audioRoute?.body
            state.audioReservation=nil;state.audioReservedOpenOwners=[];state.audioRoute=nil;state.audioConnections.removeAll()
            return (tasks, conns, cont, deadlineTask, hdrTimers, stopLog,audioTail)
        }
        toCancel.6?.cancelUnused()
        discardVideoStartupHandoff()
        toCancel.3?.cancel()
        toCancel.4.forEach { $0.cancel() }
        toCancel.2?.resume(throwing: CancellationError())
        toCancel.0.forEach { $0.cancel() }
        toCancel.1.forEach { $0.stateUpdateHandler = nil; $0.cancel() }
        listener.stateUpdateHandler = nil
        listener.newConnectionHandler = nil
        listener.cancel()
        ownedTransport?.invalidate()
        if let stopLog = toCancel.5 { Self.emitLog(metricsID: metricsID, message: stopLog) }
    }

    private func handleConnection(_ connection: NWConnection) {
        guard HLSLoopbackEndpointPolicy.allows(connection.endpoint) else { return connection.cancel() }
        let acceptedID: UInt64? = stateLock.withLock { state in
            guard !state.isClosed, state.activeConnections.count < MPVStableVideoRangeRelayPolicy.maxActiveConnections
            else { return nil }
            let id = state.nextConnectionID
            state.nextConnectionID &+= 1
            state.activeConnections[id] = connection
            state.headerTimeouts[id] = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(MPVStableVideoRangeRelayPolicy.headerReadTimeoutNanoseconds))
                guard !Task.isCancelled, let self else { return }
                // Atomically claim the still-awaiting-header token; if headers already completed, no-op.
                let claimed = self.stateLock.withLock { state -> Bool in
                    state.headerTimeouts.removeValue(forKey: id) != nil
                }
                if claimed { self.releaseConnection(id) }
            }
            return id
        }
        guard let id = acceptedID else { return connection.cancel() }
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            if case .cancelled = state { connection?.stateUpdateHandler = nil; self?.releaseConnection(id) }
            else if case .failed = state { connection?.stateUpdateHandler = nil; self?.releaseConnection(id) }
        }
        connection.start(queue: queue)
        receiveHeaders(from: connection, id: id, buffer: Data())
    }

    private func releaseConnection(_ id: UInt64) {
        let removed = stateLock.withLock {
            $0.audioConnections.remove(id)
            return ( $0.activeTasks.removeValue(forKey: id),
              $0.activeConnections.removeValue(forKey: id),
              $0.headerTimeouts.removeValue(forKey: id) )
        }
        removed.2?.cancel()
        removed.0?.cancel()
        removed.1?.stateUpdateHandler = nil
        removed.1?.cancel()
    }

    private func receiveHeaders(from connection: NWConnection, id: UInt64, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return connection.cancel() }
            if error != nil { return self.releaseConnection(id) }
            var acc = buffer
            if let data { acc.append(data) }
            if let end = acc.range(of: Data("\r\n\r\n".utf8)) {
                let raw = Data(acc[..<end.upperBound])
                // Atomically claim the still-awaiting-header token; if header timeout already won, abort without serving.
                let headerClaim = self.stateLock.withLock { state -> (claimed: Bool, timer: Task<Void, Never>?) in
                    guard !state.isClosed, state.activeConnections[id] != nil else { return (false, nil) }
                    guard let timer = state.headerTimeouts.removeValue(forKey: id) else { return (false, nil) }
                    return (true, timer)
                }
                headerClaim.timer?.cancel()
                guard headerClaim.claimed else { return }
                // Watch for client RST/error (never kill on legal SHUT_WR half-close).
                self.watchClientDisconnect(connection, id: id)
                let task = Task(priority: .userInitiated) { [weak self] in
                    guard let self else { return }
                    await self.serve(rawRequest: raw, connection: connection,id:id)
                    self.releaseConnection(id)
                }
                let cancelNow = self.stateLock.withLock { state -> Bool in
                    guard !state.isClosed, state.activeConnections[id] != nil else { return true }
                    state.activeTasks[id] = task
                    return false
                }
                if cancelNow { task.cancel() }
            } else if isComplete || acc.count > MPVStableVideoRangeRelayPolicy.maxHeaderBytes {
                Task { [weak self] in
                    guard let self else { return }
                    await self.sendError(400, reason: "Bad Request", to: connection)
                    self.releaseConnection(id)
                }
            } else {
                self.receiveHeaders(from: connection, id: id, buffer: acc)
            }
        }
    }

    private func watchClientDisconnect(_ connection: NWConnection, id: UInt64) {
        // Legal HTTP clients may half-close (shutdown(SHUT_WR) -> isComplete == true) while
        // continuing to read the response; only cancel on actual socket errors/RST.
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, isComplete, error in
            guard let self else { return }
            if error != nil {
                self.releaseConnection(id)
            } else if !isComplete {
                self.watchClientDisconnect(connection, id: id)
            }
        }
    }

    private func serve(rawRequest: Data, connection: NWConnection,id:UInt64) async {
        guard let request = HLSProxyRequest(data: rawRequest) else {
            return await sendError(400, reason: "Bad Request", to: connection)
        }
        if let audio=stateLock.withLock({state -> ExperimentalAudioRoute? in
            guard !state.isClosed,let route=state.audioRoute,route.exposed,
                Self.constantTimeEquals(request.path,route.path) else{return nil}
            return route
        }) {
            return await serveExperimentalAudio(request:request,rawRequest:rawRequest,connection:connection,id:id,route:audio)
        }
        guard Self.constantTimeEquals(request.path, routePath) else {
            return await sendError(404, reason: "Not Found", to: connection,
                recordVideoTelemetry: !request.path.hasPrefix("/mpv-audio/"))
        }
        guard request.method == "GET" || request.method == "HEAD" else {
            return await sendError(405, reason: "Method Not Allowed", to: connection)
        }
        // Count the complete local GET/HEAD transaction as well as each
        // actual upstream task. A confirmed claim may reserve only when
        // both are idle. A new local request arriving during the hold waits
        // for that same owner, rather than failing the prepared AV item.
        let localLease=speculativeProgressiveLease
        let localAdmission:ReferenceStandbyRangeAdmissionGate.Admission?
        if isSpeculativeProgressiveRelay {
            guard let localLease,let admitted=await localLease.awaitLocalAdmission() else{
                connection.cancel();return
            }
            localAdmission=admitted
        }else{localAdmission=nil}
        defer{if let localAdmission{localLease?.finishLocalAdmission(localAdmission)}}
        let currentEpoch = NetworkPathSnapshot.shared.networkGeneration
        let snapshot = stateLock.withLock { state in
            (
                state.pinnedDescriptor,
                state.stickyEpoch == currentEpoch ? state.stickyURL : nil,
                state.invalidCandidateEpochs,
                state.structurallyInvalidCandidateEpochs,
                state.activeVideoStrongETag
            )
        }
        guard !Self.hasInvalidRawRangeHeader(rawRequest) else {
            let crHeaders = snapshot.0.map { ["Content-Range": "bytes */\($0.totalLength)"] } ?? [:]
            return await sendError(416, reason: "Range Not Satisfiable", extraHeaders: crHeaders, to: connection)
        }
        guard let descriptor = snapshot.0 else {
            return await sendError(502, reason: "Bad Gateway", to: connection)
        }
        guard let resolved = Self.resolveRange(request.range, totalLength: descriptor.totalLength) else {
            return await sendError(
                416, reason: "Range Not Satisfiable",
                extraHeaders: ["Content-Range": "bytes */\(descriptor.totalLength)"], to: connection)
        }

        // At most four valid downstream requests in the first three seconds of this relay.
        // No request is blocked, rewritten, or retried for measurement.
        let requestAt = CACurrentMediaTime()
        let sample: MPVRelayStartupRangeSample? = stateLock.withLock { state in
            guard let metricsID, !metricsID.isEmpty, !state.isClosed,
                  let samplingAt = state.startupRangeSamplingAt,
                  requestAt - samplingAt <= 3, state.startupRangeSampleCount < 4 else { return nil }
            state.startupRangeSampleCount += 1
            return .init(metricsID: metricsID, index: state.startupRangeSampleCount, requestAt: requestAt,
                requestSinceRelayMilliseconds: Int64(max(0, (requestAt - samplingAt) * 1_000)))
        }
        if let sample {
            let shape = MPVRelayStartupRangeShape(range: resolved, requested: request.range)
            sample.emit(phase: "request", fields: [
                "rangeStartByte": resolved.start, "rangeEndByte": resolved.endInclusive,
                "rangeLengthBytes": resolved.length, "rangeObjectTotalBytes": descriptor.totalLength,
                "rangePrefix32OverlapBytes": shape.overlap(prefixBytes: 32 * 1024),
                "rangePrefix64OverlapBytes": shape.overlap(prefixBytes: 64 * 1024)
            ], kind: shape.kind, head: request.method == "HEAD")
        }

        let response = HLSProxyHTTPResponseBuilder.dataResponse(
            contentType: descriptor.contentType ?? "video/mp4",
            request: request,
            responseLength: resolved.length,
            totalLength: request.range == nil ? nil : descriptor.totalLength,
            servedRange: request.range == nil ? nil : resolved,
            closesConnection: true)
        let baseHeaderData = response.headerData
        let activeStrongETag = snapshot.4
        var headerData = baseHeaderData
        if let activeStrongETag, !activeStrongETag.isEmpty,
           let rangeEnd = headerData.range(of: Data("\r\n\r\n".utf8)) {
            headerData.insert(contentsOf: "\r\nETag: \(activeStrongETag)".utf8, at: rangeEnd.lowerBound)
        }

        let sink = NWConnectionRangeSink(connection: connection)
        if request.method == "HEAD" {
            stateLock.withLock { $0.telemetry.headCount += 1 }
            try? await sink.write(headerData)
            sink.close()
            return
        }
        let admissionAndOffer:(MPVNativeVideoBodyHealthAdmission?,MPVVideoOpenRangeHandoff?)? = stateLock.withLock {state in
            guard !state.isClosed else{return nil}
            state.telemetry.getCount += 1
            // Only the first actual GET can take the single parked lease.
            // HEAD does not consume it; a first nonzero/finite GET retires it.
            let offer=state.telemetry.getCount==1 ? videoHandoff.withLock{pending in
                let lease=pending;pending=nil;return lease
            }:nil
            let admission=state.nativeBodyHealthAdmission.flatMap{ candidate in
                candidate.permitsFirstGET(sessionID:scope.sessionID,epoch:currentEpoch,now:requestAt,
                    getCount:state.telemetry.getCount,start:resolved.start,
                    openEnded:request.range?.start==0 && request.range?.endInclusive==Int64.max) ? candidate:nil
            }
            return (admission,offer)
        }
        guard let (bodyAdmission,offeredHandoff)=admissionAndOffer else{sink.close();return}
        // Close any offer on an early exit before it can be claimed.
        defer{offeredHandoff?.cancelUnused()}

        let approvedSet = Set(scope.approvedURLs)
        if areAllApprovedURLsExpired() {
            offeredHandoff?.cancelUnused(reason: 2)
            return await sendError(403, reason: "Forbidden", to: connection)
        }
        let structurallyEligibleURLs = scope.approvedURLs.filter { snapshot.3[$0] != currentEpoch }
        guard !structurallyEligibleURLs.isEmpty else {
            offeredHandoff?.cancelUnused(reason: 2)
            return await sendError(409, reason: "Conflict", to: connection)
        }
        let eligibleURLs = scope.approvedURLs.filter { snapshot.2[$0] != currentEpoch }
        let chargeResume: @Sendable (UInt64) -> Bool = { [weak self] _ in
            guard let self else { return false }
            let now = CACurrentMediaTime()
            let liveEpoch = NetworkPathSnapshot.shared.networkGeneration
            return self.stateLock.withLock { state in
                guard !state.isClosed else { return false }
                // Only advance budgetEpoch strictly forward against the live network generation.
                if liveEpoch > state.budgetEpoch,
                   state.newEpochRescuesUsed < MPVStableVideoRangeRelayPolicy.maxNewEpochRescues,
                   now - state.lastEpochResetAt >= MPVStableVideoRangeRelayPolicy.budgetReplenishCooldownSeconds
                {
                    state.budgetEpoch = liveEpoch
                    state.newEpochRescuesUsed += 1
                    state.lastEpochResetAt = now
                    state.totalSessionResumes = max(0, state.totalSessionResumes - 2)
                    state.telemetry.newEpochCount += 1
                }
                guard state.totalSessionResumes < MPVStableVideoRangeRelayPolicy.maxTotalSessionResumes else {
                    state.telemetry.budgetDenied += 1
                    return false
                }
                state.totalSessionResumes += 1
                state.telemetry.resumes += 1
                self.hasSessionResumes.store(true, ordering: .relaxed)
                return true
            }
        }
        let nextSequence: @Sendable () -> UInt64 = { [weak self] in
            guard let self else { return 0 }
            return self.stateLock.withLock { state in
                state.nextAttemptSequence &+= 1
                return state.nextAttemptSequence
            }
        }
        let recordSustained: @Sendable (Int64) -> Void = { [weak self] bytes in
            guard let self,
                  self.hasSessionResumes.load(ordering: .relaxed),
                  bytes >= MPVStableVideoRangeRelayPolicy.stableProgressResetBytes
            else { return }
            let now = CACurrentMediaTime()
            self.stateLock.withLock { state in
                guard !state.isClosed, state.totalSessionResumes > 0,
                      now - state.lastReplenishAt >= MPVStableVideoRangeRelayPolicy.budgetReplenishCooldownSeconds
                else { return }
                state.totalSessionResumes -= 1
                if state.totalSessionResumes == 0 {
                    self.hasSessionResumes.store(false, ordering: .relaxed)
                }
                state.lastReplenishAt = now
                state.telemetry.replenishes += 1
            }
        }
        let onFirstChunkSent: (@Sendable (Int) async -> Void)? = sample.map { sample in
            { @Sendable count in sample.emit(phase: "firstDelivered", fields: ["rangeDeliveredBytes": Int64(count)]) }
        }
        let onStartupLegObservation: (@Sendable (HLSRemoteRangeStreamer.StartupLegObservation) -> Void)? = sample.map { sample in
            { @Sendable leg in
                var fields: [String: Int64] = [
                    "rangeLegIndex": Int64(leg.legIndex), "rangeLegStartByte": leg.range.start,
                    "rangeLegLengthBytes": leg.range.length, "rangeLegElapsedMs": Int64(leg.elapsedMilliseconds),
                    "rangeLegReceivedBytes": leg.receivedBytes, "rangeLegObservedEOF": leg.observedEOF ? 1 : 0,
                    "rangeLegCleanExactEOF": leg.cleanExactEOF ? 1 : 0,
                    "rangeLegShortEOF": leg.shortEOF ? 1 : 0,
                    "rangeLegSucceeded": leg.succeeded ? 1 : 0
                ]
                if let ms = leg.headerValidatedMilliseconds { fields["rangeLegHeadersMs"] = Int64(ms) }
                sample.emit(phase: leg.phase.rawValue, fields: fields)
            }
        }

        let markCandidateRejected: @Sendable (URL, UInt64, String?) -> Void = { [weak self] rejectedURL, legEpoch, ifRange in
            guard let self, approvedSet.contains(rejectedURL) else { return }
            let isStructuralFailure = ifRange == nil
            let latestEpoch = NetworkPathSnapshot.shared.networkGeneration
            self.stateLock.withLock { state in
                guard !state.isClosed, legEpoch >= latestEpoch,
                      isStructuralFailure || ifRange == state.activeVideoStrongETag else { return }
                if isStructuralFailure {
                    if let existing = state.structurallyInvalidCandidateEpochs[rejectedURL], legEpoch < existing { return }
                    state.structurallyInvalidCandidateEpochs[rejectedURL] = legEpoch
                }
                if let existing = state.invalidCandidateEpochs[rejectedURL], legEpoch < existing {
                    if !isStructuralFailure { return }
                } else {
                    state.invalidCandidateEpochs[rejectedURL] = legEpoch
                }
                state.telemetry.validatorRejects += 1
                if state.stickyURL == rejectedURL && state.stickyEpoch == legEpoch {
                    state.stickyURL = nil
                    state.telemetry.verifiedTransferHost = nil
                }
            }
        }

        @Sendable func recordStickyDelivery(_ verifiedURL: URL, epoch legEpoch: UInt64, sequence legSequence: UInt64) {
            let latestEpoch = NetworkPathSnapshot.shared.networkGeneration
            stateLock.withLock { state in
                guard !state.isClosed,
                      legEpoch == latestEpoch,
                      legSequence >= state.stickySequence,
                      state.invalidCandidateEpochs[verifiedURL] != legEpoch
                else { return }
                if let previous = state.stickyURL, previous != verifiedURL {
                    state.telemetry.stickySwitches += 1
                }
                state.stickyURL = verifiedURL
                state.stickyEpoch = legEpoch
                state.stickySequence = legSequence
                state.telemetry.selectedCDN = Self.strictCDNHostLabel(for: verifiedURL.host)
                state.telemetry.verifiedTransferHost = verifiedURL.host?.lowercased()
            }
        }

        func makeVideoIdentityPolicy(
            expectedStrongETag: String?,
            isCandidateRejected: @escaping @Sendable (URL, UInt64) -> Bool,
            onDeterministicFailure: (@Sendable (URL, UInt64, String?) -> Void)? = nil,
            abortPassOnPrimaryPreResponseIfRangeFailure: Bool = false,
            collectsInitialNativeVideoBody: Bool = false,
            onVerifiedLegStrongETag: (@Sendable (URL, UInt64, String?) -> Void)? = nil,
            onVerifiedLegDelivered: @escaping @Sendable (URL, UInt64, UInt64, Int?) -> Void
        ) -> HLSRemoteIdentityPolicy {
            HLSRemoteIdentityPolicy(
                expectedTotalLength: descriptor.totalLength,
                expectedStrongETag: expectedStrongETag,
                requireStrongETagForResume: true,
                requireStrict206: true,
                downstreamSilentDeadlineSeconds: MPVStableVideoRangeRelayPolicy.downstreamSilentDeadlineSeconds,
                disableProgressSlowdown: true,
                recordGlobalPaceMetrics: false,
                flushEachValidatedChunk: true,
                maxResumes: HLSMidStreamResumePolicy.maxMidStreamResumes,
                stableProgressResetBytes: MPVStableVideoRangeRelayPolicy.stableProgressResetBytes,
                stableProgressResetSeconds: MPVStableVideoRangeRelayPolicy.stableProgressResetSeconds,
                stallTimeoutSeconds: MPVStableVideoRangeRelayPolicy.remoteStallTimeoutSeconds,
                requestTimeoutSeconds: MPVStableVideoRangeRelayPolicy.transportSafetyTimeoutSeconds,
                currentNetworkGeneration: { NetworkPathSnapshot.shared.networkGeneration },
                nextAttemptSequence: nextSequence,
                isCandidateRejectedInEpoch: isCandidateRejected,
                onDeterministicIdentityFailure: onDeterministicFailure ?? markCandidateRejected,
                onBeforeResumeAttempt: chargeResume,
                collectsInitialNativeVideoBody: collectsInitialNativeVideoBody,
                onVerifiedLegStrongETag: onVerifiedLegStrongETag,
                abortPassOnPrimaryPreResponseIfRangeFailure: abortPassOnPrimaryPreResponseIfRangeFailure,
                onVerifiedLegDelivered: onVerifiedLegDelivered,
                onSustainedVerifiedDelivery: recordSustained)
        }

        func sendPreResponseError() async {
            sample?.emit(phase: "failedBeforeResponse", fields: [:])
            let liveEpoch = NetworkPathSnapshot.shared.networkGeneration
            let allStructurallyInvalid = stateLock.withLock { state in
                scope.approvedURLs.allSatisfy { state.structurallyInvalidCandidateEpochs[$0] == liveEpoch }
            }
            if areAllApprovedURLsExpired() {
                await sendError(403, reason: "Forbidden", to: connection)
            } else if allStructurallyInvalid {
                await sendError(409, reason: "Conflict", to: connection)
            } else {
                await sendError(502, reason: "Bad Gateway", to: connection)
            }
        }

        enum StreamPassOutcome { case finished, failedBeforeResponse }
        func runStreamPass(
            primary: URL,
            fallbacks: [URL],
            responseHeader: Data,
            transport: any HLSRemoteRangeTransport,
            policy: HLSRemoteIdentityPolicy
        ) async -> StreamPassOutcome {
            do {
                // Cache intentionally omitted (cacheLimit: 0): VideoRangeCache.shared keys by URL path only.
                let result = try await HLSRemoteRangeStreamer.streamResilient(
                    range: resolved,
                    from: primary,
                    fallbackURLs: fallbacks,
                    headers: upstreamHeaders,
                    responseHeader: responseHeader,
                    sink: sink,
                    cacheLimit: 0,
                    closesConnection: true,
                    paceMeter: localPaceMeter,
                    transport: transport,
                    identityPolicy: policy,
                    onFirstChunkSent: onFirstChunkSent,
                    onStartupLegObservation: onStartupLegObservation)
                sample?.emit(phase: "completed", fields: ["rangeDeliveredBytes": Int64(result.bytesReceived),
                    "rangeResumeCount": Int64(result.resumedCount)])
                return .finished
            } catch HLSRangeStreamError.responseAlreadyStarted {
                sample?.emit(phase: "abortedAfterResponse", fields: [:])
                stateLock.withLock { $0.telemetry.streamAbortCount += 1 }
                sink.close()
                return .finished
            } catch is CancellationError {
                sample?.emit(phase: "cancelled", fields: [:])
                stateLock.withLock { $0.telemetry.streamAbortCount += 1 }
                sink.close()
                return .finished
            } catch {
                return .failedBeforeResponse
            }
        }

        var reanchorCandidateList: [URL] = []
        if !eligibleURLs.isEmpty {
            let preferredPrimary = snapshot.1.flatMap { eligibleURLs.contains($0) ? $0 : nil } ?? eligibleURLs[0]
            let isETagAnchorPrimary = activeStrongETag != nil && (
                preferredPrimary == snapshot.1 || (snapshot.1 == nil && preferredPrimary == descriptor.anchorURL)
            )
            let primaryIfRangeMismatch = OSAllocatedUnfairLock(initialState: false)
            // Keep full declared approvedURLs so a live epoch advance mid-GET can re-include
            // candidates that were only excluded in an earlier epoch.
            let fallbackURLs = scope.approvedURLs.filter { $0 != preferredPrimary }
            let handoff:MPVVideoOpenRangeHandoff?
            if let offeredHandoff,request.range?.start==0,request.range?.endInclusive==Int64.max,
               resolved.start==0,resolved.endInclusive==descriptor.totalLength-1,
               preferredPrimary.absoluteString==offeredHandoff.descriptor.anchorURL.absoluteString,
               descriptor==offeredHandoff.descriptor {handoff=offeredHandoff}
            else{offeredHandoff?.cancelUnused(reason:2);handoff=nil}
            let healthTransport = MPVRelayHealthTransport(upstream: handoff.map{$0 as any HLSRemoteRangeTransport} ?? transport.upstream) { [weak self] leg, outcome in
                self?.recordRouteHealth(leg, outcome)
            }
            let markSticky: @Sendable (URL, UInt64, UInt64, Int?) -> Void = { [weak self] verifiedURL, legEpoch, legSequence, nativeBodyMs in
                guard let self, approvedSet.contains(verifiedURL) else { return }
                let bodyScope = bodyAdmission.flatMap { admission -> PlaybackCDNRouteHealthScope? in
                    guard nativeBodyMs != nil,
                          admission.permitsDelivery(epoch:legEpoch,sequence:legSequence,handoff:handoff != nil,cancelled:Task.isCancelled) else{return nil}
                    return self.stateLock.withLock { state in
                        guard !state.isClosed, state.nativeBodyHealthAdmission==admission,
                              state.invalidCandidateEpochs[verifiedURL] != legEpoch,
                              legSequence>=state.stickySequence else{return nil}
                        state.nativeBodyHealthAdmission=nil
                        return admission.scope
                    }
                }
                healthTransport.verifiedDelivery(url:verifiedURL,epoch:legEpoch,nativeBodyScope:bodyScope,nativeBodyMilliseconds:nativeBodyMs)
                recordStickyDelivery(verifiedURL, epoch: legEpoch, sequence: legSequence)
            }
            let isCandidateRejected: @Sendable (URL, UInt64) -> Bool = { [weak self] url, legEpoch in
                guard let self else { return false }
                return self.stateLock.withLock { $0.invalidCandidateEpochs[url] == legEpoch }
            }
            let onPass1DeterministicFailure: @Sendable (URL, UInt64, String?) -> Void = { rejectedURL, legEpoch, ifRange in
                markCandidateRejected(rejectedURL, legEpoch, ifRange)
                if isETagAnchorPrimary, rejectedURL == preferredPrimary, ifRange != nil {
                    primaryIfRangeMismatch.withLock { $0 = true }
                }
            }
            let policy = makeVideoIdentityPolicy(
                expectedStrongETag: activeStrongETag,
                isCandidateRejected: isCandidateRejected,
                onDeterministicFailure: onPass1DeterministicFailure,
                abortPassOnPrimaryPreResponseIfRangeFailure: isETagAnchorPrimary,
                collectsInitialNativeVideoBody: bodyAdmission != nil && handoff == nil,
                onVerifiedLegDelivered: markSticky)
            if await runStreamPass(
                primary: preferredPrimary, fallbacks: fallbackURLs, responseHeader: headerData,
                transport: healthTransport, policy: policy) == .finished
            {
                return
            }
            // Zero bytes have been written to `connection`. If a pinned strong ETag excluded
            // approved mirrors (or the anchoring primary itself rejected its own If-Range at 0 bytes),
            // retry once without stale If-Range while preserving strict 206 + totalLength.
            if !Task.isCancelled, activeStrongETag != nil {
                let liveEpoch = NetworkPathSnapshot.shared.networkGeneration
                let skipToFullStructuralReanchor = primaryIfRangeMismatch.withLock { $0 }
                reanchorCandidateList = stateLock.withLock { state -> [URL] in
                    guard !state.isClosed else { return [] }
                    let structuralOK = scope.approvedURLs.filter {
                        state.structurallyInvalidCandidateEpochs[$0] != liveEpoch
                    }
                    guard !structuralOK.isEmpty else { return [] }
                    if skipToFullStructuralReanchor {
                        return structuralOK
                    }
                    let remainingEligible = scope.approvedURLs.filter {
                        state.invalidCandidateEpochs[$0] != liveEpoch
                    }
                    if remainingEligible.isEmpty {
                        return structuralOK
                    }
                    return structuralOK.filter { state.invalidCandidateEpochs[$0] == liveEpoch }
                }
            }
            if reanchorCandidateList.isEmpty {
                await sendPreResponseError()
                return
            }
        } else if activeStrongETag != nil {
            offeredHandoff?.cancelUnused(reason: 2)
            reanchorCandidateList = structurallyEligibleURLs
        } else {
            offeredHandoff?.cancelUnused(reason: 2)
            return await sendError(409, reason: "Conflict", to: connection)
        }

        guard let reanchorPrimary = reanchorCandidateList.first else {
            sample?.emit(phase: "failedBeforeResponse", fields: [:])
            return await sendError(409, reason: "Conflict", to: connection)
        }
        let reanchorFallbacks = Array(reanchorCandidateList.dropFirst())
        let reanchorHealthTransport = MPVRelayHealthTransport(upstream: transport.upstream) { [weak self] leg, outcome in
            self?.recordRouteHealth(leg, outcome)
        }
        // Only pre-reanchor deterministic failures (when no If-Range/expectedStrongETag was sent)
        // prove structural incompatibility (wrong totalLength, invalid Content-Range, non-206, etc.).
        // Once a re-anchored leg delivers verified bytes and adopts a new ETag, a mid-stream
        // continuation failure on an alternate mirror may again be an ETag-only mismatch.
        let didReanchorInPass = OSAllocatedUnfairLock(initialState: false)
        let isCandidateStructurallyRejected: @Sendable (URL, UInt64) -> Bool = { [weak self] url, legEpoch in
            guard let self else { return false }
            let didReanchor = didReanchorInPass.withLock { $0 }
            return self.stateLock.withLock {
                didReanchor
                    ? $0.invalidCandidateEpochs[url] == legEpoch
                    : $0.structurallyInvalidCandidateEpochs[url] == legEpoch
            }
        }
        let recordReanchoredETag: @Sendable (URL, UInt64, String?) -> Void = { [weak self] verifiedURL, legEpoch, observedStrongETag in
            guard let self, approvedSet.contains(verifiedURL) else { return }
            let isFirstVerifiedLeg = didReanchorInPass.withLock { didReanchor in
                guard !didReanchor else { return false }
                didReanchor = true
                return true
            }
            guard isFirstVerifiedLeg else { return }
            let latestEpoch = NetworkPathSnapshot.shared.networkGeneration
            self.stateLock.withLock { state in
                guard !state.isClosed, legEpoch == latestEpoch,
                      state.activeVideoStrongETag == activeStrongETag,
                      state.structurallyInvalidCandidateEpochs[verifiedURL] != legEpoch
                else { return }
                let previousETag = state.activeVideoStrongETag
                let previousInvalidCount = state.invalidCandidateEpochs.count
                state.activeVideoStrongETag = observedStrongETag
                if let observedStrongETag, let current = state.pinnedDescriptor {
                    state.pinnedDescriptor = PinnedObjectDescriptor(
                        anchorURL: current.anchorURL,
                        totalLength: current.totalLength,
                        strongETag: observedStrongETag,
                        contentType: current.contentType)
                }
                state.invalidCandidateEpochs = state.invalidCandidateEpochs.filter { url, epoch in
                    epoch != legEpoch || state.structurallyInvalidCandidateEpochs[url] == legEpoch
                }
                if previousETag != observedStrongETag || state.invalidCandidateEpochs.count != previousInvalidCount {
                    state.telemetry.etagReanchors += 1
                }
            }
        }
        let markStickyAfterReanchor: @Sendable (URL, UInt64, UInt64, Int?) -> Void = { url, epoch, sequence, _ in
            guard approvedSet.contains(url) else { return }
            reanchorHealthTransport.verifiedDelivery(url: url, epoch: epoch, nativeBodyScope: nil, nativeBodyMilliseconds: nil)
            recordStickyDelivery(url, epoch: epoch, sequence: sequence)
        }
        let reanchorPolicy = makeVideoIdentityPolicy(
            expectedStrongETag: nil,
            isCandidateRejected: isCandidateStructurallyRejected,
            onVerifiedLegStrongETag: recordReanchoredETag,
            onVerifiedLegDelivered: markStickyAfterReanchor)
        if await runStreamPass(
            primary: reanchorPrimary, fallbacks: reanchorFallbacks, responseHeader: baseHeaderData,
            transport: reanchorHealthTransport, policy: reanchorPolicy) == .failedBeforeResponse
        {
            await sendPreResponseError()
        }
    }

    /// Audio only uses the exact verified winner; all other tracks, retry
    /// budgets and native failure evidence remain owned by the old reducer.
    private func serveExperimentalAudio(request:HLSProxyRequest,rawRequest:Data,connection:NWConnection,
        id:UInt64,route:ExperimentalAudioRoute) async {
        guard !Task.isCancelled,route.permitsNewRequest() else {
            Self.emitLog(metricsID:metricsID,message:"relayAudioDiagV1 phase=denied404 accepted=\(route.lifetime.accepted ? 1:0) seekEpoch=\(route.lifetime.seekEpoch) resumes=\(route.resumes)")
            return await sendError(404,reason:"Not Found",to:connection,recordVideoTelemetry:false)
        }
        guard request.method=="GET" || request.method=="HEAD" else {
            return await sendError(405,reason:"Method Not Allowed",to:connection,recordVideoTelemetry:false)
        }
        let descriptor=route.body.descriptor
        let total=descriptor.totalLength
        guard !Self.hasInvalidRawRangeHeader(rawRequest),
              let range=Self.resolveRange(request.range,totalLength:total) else {
            return await sendError(416,reason:"Range Not Satisfiable",extraHeaders:["Content-Range":"bytes */\(total)"],
                to:connection,recordVideoTelemetry:false)
        }
        // Register only this seek's request. If native selection completed
        // since the route snapshot, use its current cold-only phase.
        let admitted=stateLock.withLock{state -> ExperimentalAudioRoute? in
            guard !state.isClosed,let current=state.audioRoute,current.id==route.id,
                  current.exposed,current.lifetime.seekEpoch==route.lifetime.seekEpoch,
                  state.activeConnections[id] != nil else{return nil}
            state.audioConnections.insert(id)
            if request.method == "GET" {
                current.progressTracker.beginGET(
                    connectionID: id,
                    seekEpoch: current.lifetime.seekEpoch,
                    requestedStartByte: range.start,
                    requestedLengthBytes: range.length)
            }
            return current
        }
        guard let route = admitted else{connection.cancel();return}
        let ownsRequest:@Sendable ()->Bool={ [weak self] in
            guard let self,route.isCurrentOwner() else{return false}
            return self.stateLock.withLock {state in
                !state.isClosed && state.audioRoute?.id==route.id
                    && state.audioRoute?.lifetime.seekEpoch==route.lifetime.seekEpoch
                    && state.audioConnections.contains(id) && state.activeConnections[id] != nil
            }
        }
        let permitsLiveRequest:@Sendable ()->Bool={ [weak self] in
            guard let self,ownsRequest() else{return false}
            let live=self.stateLock.withLock{state -> ExperimentalAudioRoute? in
                guard !state.isClosed,let current=state.audioRoute,current.id==route.id,
                      current.lifetime.seekEpoch==route.lifetime.seekEpoch else{return nil}
                return current
            }
            return live?.permitsNewRequest()==true
        }
        guard !Task.isCancelled,permitsLiveRequest() else {
            Self.emitLog(metricsID:metricsID,message:"relayAudioDiagV1 phase=deniedAfterAdmit404 accepted=\(route.lifetime.accepted ? 1:0) seekEpoch=\(route.lifetime.seekEpoch) resumes=\(route.resumes)")
            return await sendError(404,reason:"Not Found",to:connection,recordVideoTelemetry:false)
        }
        let response=HLSProxyHTTPResponseBuilder.dataResponse(contentType:"audio/mp4",request:request,
            responseLength:range.length,totalLength:request.range==nil ? nil:total,
            servedRange:request.range==nil ? nil:range,closesConnection:true)
        var header=response.headerData
        let hasStrongETag = !descriptor.strongETag.isEmpty
        if hasStrongETag, let end=header.range(of:Data("\r\n\r\n".utf8)) {
            header.insert(contentsOf:"\r\nETag: \(descriptor.strongETag)".utf8,at:end.lowerBound)
        }
        let sink=NWConnectionRangeSink(connection:connection)
        if request.method=="HEAD" {
            guard !Task.isCancelled,permitsLiveRequest() else {
                return await sendError(404,reason:"Not Found",to:connection,recordVideoTelemetry:false)
            }
            try? await sink.write(header);sink.close();return
        }
        let preAcceptedOpen = route.lifetime.mayAdmitStartupPrefix
        let isStartupPhase:@Sendable ()->Bool={ [weak self] in
            guard let self else{return false}
            return self.stateLock.withLock{state in
                !state.isClosed && state.audioRoute?.id==route.id && state.audioRoute?.lifetime.mayAdmitStartupPrefix==true
            }
        }
        let usesStartupParkedLeg = preAcceptedOpen && range.start == 0
        let dynamicStall: (@Sendable () -> TimeInterval)?
        if usesStartupParkedLeg {
            dynamicStall = { isStartupPhase() ? 0.40 : MPVStableVideoRangeRelayPolicy.remoteStallTimeoutSeconds }
        } else {
            dynamicStall = nil
        }
        let chargeAudioResume: @Sendable (UInt64) -> Bool = { [weak self] _ in
            guard let self, permitsLiveRequest() else { return false }
            return self.stateLock.withLock { state in
                guard !state.isClosed,
                      let current = state.audioRoute, current.id == route.id,
                      current.lifetime.seekEpoch == route.lifetime.seekEpoch,
                      current.lifetime.accepted && hasStrongETag,
                      current.resumes < MPVStableVideoRangeRelayPolicy.maxTotalSessionResumes else { return false }
                state.audioRoute?.resumes = current.resumes + 1
                return true
            }
        }
        let replenishAudioBudget: @Sendable (Int64) -> Void = { [weak self] bytes in
            guard let self, bytes >= 64 * 1024 else { return }
            let now = CACurrentMediaTime()
            self.stateLock.withLock { state in
                guard !state.isClosed, var current = state.audioRoute, current.id == route.id,
                      current.lifetime.seekEpoch == route.lifetime.seekEpoch,
                      current.resumes > 0,
                      now - current.lastReplenishAt >= MPVStableVideoRangeRelayPolicy.budgetReplenishCooldownSeconds
                else { return }
                current.resumes -= 1
                current.lastReplenishAt = now
                state.audioRoute = current
            }
        }
        let policy = HLSRemoteIdentityPolicy(
            expectedTotalLength: total,
            expectedStrongETag: hasStrongETag ? descriptor.strongETag : nil,
            downstreamSilentDeadlineSeconds: MPVStableVideoRangeRelayPolicy.downstreamSilentDeadlineSeconds,
            maxResumes: HLSMidStreamResumePolicy.maxMidStreamResumes,
            stableProgressResetBytes: 64 * 1024,
            stableProgressResetSeconds: MPVStableVideoRangeRelayPolicy.stableProgressResetSeconds,
            stallTimeoutSeconds: usesStartupParkedLeg ? 0.40 : MPVStableVideoRangeRelayPolicy.remoteStallTimeoutSeconds,
            dynamicStallTimeoutSeconds: dynamicStall,
            allowSingleSourceTransientResume: hasStrongETag,
            requestTimeoutSeconds: MPVStableVideoRangeRelayPolicy.transportSafetyTimeoutSeconds,
            currentNetworkGeneration: { NetworkPathSnapshot.shared.networkGeneration },
            onBeforeResumeAttempt: chargeAudioResume,
            onSustainedVerifiedDelivery: replenishAudioBudget)
        let connectionStartByte = range.start
        if connectionStartByte > 0 {
            route.body.initialLeaseClaim.markConsumed()
        }
        let requestTransport = MPVOpenAudioRequestTransport(
            lease: route.body.lease, base: transport.upstream,
            initial: preAcceptedOpen && connectionStartByte == 0, ownsRequest: ownsRequest,
            permitsNewRequest: permitsLiveRequest,
            usesInitialLease: {
                guard preAcceptedOpen, connectionStartByte == 0, isStartupPhase() else { return false }
                _ = route.body.initialLeaseClaim.tryClaim()
                return true
            },
            allowsPreAcceptedRangeSeek: true,
            allowPermittedRedirects: true)
        let seekEpoch = route.lifetime.seekEpoch
        let progressTracker = route.progressTracker
        let observingSink = ObservingAudioRangeSink(
            inner: sink,
            headerByteCount: header.count
        ) { byteCount in
            progressTracker.recordBodyChunk(connectionID: id, seekEpoch: seekEpoch, byteCount: byteCount, at: CACurrentMediaTime())
        }
        func finishProgressAndSnapshot(phase: String) -> (Bool, Int, UInt64) {
            progressTracker.finish(connectionID: id, seekEpoch: seekEpoch, phase: phase)
            return stateLock.withLock { state in
                (state.audioRoute?.lifetime.accepted == true, state.audioRoute?.resumes ?? 0, state.audioRoute?.lifetime.seekEpoch ?? 0)
            }
        }
        do {
            _=try await HLSRemoteRangeStreamer.streamResilient(range:range,from:descriptor.anchorURL,
                headers:upstreamHeaders,responseHeader:header,sink:observingSink,cacheLimit:0,transport:requestTransport,
                identityPolicy:policy,experimentalPrefix:nil)
            progressTracker.finish(connectionID: id, seekEpoch: seekEpoch, phase: "completed")
        } catch HLSRangeStreamError.responseAlreadyStarted {
            let snap = finishProgressAndSnapshot(phase: "abortedAfterResponse")
            Self.emitLog(metricsID:metricsID,message:"relayAudioDiagV1 phase=abortedAfterResponse accepted=\(snap.0 ? 1:0) seekEpoch=\(snap.2) resumes=\(snap.1)")
            sink.close()
        } catch is CancellationError {
            progressTracker.finish(connectionID: id, seekEpoch: seekEpoch, phase: "cancelled")
            sink.close()
        } catch {
            let snap = finishProgressAndSnapshot(phase: "failedBeforeResponse")
            Self.emitLog(metricsID:metricsID,message:"relayAudioDiagV1 phase=failedBeforeResponse502 accepted=\(snap.0 ? 1:0) seekEpoch=\(snap.2) resumes=\(snap.1)")
            await sendError(502,reason:"Bad Gateway",to:connection,recordVideoTelemetry:false)
        }
    }

    nonisolated static func primarySuccessBackupState(hasBackupCandidates: Bool) -> String {
        hasBackupCandidates ? "unused" : "none"
    }

    private func probeAnchor(deadlineAt: CFTimeInterval) async -> ProbeResult {
        guard !Task.isCancelled, !stateLock.withLock({ $0.isClosed }),
              let primaryURL = scope.approvedURLs.first
        else { return ProbeResult(failureCategory: "preflightEmpty") }

        if !isSpeculativeProgressiveRelay {
            let eligibleCandidates = scope.isAutomaticSelection
                ? scope.approvedURLs.filter { DASHAudioRecovery.accepts($0) }
                : [primaryURL]
            if !eligibleCandidates.isEmpty,
               MPVRelayWeakETagHintCache.shared.allApprovedHaveFreshNoStrongETag(
                   urls: eligibleCandidates,
                   networkGeneration: NetworkPathSnapshot.shared.networkGeneration)
            {
                return ProbeResult(
                    failureCategory: "deterministicIdentityCached",
                    backupState: "skippedCachedWeakETag")
            }
        }

        let primaryBudget = deadlineAt - CACurrentMediaTime()
        guard primaryBudget > 0.05 else { return ProbeResult(failureCategory: "timeout") }
        let backupURL = Self.preferredBackupURL(
            primaryURL: primaryURL,
            approvedURLs: scope.approvedURLs,
            isAutomaticSelection: scope.isAutomaticSelection)
        // Reserve backup probe + listener bind headroom when an automatic backup candidate exists
        // so a primary SYN/TLS timeout can still try the backup inside the 2.5s startup deadline.
        let primaryTimeout: TimeInterval =
            (backupURL != nil && primaryBudget > 1.2 + MPVStableVideoRangeRelayPolicy.minimumBackupProbeRemainingSeconds)
            ? min(primaryBudget, 1.35)
            : primaryBudget
        let primaryStart = CACurrentMediaTime()
        let hedgeTelemetryLock = OSAllocatedUnfairLock(initialState: HedgeTelemetry())
        let elapsedMsSincePrimaryStart: @Sendable (CFTimeInterval) -> Int = { at in
            max(0, Int(((at - primaryStart) * 1_000).rounded()))
        }
        // Only a current confirmed-demand owner can run the open-range trial.
        // A strict 0-0 probe can follow an unconfirmed trial result.
        let trialBudget=min(MPVStableVideoRangeRelayPolicy.videoOpenRangeTrialMaxBudgetSeconds,max(0,primaryTimeout-0.25))
        let trialFailure=OSAllocatedUnfairLock<(Error,Bool)?>(initialState:nil)
        let hedgeBackupFailure = OSAllocatedUnfairLock<(Error, Bool)?>(initialState: nil)
        let attemptedTrialURLsLock=OSAllocatedUnfairLock<Set<URL>>(initialState:[])
        var trialPrimaryTransport: MPVRelayHealthTransport?
        var trialWasAdmitted=false
        if var auth=experimentalVideoAuthorization,scope.isAutomaticSelection,trialBudget>0.1,
           auth.permits(primaryURL),!Task.isCancelled,
           !stateLock.withLock({$0.isClosed || $0.videoStartupHandoffState != .available}) {
            auth.canOffer={ [weak self] in
                self?.stateLock.withLock{ !$0.isClosed && $0.videoStartupHandoffState == .available } ?? false
            }
            auth.claim={ [weak self] in
                self?.stateLock.withLock{state in
                    guard !state.isClosed,state.videoStartupHandoffState == .available,state.telemetry.getCount>=1 else{return false}
                    state.videoStartupHandoffState = .claimed
                    return true
                } ?? false
            }
            auth.claimIsCurrent={ [weak self] in
                self?.stateLock.withLock{ !$0.isClosed && $0.videoStartupHandoffState == .claimed } ?? false
            }
            auth.relayAlive={ [weak self] in self?.stateLock.withLock{!$0.isClosed} ?? false }
            let ownerAuth=auth
            trialWasAdmitted=true
            let primaryProbeTransport = MPVRelayHealthTransport(upstream: transport.upstream)
            let backupProbeTransport = MPVRelayHealthTransport(upstream: transport.upstream)
            trialPrimaryTransport = primaryProbeTransport
            let trialSample=metricsID.map{MPVRelayStartupRangeSample(metricsID:$0,index:0,requestAt:primaryStart,requestSinceRelayMilliseconds:0)}
            let hedgeBackupURL: URL? = {
                guard let candidate = backupURL,
                      trialBudget > 0.25,
                      ownerAuth.permits(candidate),
                      !PlaybackEnvironment.current.shouldPreferConservativePlayback
                else { return nil }
                return candidate
            }()
            func finishTrialAtDeadline() {
                let cancelled = Task.isCancelled
                if !cancelled { trialFailure.withLock { if $0 == nil { $0 = (MPVRelayAnchorBodyProofTimeout(), false) } } }
                let terminal = cancelled ? "cancelled" : "budgetExpired"
                let elapsed = elapsedMsSincePrimaryStart(CACurrentMediaTime())
                hedgeTelemetryLock.withLock { h in
                    h.openRangePrimary.finish(at: elapsed, outcome: terminal)
                    h.openRangeBackup.finish(at: elapsed, outcome: terminal)
                    if h.backupStartedMs != nil, h.backupCancelReason == "none"
                        || (!cancelled && h.backupCancelReason == "cancelled") {
                        h.backupCancelReason = terminal
                    }
                }
                trialSample?.emit(phase: "videoOpenRangeHandoff", fields: ["decision": 8, "claimed": 0])
            }
            do {
                let trialResult = try await PendingTaskDeadline.value(within: UInt64(trialBudget * 1_000_000_000)) { () async -> (URL, MPVVideoOpenRangeHandoff, Int)? in
                    @Sendable func prepareOpenRange(
                        _ url: URL,
                        isPrimary: Bool,
                        probeTransport: MPVRelayHealthTransport,
                        failure: OSAllocatedUnfairLock<(Error, Bool)?>,
                        hedgeGate: MPVOpenRangeHedgeGate? = nil
                    ) async -> MPVVideoOpenRangeHandoff? {
                        let timing = isPrimary ? \HedgeTelemetry.openRangePrimary : \HedgeTelemetry.openRangeBackup
                        let rejection = OSAllocatedUnfairLock<String?>(initialState: nil)
                        let lease = await MPVVideoOpenRangeHandoff.prepare(
                            url: url, headers: self.upstreamHeaders, base: self.transport.upstream,
                            authorization: ownerAuth, deadlineAt: primaryStart + trialBudget,
                            probeTransport: probeTransport, approvedURLs: Set(self.scope.approvedURLs),
                            onFailure: { error, deterministic in
                                failure.withLock { $0 = (error, deterministic) }
                                guard !Task.isCancelled, ownerAuth.permits(url), ownerAuth.canOffer(),
                                      let leg = probeTransport.probeLeg(url: url, requiresDelivery: false)
                                else { return }
                                self.recordStartupProbeFailure(
                                    error, deterministic: deterministic, url: url, leg: leg,
                                    elapsedMilliseconds: hedgeTelemetryLock.withLock {
                                        elapsedMsSincePrimaryStart(CACurrentMediaTime()) - ($0[keyPath: timing].startedMs ?? 0)
                                    })
                            },
                            onDecision: { decision in
                                if isPrimary {
                                    trialSample?.emit(phase: "videoOpenRangeHandoff", fields: ["decision": decision, "claimed": decision == 1 ? 1 : 0])
                                } else if decision == 1 {
                                    trialSample?.emit(phase: "videoOpenRangeHandoff", fields: ["decision": 1, "claimed": 1, "hedgedBackup": 1])
                                }
                            },
                            onStarted: {
                                attemptedTrialURLsLock.withLock { _ = $0.insert(url) }
                                hedgeTelemetryLock.withLock {
                                    $0[keyPath: timing].host = Self.strictCDNHostLabel(for: url.host)
                                    let start = elapsedMsSincePrimaryStart(CACurrentMediaTime())
                                    $0[keyPath: timing].startedMs = start
                                    if !isPrimary { $0.backupStartedMs = start }
                                }
                            },
                            hedgeGate: hedgeGate,
                            onRejection: { reason in rejection.withLock { $0 = reason } },
                            onTiming: { observation in
                                hedgeTelemetryLock.withLock { h in
                                    let header = elapsedMsSincePrimaryStart(observation.headerValidatedAt)
                                    let body = observation.bodyVerifiedAt.map(elapsedMsSincePrimaryStart)
                                    h[keyPath: timing].headerMs = header
                                    h[keyPath: timing].bodyMs = body
                                    if isPrimary {
                                        h.primaryHeaderValidatedMs = header
                                        if let body { h.primaryBodyVerifiedMs = body }
                                    } else {
                                        h.backupHeaderValidatedMs = header
                                        if let body { h.backupBodyVerifiedMs = body }
                                    }
                                }
                            })
                        let failureCategory = failure.withLock { failure in
                            failure.map { Self.classifyProbeError($0.0, isDeterministicIdentity: $0.1).reason }
                        }
                        hedgeTelemetryLock.withLock { h in
                            h[keyPath: timing].finish(
                                at: elapsedMsSincePrimaryStart(CACurrentMediaTime()),
                                outcome: lease != nil ? "verified" : failureCategory
                                    ?? (Task.isCancelled ? "cancelled" : rejection.withLock { $0 } ?? "unconfirmed"))
                        }
                        return lease
                    }
                    guard let hedgeBackupURL else {
                        guard let lease = await prepareOpenRange(
                            primaryURL, isPrimary: true, probeTransport: primaryProbeTransport, failure: trialFailure)
                        else { return nil }
                        return (primaryURL, lease, 0)
                    }
                    let hedgeGate = MPVOpenRangeHedgeGate()
                    let hedgeDelayNanoseconds = Self.startupHedgeDelayNanoseconds(
                        primaryURL: primaryURL,
                        backupURL: hedgeBackupURL)
                    let hedgeDelayMs = Int(hedgeDelayNanoseconds / 1_000_000)
                    return await withTaskGroup(of: (URL, MPVVideoOpenRangeHandoff)?.self) { group in
                        group.addTask {
                            guard let lease = await prepareOpenRange(
                                primaryURL, isPrimary: true, probeTransport: primaryProbeTransport,
                                failure: trialFailure, hedgeGate: hedgeGate)
                            else { return nil }
                            return (primaryURL, lease)
                        }
                        group.addTask {
                            let startReason = await hedgeGate.waitForBackupWithReason {
                                if hedgeDelayNanoseconds > 0 {
                                    try await Task.sleep(nanoseconds: hedgeDelayNanoseconds)
                                }
                            }
                            guard startReason.shouldStartBackup else {
                                hedgeTelemetryLock.withLock { h in
                                    if h.backupCancelReason == "none" {
                                        h.backupCancelReason = startReason == .notStartedPrimaryProven ? "notStartedPrimaryProven" : "cancelled"
                                    }
                                }
                                return nil
                            }
                            let now = CACurrentMediaTime()
                            guard !Task.isCancelled,
                                  ownerAuth.permits(primaryURL), ownerAuth.permits(hedgeBackupURL), ownerAuth.canOffer(),
                                  now < primaryStart + trialBudget else {
                                hedgeTelemetryLock.withLock { h in
                                    if h.backupCancelReason == "none" {
                                        if Task.isCancelled { h.backupCancelReason = "cancelled" }
                                        else if now >= primaryStart + trialBudget { h.backupCancelReason = "budgetExpired" }
                                        else { h.backupCancelReason = "ownerInvalidated" }
                                    }
                                }
                                return nil
                            }
                            hedgeTelemetryLock.withLock { h in
                                h.backupTriggerReason = startReason == .hedgeDelayElapsed ? "hedgeDelay\(hedgeDelayMs)ms" : "primaryAttemptEnded"
                            }
                            guard let lease = await prepareOpenRange(
                                hedgeBackupURL, isPrimary: false, probeTransport: backupProbeTransport,
                                failure: hedgeBackupFailure)
                            else {
                                hedgeTelemetryLock.withLock { h in
                                    if h.backupCancelReason == "none" {
                                        h.backupCancelReason = Task.isCancelled ? "cancelled" : "backupFailed"
                                    }
                                }
                                return nil
                            }
                            return (hedgeBackupURL, lease)
                        }
                        var winner: (URL, MPVVideoOpenRangeHandoff)?
                        for await result in group {
                            guard let candidate = result else { continue }
                            if winner == nil {
                                winner = candidate
                                hedgeTelemetryLock.withLock { h in
                                    if candidate.0 == primaryURL {
                                        h.winnerRole = "primary"
                                        if h.backupStartedMs != nil {
                                            h.backupCancelReason = "primaryWon"
                                        } else if h.backupCancelReason == "none" {
                                            h.backupCancelReason = "notStartedPrimaryProven"
                                        }
                                    } else {
                                        h.winnerRole = "hedgedBackup"
                                        h.backupCancelReason = "none"
                                    }
                                }
                                group.cancelAll()
                            } else {
                                candidate.1.cancelUnused()
                            }
                        }
                        return winner.map { ($0.0, $0.1, hedgeDelayMs) }
                    }
                }
                if let trialResult, let (winURL, lease, resolvedHedgeDelayMs) = trialResult {
                    let published=stateLock.withLock {state ->Bool in
                        guard !state.isClosed,state.videoStartupHandoffState == .available,state.telemetry.getCount==0 else{return false}
                        return videoHandoff.withLock {pending ->Bool in
                            guard pending==nil else{return false};pending=lease;return true
                        }
                    }
                    if published,!Task.isCancelled,ownerAuth.permits(winURL),ownerAuth.canOffer() {
                        let elapsed=Int(((CACurrentMediaTime()-primaryStart)*1000).rounded())
                        var finalHedge = hedgeTelemetryLock.withLock { h -> HedgeTelemetry in
                            var copy = h
                            if copy.winnerRole == "none" {
                                copy.winnerRole = winURL == primaryURL ? "primary" : "hedgedBackup"
                            }
                            return copy
                        }
                        let winningLeg = winURL == primaryURL ? finalHedge.openRangePrimary : finalHedge.openRangeBackup
                        let healthStartupMs = max(0, (winningLeg.bodyMs ?? elapsed) - (winningLeg.startedMs ?? 0))
                        if winURL != primaryURL {
                            trialSample?.emit(phase:"videoOpenRangeHandoff",fields:["decision":0,"claimed":0,"hedgedBackup":1])
                            let primaryStarted = finalHedge.openRangePrimary.startedMs != nil
                            let primaryElapsedMs = Double(max(0, elapsed - (finalHedge.openRangePrimary.startedMs ?? 0)))
                            let liveScope = PlaybackCDNRouteHealthScope.current()
                            if (!isSpeculativeProgressiveRelay || speculativeProgressiveLease?.isPromoted == true),
                               !liveScope.isUnknown,
                               NetworkPathSnapshot.shared.networkUnavailable != true,
                               PlaybackCDNStartupEvidencePolicy.shouldRecordHedgeCancellation(
                                started: primaryStarted,
                                cancelled: true,
                                cancelledByHedge: true,
                                isStartupCritical: true,
                                elapsedMilliseconds: primaryElapsedMs,
                                hedgeDelayMilliseconds: Double(resolvedHedgeDelayMs)
                               )
                            {
                                let censoredSlowMs = max(Int(primaryElapsedMs.rounded()), 260)
                                PlaybackCDNRouteHealthStore.shared.record(
                                    url: primaryURL, scope: liveScope,
                                    succeeded: true, isStartup: true, slowStartup: true,
                                    startupMilliseconds: censoredSlowMs)
                                MPVSlowStartupHostAvoidance.shared.recordHedgeLoss(host: primaryURL.host, scope: liveScope)
                                finalHedge.hedgeLoserRecorded = true
                                hedgeTelemetryLock.withLock { $0.hedgeLoserRecorded = true }
                            }
                        }
                        let winningTransport = winURL == primaryURL ? primaryProbeTransport : backupProbeTransport
                        if let leg = winningTransport.probeLeg(url: winURL, requiresDelivery: false) {
                            recordRouteHealth(leg, .delivered, isStartup: true, startupMilliseconds: healthStartupMs)
                        }
                        recordCandidateEvidence(url:winURL,disposition:.confirmedPlayable,reason:"openRangeFirstBytes",statusCode:206,elapsedMilliseconds:healthStartupMs)
                        return ProbeResult(descriptor:lease.descriptor,failureCategory:"none",
                            backupState:winURL == primaryURL ? Self.primarySuccessBackupState(hasBackupCandidates:backupURL != nil) : "hedgedWinner",
                            hedgeTelemetry:finalHedge)
                    }
                    discardVideoStartupHandoff();lease.cancelUnused()
                } else if case nil = trialResult {
                    finishTrialAtDeadline()
                } else {
                    let denied=trialFailure.withLock{$0 != nil}
                    trialSample?.emit(phase:"videoOpenRangeHandoff",fields:["decision":denied ? 7:6,"claimed":0])
                }
            } catch {
                finishTrialAtDeadline()
            }
        }
        let baselineProbeStart=CACurrentMediaTime()
        let remainingPrimary=experimentalVideoAuthorization==nil ? primaryTimeout:primaryStart+primaryTimeout-baselineProbeStart
        guard !Task.isCancelled,!stateLock.withLock({$0.isClosed}) else{return ProbeResult(failureCategory:"cancelled",hedgeTelemetry:hedgeTelemetryLock.withLock{$0})}
        // A trial can complete just as its account/network/manifest owner
        // retires. Do not rank or score that result, nor re-probe its expired
        // declaration under the obsolete startup owner.
        if trialWasAdmitted,experimentalVideoAuthorization?.permits(primaryURL) != true {
            discardVideoStartupHandoff()
            return ProbeResult(failureCategory:"cancelled",hedgeTelemetry:hedgeTelemetryLock.withLock{$0})
        }
        func currentTrialOwner()->Bool {
            !Task.isCancelled && experimentalVideoAuthorization?.permits(primaryURL)==true &&
                stateLock.withLock{!$0.isClosed && $0.videoStartupHandoffState == .available}
        }
        let exactTrialFailure=currentTrialOwner() ? trialFailure.withLock{$0}:nil
        let primaryOutcome:SingleProbeOutcome
        if let failure=exactTrialFailure {primaryOutcome = .failure(error:failure.0,isDeterministicIdentity:failure.1,headerValidatedAt:nil)}
        else {
            guard remainingPrimary>0.05 else{return ProbeResult(failureCategory:"timeout",hedgeTelemetry:hedgeTelemetryLock.withLock{$0})}
            primaryOutcome = await probeSingle(url: primaryURL, timeoutSeconds: remainingPrimary)
            hedgeTelemetryLock.withLock {
                $0.strictPrimary = Self.startupTiming(
                    url: primaryURL, startedAt: baselineProbeStart, outcome: primaryOutcome,
                    elapsed: elapsedMsSincePrimaryStart)
            }
        }
        let primaryElapsedMs = Int(((CACurrentMediaTime() - (exactTrialFailure==nil ? baselineProbeStart:primaryStart)) * 1_000).rounded())
        switch primaryOutcome {
        case .success(let descriptor, let headerAt, let bodyAt):
            recordCandidateEvidence(url: primaryURL, disposition: .confirmedPlayable, reason: "ok", statusCode: 206, elapsedMilliseconds: primaryElapsedMs)
            let elapsedMs = primaryElapsedMs
            if let leg = transport.probeLeg(url: primaryURL, requiresDelivery: true) {
                recordRouteHealth(leg, .delivered, isStartup: true, startupMilliseconds: elapsedMs)
            }
            let finalHedge = hedgeTelemetryLock.withLock { h -> HedgeTelemetry in
                var copy = h
                copy.primaryHeaderValidatedMs = elapsedMsSincePrimaryStart(headerAt)
                copy.primaryBodyVerifiedMs = elapsedMsSincePrimaryStart(bodyAt)
                copy.winnerRole = "primary"
                return copy
            }
            return ProbeResult(
                descriptor: descriptor,
                rejectedPrimaryURL: nil,
                failureCategory: "none",
                backupState: Self.primarySuccessBackupState(hasBackupCandidates: backupURL != nil),
                hedgeTelemetry: finalHedge)
        case .failure(let error, let isDeterministicIdentity, let headerAt):
            if let headerAt {
                hedgeTelemetryLock.withLock { $0.primaryHeaderValidatedMs = elapsedMsSincePrimaryStart(headerAt) }
            }
            // The earlier normal 0-0 baseline retains its own evidence policy.
            // A trial failure is consumed only by its still-current startup.
            guard exactTrialFailure==nil || currentTrialOwner() else{return ProbeResult(failureCategory:"cancelled",hedgeTelemetry:hedgeTelemetryLock.withLock{$0})}
            let primaryClass = Self.classifyProbeError(error, isDeterministicIdentity: isDeterministicIdentity)
            let primaryCategory = isDeterministicIdentity ? primaryClass.reason : Self.fallbackReasonCategory(for: error)
            let primaryStatusCode = primaryClass.statusCode
            let primaryURLErrorCode = Self.redactedURLErrorCode(for: error)
            let primaryLeg = (exactTrialFailure != nil ? trialPrimaryTransport : nil)?.probeLeg(url: primaryURL, requiresDelivery: false)
                ?? transport.probeLeg(url: primaryURL, requiresDelivery: false)
            if exactTrialFailure == nil {
                recordStartupProbeFailure(error, deterministic: isDeterministicIdentity, url: primaryURL,
                    leg: primaryLeg, elapsedMilliseconds: primaryElapsedMs)
            }
            // Only retain an exact attempt-local rejection. A denied redirect cannot
            // become a valid range leg by retrying it after the backup stalls.
            // Never remember a soft probe miss, or borrow the backup's network epoch.
            guard exactTrialFailure==nil || currentTrialOwner() else{return ProbeResult(failureCategory:"cancelled",hedgeTelemetry:hedgeTelemetryLock.withLock{$0})}
            let rejectedPrimaryEpoch = isDeterministicIdentity || error is MPVRelayAnchorEmptyBodyEOF
                || error is HLSRemoteDisallowedRedirectError ? primaryLeg?.scope.networkGeneration : nil
            let isClosed = stateLock.withLock { $0.isClosed }
            let remaining = deadlineAt - CACurrentMediaTime()
            let attemptedInTrial = attemptedTrialURLsLock.withLock { $0 }
            let hedgedBackupAlreadyAttempted = backupURL.map { attemptedInTrial.contains($0) } == true
            let hedgeFailure = hedgeBackupFailure.withLock { $0 }
            // After two open-range legs, keep any last strict probe within one short round.
            let cappedRetry = hedgedBackupAlreadyAttempted && (isDeterministicIdentity || hedgeFailure?.1 == true)
            let sequentialBudget = cappedRetry
                ? min(remaining, MPVStableVideoRangeRelayPolicy.videoOpenRangeTrialMaxBudgetSeconds)
                : remaining
            let sequentialBackupURL = Self.nextSequentialBackupURL(
                primaryURL: primaryURL,
                approvedURLs: scope.approvedURLs,
                attemptedURLs: attemptedInTrial,
                isAutomaticSelection: scope.isAutomaticSelection)
            guard scope.isAutomaticSelection,
                  !Task.isCancelled,
                  !isClosed,
                  sequentialBudget >= MPVStableVideoRangeRelayPolicy.minimumBackupProbeRemainingSeconds,
                  Self.canProbeBackupAfterPrimaryFailure(
                      error: error, isCancelled: Task.isCancelled || isClosed, remainingBudget: sequentialBudget),
                  !Self.blocksSequentialRetry(afterHedgeFailure: hedgeFailure),
                  let sequentialBackupURL,
                  !Self.shouldSkipSameFamilyDeterministicIdentityBackup(
                      primaryURL: primaryURL,
                      primaryError: error,
                      primaryDeterministic: isDeterministicIdentity,
                      backupURL: backupURL,
                      hedgeFailure: hedgeFailure,
                      candidateURL: sequentialBackupURL),
                  !trialWasAdmitted || currentTrialOwner()
            else {
                let skippedSameFamilyWeakETag = sequentialBackupURL.map {
                    Self.shouldSkipSameFamilyDeterministicIdentityBackup(
                        primaryURL: primaryURL,
                        primaryError: error,
                        primaryDeterministic: isDeterministicIdentity,
                        backupURL: backupURL,
                        hedgeFailure: hedgeFailure,
                        candidateURL: $0)
                } == true
                return ProbeResult(
                    failureCategory: primaryCategory,
                    backupState: hedgedBackupAlreadyAttempted ? "fail" : "none",
                    primaryStatusCode: primaryStatusCode,
                    primaryURLErrorCode: primaryURLErrorCode,
                    backupHost: hedgedBackupAlreadyAttempted ? Self.strictCDNHostLabel(for: backupURL?.host) : nil,
                    backupReason: skippedSameFamilyWeakETag
                        ? "sameFamilyDeterministicIdentitySkipped"
                        : (hedgedBackupAlreadyAttempted ? "hedgedTrialFailed" : nil),
                    hedgeTelemetry: hedgeTelemetryLock.withLock { $0 })
            }

            let backupHostLabel = Self.strictCDNHostLabel(for: sequentialBackupURL.host)
            let backupStart = CACurrentMediaTime()
            hedgeTelemetryLock.withLock { h in
                // Preserve real hedged trial telemetry; only tag sequential trigger when no hedged backup ran.
                if h.backupStartedMs == nil {
                    h.backupTriggerReason = "sequentialAfterPrimaryFailure"
                    h.backupStartedMs = elapsedMsSincePrimaryStart(backupStart)
                }
            }
            let backupOutcome: SingleProbeOutcome
            if cappedRetry {
                let result = try? await PendingTaskDeadline.value(within: UInt64(sequentialBudget * 1_000_000_000)) {
                    await self.probeSingle(url: sequentialBackupURL, timeoutSeconds: sequentialBudget)
                }
                backupOutcome = result ?? .failure(error: MPVRelayAnchorBodyProofTimeout(),
                    isDeterministicIdentity: false, headerValidatedAt: nil)
            } else {
                backupOutcome = await probeSingle(url: sequentialBackupURL, timeoutSeconds: sequentialBudget)
            }
            hedgeTelemetryLock.withLock {
                $0.sequentialBackup = Self.startupTiming(
                    url: sequentialBackupURL, startedAt: backupStart, outcome: backupOutcome,
                    elapsed: elapsedMsSincePrimaryStart)
            }
            guard !Task.isCancelled, !trialWasAdmitted || currentTrialOwner() else {
                return ProbeResult(failureCategory: "cancelled", hedgeTelemetry: hedgeTelemetryLock.withLock { $0 })
            }
            let backupElapsedMs = Int(((CACurrentMediaTime() - backupStart) * 1_000).rounded())
            guard case .success(let backupDescriptor, let backupHeaderAt, let backupBodyAt) = backupOutcome else {
                var backupReason: String?
                var backupStatusCode: Int?
                var backupURLErrorCode: Int?
                if case .failure(let backupError, let backupDeterministic, let backupHeaderAt) = backupOutcome {
                    if let backupHeaderAt, !hedgedBackupAlreadyAttempted {
                        hedgeTelemetryLock.withLock { $0.backupHeaderValidatedMs = elapsedMsSincePrimaryStart(backupHeaderAt) }
                    }
                    let backupClass = Self.classifyProbeError(backupError, isDeterministicIdentity: backupDeterministic)
                    backupReason = backupClass.reason
                    backupStatusCode = backupClass.statusCode
                    backupURLErrorCode = Self.redactedURLErrorCode(for: backupError)
                    recordStartupProbeFailure(backupError, deterministic: backupDeterministic, url: sequentialBackupURL,
                        leg: transport.probeLeg(url: sequentialBackupURL, requiresDelivery: false),
                        elapsedMilliseconds: backupElapsedMs,
                        recordsRouteHealth: !cappedRetry || backupClass.disposition != .timedOut)
                }
                let finalHedge = hedgeTelemetryLock.withLock { h -> HedgeTelemetry in
                    var copy = h
                    if copy.backupCancelReason == "none" {
                        copy.backupCancelReason = "backupFailed"
                    }
                    return copy
                }
                return ProbeResult(
                    failureCategory: primaryCategory,
                    backupState: "fail",
                    primaryStatusCode: primaryStatusCode,
                    primaryURLErrorCode: primaryURLErrorCode,
                    backupHost: backupHostLabel,
                    backupReason: backupReason,
                    backupStatusCode: backupStatusCode,
                    backupURLErrorCode: backupURLErrorCode,
                    hedgeTelemetry: finalHedge)
            }
            recordCandidateEvidence(url: sequentialBackupURL, disposition: .confirmedPlayable, reason: "ok", statusCode: 206, elapsedMilliseconds: backupElapsedMs)
            if let leg = transport.probeLeg(url: sequentialBackupURL, requiresDelivery: true) {
                recordRouteHealth(leg, .delivered, isStartup: true, startupMilliseconds: backupElapsedMs)
            }
            let finalHedge = hedgeTelemetryLock.withLock { h -> HedgeTelemetry in
                var copy = h
                if !hedgedBackupAlreadyAttempted {
                    copy.backupHeaderValidatedMs = elapsedMsSincePrimaryStart(backupHeaderAt)
                    copy.backupBodyVerifiedMs = elapsedMsSincePrimaryStart(backupBodyAt)
                }
                copy.winnerRole = "sequentialBackup"
                copy.backupCancelReason = "none"
                return copy
            }
            return ProbeResult(
                descriptor: backupDescriptor,
                rejectedPrimaryURL: rejectedPrimaryEpoch != nil ? primaryURL : nil,
                rejectedPrimaryEpoch: rejectedPrimaryEpoch,
                failureCategory: "none",
                backupState: "ok",
                primaryStatusCode: primaryStatusCode,
                primaryURLErrorCode: primaryURLErrorCode,
                backupHost: backupHostLabel,
                backupReason: "ok",
                backupStatusCode: 206,
                hedgeTelemetry: finalHedge)
        }
    }

    private static func startupHTTPFailure(for error: Error) -> HLSBridgeRemoteFailure? {
        if let failure = error as? HLSBridgeRemoteFailure { return failure }
        guard let status = (error as? HLSRemoteDeterministicIdentityError)?.underlying.statusCode,
              (400...599).contains(status) else { return nil }
        return .httpStatus(status, url: nil, range: nil)
    }

    private static func blocksSequentialRetry(afterHedgeFailure failure: (Error, Bool)?) -> Bool {
        guard let (error, deterministic) = failure else { return false }
        return classifyProbeError(error, isDeterministicIdentity: deterministic).disposition == .confirmedUnplayable
            && !canProbeBackupAfterPrimaryFailure(error: error, isCancelled: false)
    }

    nonisolated static func isHTTP206DeterministicIdentity(_ error: Error) -> Bool {
        (error as? HLSRemoteDeterministicIdentityError)?.underlying.statusCode == 206
    }

    nonisolated static func shouldSkipSameFamilyDeterministicIdentityBackup(
        primaryURL: URL,
        primaryError: Error,
        primaryDeterministic: Bool,
        backupURL: URL?,
        hedgeFailure: (Error, Bool)?,
        candidateURL: URL
    ) -> Bool {
        guard let backupURL,
              let (hedgeError, hedgeDeterministic) = hedgeFailure
        else { return false }
        let primary206WeakETag = primaryDeterministic && isHTTP206DeterministicIdentity(primaryError)
        let hedge206WeakETag = hedgeDeterministic && isHTTP206DeterministicIdentity(hedgeError)
        let primaryTimedOut = primaryError is MPVRelayAnchorBodyProofTimeout
            || classifyProbeError(primaryError, isDeterministicIdentity: primaryDeterministic).disposition == .timedOut
        let hedgeTimedOut = hedgeError is MPVRelayAnchorBodyProofTimeout
            || classifyProbeError(hedgeError, isDeterministicIdentity: hedgeDeterministic).disposition == .timedOut
        guard (primary206WeakETag && hedge206WeakETag)
            || (primaryTimedOut && hedge206WeakETag)
            || (primary206WeakETag && hedgeTimedOut)
        else { return false }
        let primaryFamily = CDNVendorFamily.classify(host: primaryURL.host)
        guard primaryFamily != .other else { return false }
        return CDNVendorFamily.classify(host: backupURL.host) == primaryFamily
            && CDNVendorFamily.classify(host: candidateURL.host) == primaryFamily
    }

    private static func startupTiming(
        url: URL, startedAt: CFTimeInterval, outcome: SingleProbeOutcome, elapsed: (CFTimeInterval) -> Int
    ) -> StartupLegTiming {
        var timing = StartupLegTiming(host: strictCDNHostLabel(for: url.host),
            startedMs: elapsed(startedAt), endedMs: elapsed(CACurrentMediaTime()))
        switch outcome {
        case let .success(_, header, body):
            timing.headerMs = elapsed(header)
            timing.bodyMs = elapsed(body)
            timing.outcome = "verified"
        case let .failure(error, deterministic, header):
            timing.headerMs = header.map(elapsed)
            timing.outcome = classifyProbeError(error, isDeterministicIdentity: deterministic).reason
        }
        return timing
    }

    private func recordStartupProbeFailure(
        _ error: Error, deterministic: Bool, url: URL, leg: MPVRelayHealthLeg?,
        elapsedMilliseconds: Int, recordsRouteHealth: Bool = true
    ) {
        guard !Task.isCancelled, !stateLock.withLock({ $0.isClosed }) else { return }
        if let leg, leg.scope.networkGeneration != NetworkPathSnapshot.shared.networkGeneration { return }
        let classification = Self.classifyProbeError(error, isDeterministicIdentity: deterministic)
        recordCandidateEvidence(
            url: url, disposition: classification.disposition, reason: classification.reason,
            statusCode: classification.statusCode, error: error, elapsedMilliseconds: elapsedMilliseconds)
        if deterministic {
            stateLock.withLock { state in
                state.telemetry.validatorRejects += 1
                if let leg { state.invalidCandidateEpochs[url] = leg.scope.networkGeneration }
            }
            if !isSpeculativeProgressiveRelay, Self.isHTTP206DeterministicIdentity(error) {
                let generation = leg?.scope.networkGeneration ?? NetworkPathSnapshot.shared.networkGeneration
                MPVRelayWeakETagHintCache.shared.recordHTTP206NoStrongETag(url: url, networkGeneration: generation)
            }
        } else if recordsRouteHealth, let leg {
            recordRouteHealth(leg, .upstreamError(error), isStartup: true)
        }
    }

    private func probeSingle(url: URL, timeoutSeconds: TimeInterval) async -> SingleProbeOutcome {
        let clampedTimeout = max(0.05, timeoutSeconds)
        let probeDeadlineAt = CACurrentMediaTime() + clampedTimeout
        let probeRange = HTTPByteRange(start: 0, endInclusive: 0)
        let req = HLSRemoteRangeStreamer.makeRangeRequest(
            url: url, range: probeRange, headers: upstreamHeaders, forceIdentityEncoding: true,
            requestTimeoutInterval: clampedTimeout)
        let leg = transport.start(request: req)
        var shouldCancelLeg = true
        defer { if shouldCancelLeg { leg.cancel() } }
        var headerValidatedAt: CFTimeInterval?
        do {
            let response = try await withTaskCancellationHandler {
                try await leg.response()
            } onCancel: {
                leg.cancel()
            }
            try Task.checkCancellation()
            if let http = response as? HTTPURLResponse,
               Self.isDisallowedRedirectResponse(http, requestURL: url)
            {
                let target=http.value(forHTTPHeaderField:"Location").flatMap { URL(string:$0.trimmingCharacters(in:.whitespacesAndNewlines),relativeTo:http.url ?? url)?.absoluteURL }
                return .failure(
                    error: HLSRemoteDisallowedRedirectError(statusCode: http.statusCode,
                        targetHostLabel: SharedAudioProbeTransportTrace.redirectPublicFamily(target?.host),
                        excludedByMCDNPolicy:target.map { !SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0) } == true,
                        redirectDiagnostics:SharedAudioProbeTransportTrace.strictRelayRedirectFields(original:url,approved:Set(scope.approvedURLs),response:http)),
                    isDeterministicIdentity: false, headerValidatedAt: nil)
            }
            let validated = try HLSRemoteObjectIdentityValidator.validateStrict(
                response, requestedRange: probeRange, expectedTotalLength: nil,
                expectedStrongETag: nil, requireStrongETag: true, requireStrict206: true)
            guard let strongETag = validated.strongETag, let total = validated.totalLength, total > 0 else {
                return .failure(
                    error: HLSRemoteDeterministicIdentityError(
                        underlying: .invalidRangeResponse(statusCode: validated.statusCode, url: response.url ?? url, range: probeRange)),
                    isDeterministicIdentity: true, headerValidatedAt: nil)
            }
            let validatedAt = CACurrentMediaTime()
            headerValidatedAt = validatedAt
            // Drain the 1-byte `bytes=0-0` body to clean EOF so CFNetwork returns the
            // keep-alive socket / HTTP/2 stream to the shared pool instead of tearing it down
            // via unread-body cancellation (TCP RST / HTTP/2 RST_STREAM).
            switch try await MPVRelayAnchorBodyVerifier.verify(leg.chunks, deadlineAt: probeDeadlineAt) {
            case .exactByteEOF:
                // Only a clean one-byte EOF allows recycling the connection.
                shouldCancelLeg = false
            case .emptyEOF:
                // A clean EOF with no bytes contradicts the strict 206 range.
                // Never retry this exact empty URL blindly in automatic mode.
                return .failure(error: MPVRelayAnchorEmptyBodyEOF(), isDeterministicIdentity: false, headerValidatedAt: validatedAt)
            case .invalidLength:
                // Extra bytes contradict the strict
                // Content-Range. Reject this anchor, not its whole host.
                return .failure(
                    error: HLSRemoteDeterministicIdentityError(
                        underlying: .invalidRangeResponse(statusCode: validated.statusCode, url: response.url ?? url, range: probeRange)),
                    isDeterministicIdentity: true, headerValidatedAt: validatedAt)
            case .timedOut:
                // A missing/late body is unconfirmed, not proof of a bad signed
                // object. Preserve the existing soft timeout + backup budget.
                return .failure(error: MPVRelayAnchorBodyProofTimeout(), isDeterministicIdentity: false, headerValidatedAt: validatedAt)
            }
            let bodyVerifiedAt = CACurrentMediaTime()
            return .success(
                PinnedObjectDescriptor(
                    anchorURL: url, totalLength: total, strongETag: strongETag, contentType: validated.contentType),
                headerValidatedAt: validatedAt,
                bodyVerifiedAt: bodyVerifiedAt)
        } catch let deterministic as HLSRemoteDeterministicIdentityError {
            return .failure(error: deterministic, isDeterministicIdentity: true, headerValidatedAt: headerValidatedAt)
        } catch {
            return .failure(error: error, isDeterministicIdentity: false, headerValidatedAt: headerValidatedAt)
        }
    }

    /// Choose an independent backup from the exact server declarations.
    static func preferredBackupURL(
        primaryURL: URL,
        approvedURLs: [URL],
        isAutomaticSelection: Bool,
        accepts: (URL) -> Bool = { DASHAudioRecovery.accepts($0) }
    ) -> URL? {
        nextSequentialBackupURL(
            primaryURL: primaryURL, approvedURLs: approvedURLs, attemptedURLs: [],
            isAutomaticSelection: isAutomaticSelection, accepts: accepts)
    }

    /// Read-only CDN vendor family classification for backup/hedge diversity (never rewrites URLs).
    enum CDNVendorFamily: String, Hashable, Sendable {
        case ali, cos, hw, bd, estgoss, regional, other

        static func classify(host rawHost: String?) -> CDNVendorFamily {
            guard let host = rawHost?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !host.isEmpty else { return .other }
            if host.hasPrefix("cn-") || host.hasPrefix("ec-") { return .regional }
            if host.contains("estgoss") { return .estgoss }
            if host.contains("mirrorali") { return .ali }
            if host.contains("mirrorcos") || host.contains("estgcos") || host.contains("tf-all-tx") { return .cos }
            if host.contains("mirrorhw") || host.contains("estghw") || host.contains("mirror08") || host.contains("tf-all-hw") { return .hw }
            if host.contains("mirrorbd") { return .bd }
            return .other
        }
    }

    /// Skip attempted URLs and prefer untried cross-vendor healthy hosts on the current path.
    static func nextSequentialBackupURL(
        primaryURL: URL,
        approvedURLs: [URL],
        attemptedURLs: Set<URL>,
        isAutomaticSelection: Bool,
        healthByHost: [String: PlaybackCDNRouteHealthSummary]? = nil,
        accepts: (URL) -> Bool = { DASHAudioRecovery.accepts($0) }
    ) -> URL? {
        guard isAutomaticSelection else { return nil }
        let candidates = approvedURLs.filter {
            $0 != primaryURL && !attemptedURLs.contains($0) && accepts($0)
        }
        guard candidates.count > 1 else { return candidates.first }
        let primaryHost = primaryURL.host?.lowercased()
        let primaryFamily = CDNVendorFamily.classify(host: primaryHost)
        let attemptedHosts = Set(attemptedURLs.compactMap { $0.host?.lowercased() })
        let health = healthByHost ?? PlaybackCDNRouteHealthStore.shared.currentRangeHealth(
            hosts: Set(candidates.compactMap { $0.host?.lowercased() }))
        let slowAvoidedHosts = healthByHost == nil ? MPVSlowStartupHostAvoidance.shared.avoidedHosts() : []

        func rank(_ url: URL) -> (Int, Int, Int) {
            let host = url.host?.lowercased() ?? ""
            let family = CDNVendorFamily.classify(host: host)
            let summary = health[host]
            let isDifferentVendor = family != primaryFamily
            let tier: Int
            if host == primaryHost { tier = 6 }
            else if attemptedHosts.contains(host) { tier = 5 }
            else if summary?.isDegraded == true || slowAvoidedHosts.contains(host) { tier = 4 }
            else if summary?.hasHealthyRangeEvidence == true {
                tier = isDifferentVendor ? 0 : 1
            } else {
                tier = isDifferentVendor ? 2 : 3
            }
            return (tier, summary?.effectiveStartupMilliseconds ?? Int.max,
                    summary?.medianRecentNativeRangeBodyMilliseconds ?? Int.max)
        }
        return candidates.min { rank($0) < rank($1) }
    }

    /// Tiered video startup hedge delay:
    /// - Fast stable primary (<130ms, >=2 samples): 130ms
    /// - Moderate (130-179ms) or single-sample primary: 80ms
    /// - Cold (0 samples) or medium (180-249ms) cross-vendor backup: 40ms (same-vendor distinct host: 80ms)
    /// - Slow (>=250ms), degraded, or slow-avoided primary with distinct host backup: 0ms
    static func startupHedgeDelayNanoseconds(
        primaryURL: URL,
        backupURL: URL,
        scope: PlaybackCDNRouteHealthScope = .current(),
        healthSummary: ((String, PlaybackCDNRouteHealthScope) -> PlaybackCDNRouteHealthSummary)? = nil
    ) -> UInt64 {
        let primaryHost = primaryURL.host?.lowercased()
        let backupHost = backupURL.host?.lowercased()
        guard let primaryHost, let backupHost, primaryURL != backupURL else {
            return MPVStableVideoRangeRelayPolicy.fastStablePrimaryHedgeDelayNanoseconds
        }
        let summary = healthSummary?(primaryHost, scope)
            ?? PlaybackCDNRouteHealthStore.shared.summary(host: primaryHost, scope: scope)
        let effectiveMs = summary.effectiveStartupMilliseconds
        let isSlowAvoided = healthSummary == nil
            && MPVSlowStartupHostAvoidance.shared.isAvoided(host: primaryHost, scope: scope)
        let isDistinctHost = backupHost != primaryHost
        let isDifferentVendor = CDNVendorFamily.classify(host: primaryHost) != CDNVendorFamily.classify(host: backupHost)

        let isTier3SlowOrDegraded = summary.isDegraded
            || isSlowAvoided
            || (effectiveMs.map { $0 >= MPVStableVideoRangeRelayPolicy.slowPrimaryHedgeThresholdMilliseconds } ?? false)
        if isTier3SlowOrDegraded && isDistinctHost {
            return MPVStableVideoRangeRelayPolicy.immediateSlowPrimaryHedgeDelayNanoseconds
        }
        let isColdOrMedium = summary.trustedSamples == 0
            || (effectiveMs.map { $0 >= 180 } ?? false)
        if isColdOrMedium {
            if isDifferentVendor {
                return MPVStableVideoRangeRelayPolicy.coldOrMediumCrossVendorHedgeDelayNanoseconds
            }
            if isDistinctHost {
                return MPVStableVideoRangeRelayPolicy.moderatePrimaryHedgeDelayNanoseconds
            }
            return MPVStableVideoRangeRelayPolicy.fastStablePrimaryHedgeDelayNanoseconds
        }
        if summary.trustedSamples >= 2, (effectiveMs ?? 999) < 130, summary.recentFailures == 0 {
            return MPVStableVideoRangeRelayPolicy.fastStablePrimaryHedgeDelayNanoseconds
        }
        return MPVStableVideoRangeRelayPolicy.moderatePrimaryHedgeDelayNanoseconds
    }

    static func canProbeBackupAfterPrimaryFailure(
        error: Error,
        isCancelled: Bool,
        remainingBudget: TimeInterval = MPVStableVideoRangeRelayPolicy.minimumBackupProbeRemainingSeconds
    ) -> Bool {
        if isCancelled || error is CancellationError { return false }
        if error is MPVRelayAnchorBodyProofTimeout || error is MPVRelayAnchorEmptyBodyEOF {
            return remainingBudget >= MPVStableVideoRangeRelayPolicy.minimumBackupProbeRemainingSeconds
        }
        if error is HLSRemoteDisallowedRedirectError { return true }
        if let failure = startupHTTPFailure(for: error) {
            if let code = failure.statusCode, [401, 403, 407, 429].contains(code) {
                return false
            }
            switch failure.category {
            case .rangeUnsupported, .invalidResponse, .serverUnavailable:
                return true
            case .timeout:
                return remainingBudget >= MPVStableVideoRangeRelayPolicy.minimumBackupProbeRemainingSeconds
            default:
                return false
            }
        }
        if error is HLSRemoteDeterministicIdentityError { return true }
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain else { return false }
        guard let code = URLError.Code(rawValue: ns.code) as URLError.Code? else { return false }
        switch code {
        case .timedOut:
            return remainingBudget >= MPVStableVideoRangeRelayPolicy.minimumBackupProbeRemainingSeconds
        case .cancelled,
             .secureConnectionFailed,
             .serverCertificateHasBadDate,
             .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid,
             .clientCertificateRejected,
             .clientCertificateRequired:
            return false
        case .cannotFindHost,
             .cannotConnectToHost,
             .networkConnectionLost,
             .dnsLookupFailed,
             .notConnectedToInternet,
             .resourceUnavailable,
             .dataNotAllowed,
             .internationalRoamingOff,
             .badServerResponse,
             .cannotLoadFromNetwork,
             .unsupportedURL:
            return true
        default:
            return false
        }
    }

    /// Resolves `HTTPByteRange` strictly against `totalLength`, returning `nil` (416) instead of clamping out-of-bounds starts.
    static func resolveRange(_ range: HTTPByteRange?, totalLength: Int64) -> HTTPByteRange? {
        guard totalLength > 0 else { return nil }
        guard let range else { return HTTPByteRange(start: 0, endInclusive: totalLength - 1) }
        if range.start < 0 && range.endInclusive == -1 {
            let suffix = min(-range.start, totalLength)
            return suffix > 0 ? HTTPByteRange(start: totalLength - suffix, endInclusive: totalLength - 1) : nil
        }
        guard range.start >= 0, range.start < totalLength, range.endInclusive >= range.start else { return nil }
        return HTTPByteRange(start: range.start, endInclusive: min(range.endInclusive, totalLength - 1))
    }

    private static func hasInvalidRawRangeHeader(_ rawRequest: Data) -> Bool {
        guard let text = String(data: rawRequest, encoding: .utf8) else { return true }
        var rangeValues: [String] = []
        let lines = text.split(whereSeparator: { $0 == "\r\n" || $0 == "\n" || $0 == "\r" })
        for line in lines.dropFirst() {
            guard !line.isEmpty, let colon = line.firstIndex(of: ":") else { continue }
            if line[..<colon].trimmingCharacters(in: .whitespaces).lowercased() == "range" {
                rangeValues.append(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
            }
        }
        guard !rangeValues.isEmpty else { return false }
        guard rangeValues.count == 1 else { return true }
        let value = rangeValues[0]
        guard value.utf8.count > 6, value.prefix(6).lowercased() == "bytes=" else { return true }
        let spec = String(value.dropFirst(6))
        guard !spec.isEmpty, !spec.contains(","), !spec.contains("+"),
              spec.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D })
        else { return true }
        return HTTPByteRange(httpHeaderValue: value) == nil
    }

    private func sendError(
        _ statusCode: Int, reason: String, extraHeaders: [String: String] = [:], to connection: NWConnection,
        recordVideoTelemetry:Bool=true
    ) async {
        if recordVideoTelemetry {stateLock.withLock { $0.telemetry.httpErrorCount += 1 }}
        let built = HLSProxyHTTPResponseBuilder.errorResponse(statusCode: statusCode, reason: reason)
        var headerData = built.response.headerData
        if !extraHeaders.isEmpty, let end = headerData.range(of: Data("\r\n\r\n".utf8)) {
            let extra = extraHeaders.sorted(by: { $0.key < $1.key }).map { "\r\n\($0.key): \($0.value)" }.joined()
            headerData.insert(contentsOf: extra.utf8, at: end.lowerBound)
        }
        headerData.append(built.body)
        try? await NWConnectionRangeSink(connection: connection).write(headerData)
        connection.cancel()
    }

    private static func generateToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw PlayerEngineError.unsupportedMedia
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8), b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= a[i] ^ b[i] }
        return diff == 0
    }
}

/// Actual scoped, bounded progressive standby. The Catalog owns this
/// object before the exact confirmed claim; the native adapter owns it after
/// promotion. The same listener/object survives, not a new direct remote item.
nonisolated final class SharedSpeculativeProgressiveRelayLease:@unchecked Sendable {
    let id=UUID()
    let receipt:SharedSpeculativePlaybackPlanReceipt
    let viewportOwnerID:UUID
    let signedURL:URL
    private enum Phase:Equatable,Sendable {case preview,reserved,held(UUID),promoted,retired}
    private struct State {
        var phase:Phase = .preview
        var relay:MPVStableVideoRangeRelay?
        var localURL:URL?
        var nativeReady=false
        var requests=0
        var activeRequests=0
        var observedBytes=0
    }
    private let state=OSAllocatedUnfairLock(initialState:State())
    private let gate=ReferenceStandbyRangeAdmissionGate()
    private let networkDeadline=ContinuousClock.now.advanced(by:.seconds(5))
    static let maximumRequests=4 // includes the strict bytes=0-0 proof
    static let maximumObservedBytes=1_048_576 // accepted delegate bytes, not a wire cap

    init(receipt:SharedSpeculativePlaybackPlanReceipt,viewportOwnerID:UUID,signedURL:URL,
        authorization:@escaping @Sendable()->Bool) throws {
        self.receipt=receipt;self.viewportOwnerID=viewportOwnerID;self.signedURL=signedURL
        guard gate.enable(authorization:authorization) else{throw CancellationError()}
    }
    var localURL:URL?{state.withLock{$0.localURL}}
    var isAlive:Bool{state.withLock{$0.phase != .retired}}
    var isPromoted:Bool{state.withLock{$0.phase == .promoted}}
    var allowsPreviewReuse:Bool {
        gate.allowsFailurePublication(.tracked) &&
            state.withLock{$0.phase == .preview && ($0.nativeReady || ContinuousClock.now<networkDeadline)}
    }
    var needsReadyBrokerEntry:Bool{state.withLock{$0.phase == .preview || $0.phase == .reserved}}
    func start(scope:MPVStableVideoRangeRelayScope,sessionPool:MPVRelaySharedSessionPool = .shared) async throws {
        let relay=try MPVStableVideoRangeRelay(scope:scope,
            httpHeaders:SharedPlaybackTransport.playbackHeaders(referer:"https://www.bilibili.com/",cookieHeader:nil),
            speculativeProgressiveLease:self,relaySessionPool:sessionPool)
        guard state.withLock({ value in
            guard value.phase == .preview,value.relay==nil else{return false}
            value.relay=relay;return true
        }) else{relay.stop();throw CancellationError()}
        Task.detached{[weak self] in
            try? await Task.sleep(for:.seconds(5))
            self?.expireNetworkPreparation()
        }
        let readyTTL=max(0,StartupSpeculationPolicy.readyTTL-Date().timeIntervalSince(receipt.completedDate))
        Task.detached{[weak self] in
            try? await Task.sleep(for:.seconds(readyTTL))
            self?.retireIf{v in v.phase != .promoted}
        }
        do {
            let url=try await withTaskCancellationHandler {try await relay.start()} onCancel:{[weak self] in self?.retire()}
            guard relay.hasPinnedProgressiveObject(signedURL),!Task.isCancelled,
                  gate.allowsFailurePublication(.tracked),
                  state.withLock({ value in
                    guard value.phase == .preview,value.relay===relay else{return false}
                    value.localURL=url;return true
                  }) else{throw CancellationError()}
        } catch {retire();throw error}
    }
    private func expireNetworkPreparation() {
        retireIf{v in v.phase == .preview && (!v.nativeReady || v.activeRequests>0)}
    }
    func markNativeReady(localURL:URL)->Bool {
        guard ContinuousClock.now<networkDeadline,gate.allowsFailurePublication(.tracked) else{return false}
        return state.withLock{value in
            guard value.phase == .preview,value.localURL==localURL,value.relay != nil else{return false}
            value.nativeReady=true;return true
        }
    }
    func reserveForConfirmedTransfer()->Bool {
        guard state.withLock({$0.phase == .preview && $0.nativeReady && $0.localURL != nil}),
              gate.reserve() else{return false}
        guard state.withLock({value in
            guard value.phase == .preview else{return false};value.phase = .reserved;return true
        }) else{retire();return false}
        Task.detached{[weak self] in
            try? await Task.sleep(for:.seconds(3))
            self?.retireIf{v in
                if v.phase == .reserved{return true};if case .held=v.phase{return true};return false
            }
        }
        return true
    }
    /// Only the Catalog's actual READY claim may bind the new logical owner.
    func bindConfirmedClaim(ownerID:UUID)->Bool {
        state.withLock{value in
            guard value.phase == .reserved else{return false}
            value.phase = .held(ownerID);return true
        }
    }
    /// Caller must first prove the actual foreground Catalog result/producer.
    func promote(ownerID:UUID,authorization:@escaping @Sendable()->Bool)->Bool {
        guard let relay=state.withLock({$0.phase == .held(ownerID) ? $0.relay:nil}),
              relay.hasPinnedProgressiveObject(signedURL),authorization() else{return false}
        guard state.withLock({v in
            guard v.phase == .held(ownerID) else{return false};v.phase = .promoted;return true
        }) else{return false}
        guard gate.release(authorization:authorization) else{retire();return false}
        return true
    }
    private func retireIf(_ condition:@Sendable (State)->Bool) {
        let retired=state.withLock{value -> (Bool,MPVStableVideoRangeRelay?) in
            guard value.phase != .retired,condition(value) else{return (false,nil)}
            value.phase = .retired;let old=value.relay;value.relay=nil;return (true,old)
        }
        if retired.0{gate.retire();retired.1?.stop()}
    }
    func retire(){retireIf{_ in true}}
    deinit{retire()}

    fileprivate func awaitLocalAdmission() async ->ReferenceStandbyRangeAdmissionGate.Admission? {
        let deadline=ContinuousClock.now.advanced(by:.seconds(3))
        while !Task.isCancelled {
            let admission=gate.admit()
            switch admission {
            case .ordinary,.tracked:
                guard allows(admission) else{gate.finish(admission);return nil}
                return admission
            case .retired:return nil
            case .wait:
                guard ContinuousClock.now<deadline else{return nil}
                do{try await Task.sleep(for:.milliseconds(10))}catch{return nil}
            }
        }
        return nil
    }
    fileprivate func finishLocalAdmission(_ admission:ReferenceStandbyRangeAdmissionGate.Admission) {
        gate.finish(admission)
    }

    /// Each suspended URLSession task has one admission. Cancellation or an
    /// epoch retirement is not proof of idle; retire the speculative owner
    /// instead of allowing promotion while a cancelled request is draining.
    nonisolated final class RequestTicket:@unchecked Sendable {
        private weak var lease:SharedSpeculativeProgressiveRelayLease?
        let admission:ReferenceStandbyRangeAdmissionGate.Admission
        private let finished=OSAllocatedUnfairLock(initialState:false)
        fileprivate init(lease:SharedSpeculativeProgressiveRelayLease,admission:ReferenceStandbyRangeAdmissionGate.Admission) {
            self.lease=lease;self.admission=admission
        }
        func allowsResume()->Bool{lease?.allows(admission)==true}
        func resume(_ task:URLSessionTask)->Bool{lease?.resume(task,admission:admission)==true}
        func allowsRedirect()->Bool{admission == .ordinary && allowsResume()}
        func acceptsBytes(_ count:Int)->Bool {lease?.acceptsBytes(count,admission:admission)==true}
        func finish(success:Bool) {
            guard finished.withLock({old in guard !old else{return false};old=true;return true}) else{return}
            lease?.finish(admission,success:success)
        }
    }
    fileprivate func admitRequest(_ url:URL?)->RequestTicket? {
        guard url==signedURL else{return nil}
        let admission=gate.admit()
        switch admission {
        case .ordinary:
            guard allows(admission) else{return nil}
        case .tracked:
            let allowed=state.withLock{value in
                guard value.phase == .preview,ContinuousClock.now<networkDeadline,
                      value.requests<Self.maximumRequests,value.observedBytes<Self.maximumObservedBytes else{return false}
                value.requests+=1;value.activeRequests+=1;return true
            }
            guard allowed else{gate.finish(admission);return nil}
        case .wait,.retired:return nil
        }
        return RequestTicket(lease:self,admission:admission)
    }
    private func allows(_ admission:ReferenceStandbyRangeAdmissionGate.Admission)->Bool {
        guard gate.allowsFailurePublication(admission) else{return false}
        return state.withLock{v in
            admission == .ordinary ? v.phase == .promoted :
                v.phase == .preview && ContinuousClock.now<networkDeadline
        }
    }
    private func resume(_ task:URLSessionTask,admission:ReferenceStandbyRangeAdmissionGate.Admission)->Bool {
        guard gate.allowsFailurePublication(admission) else{return false}
        // Linearize this actual resume against local retirement. Do not hold
        // the gate or pool lock while asking URLSession to resume.
        return state.withLock{v in
            guard admission == .ordinary ? v.phase == .promoted :
                v.phase == .preview && ContinuousClock.now<networkDeadline else{return false}
            task.resume();return true
        }
    }
    private func acceptsBytes(_ count:Int,admission:ReferenceStandbyRangeAdmissionGate.Admission)->Bool {
        guard count>=0,allows(admission) else{return false}
        guard admission == .tracked else{return true}
        let allowed=state.withLock{v in
            guard v.phase == .preview,count<=Self.maximumObservedBytes-v.observedBytes else{return false}
            v.observedBytes+=count;return true
        }
        if !allowed{retire()}
        return allowed
    }
    private func finish(_ admission:ReferenceStandbyRangeAdmissionGate.Admission,success:Bool) {
        if admission == .tracked {
            if !success {retire()}
            state.withLock{$0.activeRequests=max(0,$0.activeRequests-1)}
        }
        gate.finish(admission)
    }
}

/// Shared ephemeral `URLSession` pool for MPV video range relays.
/// Serializes delegate delivery (`maxConcurrentOperationCount = 1`), disables cookies/credentials,
/// enforces the `DASHAudioRecovery` redirect allowlist + max-5 redirect cap + credential stripping,
/// and refreshes cleanly when `NetworkPathSnapshot.shared.networkGeneration` advances.
nonisolated final class MPVRelaySharedSessionPool: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = MPVRelaySharedSessionPool()

    private struct TaskEntry {
        let task: URLSessionDataTask
        let handler: HLSRemoteRangeStreamHandler
        var redirectCount: Int = 0
        let onComplete: (@Sendable (URLSessionTask, Bool) -> Void)?
        let speculativeTicket:SharedSpeculativeProgressiveRelayLease.RequestTicket?
    }

    private static let preconnectCooldownSeconds: CFTimeInterval = 15

    private struct State {
        var sessionEpoch: UInt64
        var session: URLSession?
        var entries: [ObjectIdentifier: TaskEntry] = [:]
        var lastPreconnectAtByOrigin: [String: CFTimeInterval] = [:]
    }

    private let stateLock: OSAllocatedUnfairLock<State>
    private let delegateQueue: OperationQueue

    private let networkGeneration: @Sendable () -> UInt64
    private let sessionConfiguration:@Sendable ()->URLSessionConfiguration

    init(networkGeneration: @escaping @Sendable () -> UInt64 = { NetworkPathSnapshot.shared.networkGeneration },
         sessionConfiguration:@escaping @Sendable ()->URLSessionConfiguration = {SharedPlaybackTransport.makePlaybackStreamingConfiguration()}) {
        self.networkGeneration = networkGeneration
        self.sessionConfiguration=sessionConfiguration
        let queue = OperationQueue()
        // Serialize URLSession delegate delivery, not the transfers themselves.
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        self.delegateQueue = queue
        let initialEpoch = networkGeneration()
        self.stateLock = OSAllocatedUnfairLock(initialState: State(sessionEpoch: initialEpoch, session: nil))
        super.init()
    }

    private func makeSession() -> URLSession {
        let config = sessionConfiguration()
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = MPVStableVideoRangeRelayPolicy.transportSafetyTimeoutSeconds
        config.timeoutIntervalForResource = MPVStableVideoRangeRelayPolicy.streamingResourceTimeoutSeconds
        return URLSession(configuration: config, delegate: self, delegateQueue: delegateQueue)
    }

    /// Entries and preconnects always belong to exactly one live session. Whichever
    /// path first sees the newer generation retires the previous one; a delayed
    /// observer never tears down the replacement (or reverts a newer generation).
    private func withCurrentSession<T: Sendable>(
        _ body: @Sendable (URLSession, inout State) -> T
    ) -> T {
        let epoch = networkGeneration()
        let (value, oldSession, oldEntries) = stateLock.withLock { state in
            if let session = state.session, state.sessionEpoch >= epoch {
                return (body(session, &state), nil as URLSession?, [] as [TaskEntry])
            }
            let oldSession = state.session
            let oldEntries = Array(state.entries.values)
            let session = makeSession()
            state.session = session
            state.sessionEpoch = epoch
            state.entries.removeAll()
            state.lastPreconnectAtByOrigin.removeAll()
            return (body(session, &state), oldSession, oldEntries)
        }
        // Removing entries under the lock transfers completion ownership from the
        // delegate. Notify each owner once, and cancel even untracked HEAD tasks.
        for entry in oldEntries {
            entry.speculativeTicket?.finish(success:false)
            entry.handler.complete(error: URLError(.networkConnectionLost))
            entry.onComplete?(entry.task, false)
        }
        oldSession?.invalidateAndCancel()
        return value
    }

    static func shouldPreconnectObservedOrigins(
        isRunningUnitTests: Bool = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil,
        networkUnavailable: Bool? = NetworkPathSnapshot.shared.networkUnavailable,
        isLowDataModeEnabled: Bool = NetworkPathSnapshot.shared.isLowDataModeEnabled,
        prefersConservativePlayback: Bool = PlaybackEnvironment.current.shouldPreferConservativePlayback
    ) -> Bool {
        guard !isRunningUnitTests else { return false }
        guard networkUnavailable != true else { return false }
        guard !isLowDataModeEnabled, !prefersConservativePlayback else { return false }
        return true
    }

    static func preconnectObservedHealthyOrigins(
        scope: PlaybackCDNRouteHealthScope = .current(),
        limit: Int = 3
    ) {
        guard shouldPreconnectObservedOrigins() else { return }
        DispatchQueue.global(qos: .utility).async {
            let origins = PlaybackCDNRouteHealthStore.shared.topHealthyPreconnectOrigins(scope: scope, limit: limit)
            guard !origins.isEmpty else { return }
            MPVRelaySharedSessionPool.shared.preconnectOrigins(origins)
        }
    }

    func preconnectOrigins(_ urls: [URL]) {
        var seenOrigins = Set<String>()
        var candidates: [(origin: String, request: URLRequest)] = []
        for url in urls {
            guard DASHAudioRecovery.accepts(url),SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(url),
                  let scheme = url.scheme?.lowercased(), !scheme.isEmpty,
                  let host = url.host?.lowercased(), !host.isEmpty
            else { continue }
            var components = URLComponents()
            components.scheme = scheme
            components.host = host
            components.port = url.port
            components.path = "/"
            guard let originURL = components.url else { continue }
            let originKey = "\(scheme)://\(host)\(url.port.map { ":\($0)" } ?? "")"
            guard seenOrigins.insert(originKey).inserted else { continue }
            var request = URLRequest(url: originURL)
            request.httpMethod = "HEAD"
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = 4.0
            request.httpShouldHandleCookies = false
            request.networkServiceType = .responsiveData
            request.assumesHTTP3Capable = false
            candidates.append((originKey, request))
        }
        guard !candidates.isEmpty else { return }
        let approvedCandidates=candidates

        let now = CACurrentMediaTime()
        withCurrentSession { session, state in
            Self.startPreconnectTasksLocked(candidates:approvedCandidates, on: session, now: now, state: &state)
        }
    }

    private static func startPreconnectTasksLocked(
        candidates: [(origin: String, request: URLRequest)],
        on session: URLSession,
        now: CFTimeInterval,
        state: inout State
    ) {
        if state.lastPreconnectAtByOrigin.count >= 64 {
            state.lastPreconnectAtByOrigin = state.lastPreconnectAtByOrigin.filter {
                now - $0.value < preconnectCooldownSeconds
            }
        }
        for item in candidates {
            if let lastAt = state.lastPreconnectAtByOrigin[item.origin],
               now - lastAt < preconnectCooldownSeconds
            {
                continue
            }
            state.lastPreconnectAtByOrigin[item.origin] = now
            // Completion-handler task bypasses data/completion delegate callbacks so the HEAD
            // finishes cleanly without entering `state.entries` or tearing down keep-alive sockets.
            let task = session.dataTask(with: item.request) { _, _, _ in }
            task.resume()
        }
    }

    func createTask(
        request: URLRequest,maximumParkedBytes:Int?=nil,
        speculativeTicket:SharedSpeculativeProgressiveRelayLease.RequestTicket?=nil,
        onComplete: (@Sendable (URLSessionTask, Bool) -> Void)? = nil
    ) -> (task: URLSessionDataTask, handler: HLSRemoteRangeStreamHandler) {
        withCurrentSession { session, state in
            let task = session.dataTask(with: request)
            // The same exact admission also fences the handler's queued
            // consumer bytes and internal parked URLSession resume, not just
            // the pool's delegate callbacks. Ordinary relay remains nil.
            let authorization:(@Sendable()->Bool)?=speculativeTicket.map{ticket in { @Sendable in ticket.allowsResume() }}
            let handler = HLSRemoteRangeStreamHandler(task:task,maximumParkedBytes:maximumParkedBytes,authorization:authorization)
            state.entries[ObjectIdentifier(task)] = TaskEntry(task: task, handler: handler, onComplete: onComplete,speculativeTicket:speculativeTicket)
            return (task, handler)
        }
    }

    func observedNoRedirects(task:URLSessionTask)->Bool? {
        stateLock.withLock { $0.entries[ObjectIdentifier(task)].map { $0.redirectCount==0 } }
    }

    func finish(task: URLSessionTask) {
        let removed = stateLock.withLock { state -> TaskEntry? in
            state.entries.removeValue(forKey: ObjectIdentifier(task))
        }
        removed?.speculativeTicket?.finish(success:false)
        removed?.handler.cancelStream()
    }

    nonisolated func invalidateForNetworkTransition() {
        withCurrentSession { _, _ in () }
    }

    func urlSession(
        _: URLSession, task: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let originalURL = task.originalRequest?.url,
              let targetURL = request.url,
              SharedMediaProbeRedirectFence.permitsRedirect(original: originalURL, target: targetURL) else {
            return completionHandler(nil)
        }
        let ticket=stateLock.withLock{$0.entries[ObjectIdentifier(task)]?.speculativeTicket}
        guard ticket?.allowsRedirect() != false else{return completionHandler(nil)}
        let allowed = stateLock.withLock { state -> Bool in
            let key = ObjectIdentifier(task)
            guard var entry = state.entries[key] else { return false }
            let next = entry.redirectCount + 1
            guard next <= MPVStableVideoRangeRelayPolicy.maxRedirects else { return false }
            entry.redirectCount = next
            state.entries[key] = entry
            return true
        }
        guard allowed else { return completionHandler(nil) }
        var sanitized = request
        sanitized.httpShouldHandleCookies = false
        sanitized.setValue(nil, forHTTPHeaderField: "Cookie")
        sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
        sanitized.setValue(nil, forHTTPHeaderField: "Proxy-Authorization")
        completionHandler(sanitized)
    }

    func urlSession(
        _: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let snapshot = stateLock.withLock({ state -> (handler: HLSRemoteRangeStreamHandler, noRedirects: Bool,ticket:SharedSpeculativeProgressiveRelayLease.RequestTicket?)? in
            guard let entry = state.entries[ObjectIdentifier(dataTask)] else { return nil }
            return (entry.handler, entry.redirectCount == 0,entry.speculativeTicket)
        }) else {
            return completionHandler(.cancel)
        }
        guard snapshot.ticket?.allowsResume() != false else{return completionHandler(.cancel)}
        snapshot.handler.recordObservedNoRedirects(snapshot.noRedirects)
        snapshot.handler.receive(response: response)
        completionHandler(.allow)
    }

    func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let entry=stateLock.withLock{$0.entries[ObjectIdentifier(dataTask)]}
        guard entry?.speculativeTicket?.acceptsBytes(data.count) != false else{dataTask.cancel();return}
        entry?.handler.receive(data:data)
    }

    func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let removed = stateLock.withLock { state -> TaskEntry? in
            state.entries.removeValue(forKey: ObjectIdentifier(task))
        }
        if let removed {
            let effectiveError:Error?=removed.speculativeTicket?.allowsResume()==false ? CancellationError():error
            removed.speculativeTicket?.finish(success:effectiveError==nil)
            removed.handler.recordObservedNoRedirects(removed.redirectCount == 0)
            removed.onComplete?(task,effectiveError==nil)
            removed.handler.complete(error:effectiveError)
        }
    }
}

/// Per-relay scoped `HLSRemoteRangeTransport` backed by `MPVRelaySharedSessionPool`.
/// Tracks and cancels ONLY tasks created by this relay instance on `invalidate()` —
/// never calls `invalidateAndCancel()` on the shared `URLSession`.
nonisolated private final class MPVRelayRangeTransport: HLSRemoteRangeTransport, @unchecked Sendable {
    private struct Registry {
        var isInvalidated = false
        var activeTasks: [ObjectIdentifier: (task: URLSessionDataTask, handler: HLSRemoteRangeStreamHandler)] = [:]
    }

    private let pool: MPVRelaySharedSessionPool
    private let registry = OSAllocatedUnfairLock(initialState: Registry())

    private weak var speculativeProgressiveLease:SharedSpeculativeProgressiveRelayLease?
    private let requiresSpeculativeLease:Bool
    init(pool: MPVRelaySharedSessionPool = .shared,speculativeProgressiveLease:SharedSpeculativeProgressiveRelayLease?=nil) {
        self.pool=pool;self.speculativeProgressiveLease=speculativeProgressiveLease
        self.requiresSpeculativeLease=speculativeProgressiveLease != nil
    }

    private final class CancelledStreamHandle: HLSRemoteRangeTransportStream, @unchecked Sendable {
        var chunks: AsyncThrowingStream<Data, Error> {
            AsyncThrowingStream { $0.finish(throwing: CancellationError()) }
        }
        func response() async throws -> URLResponse { throw CancellationError() }
        func cancel() {}
    }

    private final class StreamHandle: HLSRemoteRangeTransportStream, @unchecked Sendable {
        let task: URLSessionDataTask
        let handler: HLSRemoteRangeStreamHandler
        weak var owner: MPVRelayRangeTransport?
        private let terminated = OSAllocatedUnfairLock(initialState: false)

        init(task: URLSessionDataTask, handler: HLSRemoteRangeStreamHandler, owner: MPVRelayRangeTransport) {
            self.task = task
            self.handler = handler
            self.owner = owner
        }

        var chunks: AsyncThrowingStream<Data, Error> { handler.chunks }

        func response() async throws -> URLResponse {
            try await withTaskCancellationHandler {
                try await handler.response()
            } onCancel: {
                cancel()
            }
        }

        var observedNoRedirects:Bool? {handler.observedNoRedirects ?? owner?.pool.observedNoRedirects(task:task)}
        var didExceedParkedLimit:Bool {handler.didExceedParkedLimit}
        func releaseParkedLimit()->Bool {handler.releaseParkedLimit()}
        func markCompleted() {
            terminated.withLock { $0 = true }
        }

        func cancel() {
            guard terminated.withLock({ guard !$0 else { return false }; $0 = true; return true }) else { return }
            handler.cancelStream()
            task.cancel()
            owner?.finish(task: task)
        }

        deinit { cancel() }
    }

    private final class WeakStreamHandleBox: @unchecked Sendable {
        private struct Storage {
            weak var handle: StreamHandle?
            var completed = false
        }

        private let lock = OSAllocatedUnfairLock(initialState: Storage())
        func set(_ handle: StreamHandle) { lock.withLock { $0.handle = handle } }
        var hasCompleted: Bool { lock.withLock { $0.completed } }
        func complete(succeeded: Bool) {
            let handle = lock.withLock { state in
                state.completed = true
                return state.handle
            }
            if succeeded { handle?.markCompleted() }
        }
    }

    func startParked(request:URLRequest,maximumBytes:Int)->(any HLSRemoteRangeTransportStream)? {
        start(request:request,maximumParkedBytes:maximumBytes)
    }
    func start(request: URLRequest) -> any HLSRemoteRangeTransportStream {
        start(request:request,maximumParkedBytes:nil)
    }
    private func start(request:URLRequest,maximumParkedBytes:Int?)->any HLSRemoteRangeTransportStream {
        guard request.url.map({ SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0) }) != false,
              !registry.withLock({ $0.isInvalidated }) else {
            return CancelledStreamHandle()
        }
        let ticket=speculativeProgressiveLease?.admitRequest(request.url)
        guard !requiresSpeculativeLease || ticket != nil else{return CancelledStreamHandle()}
        let handleBox = WeakStreamHandleBox()
        let (task, handler) = pool.createTask(request:request,maximumParkedBytes:maximumParkedBytes,speculativeTicket:ticket) { [weak self, handleBox] completedTask, succeeded in
            handleBox.complete(succeeded: succeeded)
            self?.removeTask(forKey: ObjectIdentifier(completedTask))
        }
        let handle = StreamHandle(task: task, handler: handler, owner: self)
        handleBox.set(handle)
        let key = ObjectIdentifier(task)
        let rejected = registry.withLock { state -> Bool in
            guard !state.isInvalidated else { return true }
            // The epoch can retire this suspended task before owner registration.
            if !handleBox.hasCompleted { state.activeTasks[key] = (task, handler) }
            return false
        }
        if rejected || ticket?.allowsResume()==false {
            finish(task:task)
            handler.cancelStream()
            task.cancel()
            handle.markCompleted()
        } else if !handleBox.hasCompleted {
            if let ticket {
                if !ticket.resume(task) {
                    finish(task:task);handler.cancelStream();task.cancel();handle.markCompleted()
                }
            } else {task.resume()}
        }
        return handle
    }

    private func removeTask(forKey key: ObjectIdentifier) {
        registry.withLock { _ = $0.activeTasks.removeValue(forKey: key) }
    }

    func finish(task: URLSessionTask) {
        let removed = registry.withLock { state -> (task: URLSessionDataTask, handler: HLSRemoteRangeStreamHandler)? in
            state.activeTasks.removeValue(forKey: ObjectIdentifier(task))
        }
        pool.finish(task: task)
        removed?.handler.cancelStream()
    }

    func invalidate() {
        let owned = registry.withLock { state -> [(task: URLSessionDataTask, handler: HLSRemoteRangeStreamHandler)] in
            state.isInvalidated = true
            let values = Array(state.activeTasks.values)
            state.activeTasks.removeAll(keepingCapacity: false)
            return values
        }
        for entry in owned {
            pool.finish(task: entry.task)
            entry.handler.cancelStream()
            entry.task.cancel()
        }
    }
}

/// Tiny bounded in-memory hint cache for representations whose declared hosts
/// returned HTTP 206 without a strong quoted ETag (`deterministicIdentity`).
/// Preserves `requireStrongETag = true` on video relays while avoiding repeated
/// 200-300ms futile preflight RTTs on repeat opens within the same network generation.
nonisolated final class MPVRelayWeakETagHintCache: Sendable {
    static let shared = MPVRelayWeakETagHintCache()
    static let ttlSeconds: TimeInterval = 600
    static let maxEntries = 64

    struct Key: Hashable, Sendable {
        let pathIdentity: String
        let host: String
        let networkGeneration: UInt64
    }

    private let entries = OSAllocatedUnfairLock<[Key: Date]>(initialState: [:])

    private static func makeKey(url: URL, networkGeneration: UInt64) -> Key? {
        let path = url.path.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let host = (url.host ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !path.isEmpty, path != "/", !host.isEmpty else { return nil }
        return Key(pathIdentity: path, host: host, networkGeneration: networkGeneration)
    }

    func recordHTTP206NoStrongETag(url: URL, networkGeneration: UInt64, now: Date = Date()) {
        guard let key = Self.makeKey(url: url, networkGeneration: networkGeneration) else { return }
        entries.withLock { map in
            let cutoff = now.addingTimeInterval(-Self.ttlSeconds)
            map = map.filter { $0.value >= cutoff }
            if map[key] == nil, map.count >= Self.maxEntries,
               let oldestKey = map.min(by: { $0.value < $1.value })?.key
            {
                map.removeValue(forKey: oldestKey)
            }
            map[key] = now
        }
    }

    func hasFreshNoStrongETag(url: URL, networkGeneration: UInt64, now: Date = Date()) -> Bool {
        guard let key = Self.makeKey(url: url, networkGeneration: networkGeneration) else { return false }
        return entries.withLock { map in
            guard let recordedAt = map[key] else { return false }
            if now.timeIntervalSince(recordedAt) > Self.ttlSeconds {
                map.removeValue(forKey: key)
                return false
            }
            return true
        }
    }

    func allApprovedHaveFreshNoStrongETag(urls: [URL], networkGeneration: UInt64, now: Date = Date()) -> Bool {
        guard !urls.isEmpty else { return false }
        return urls.allSatisfy { hasFreshNoStrongETag(url: $0, networkGeneration: networkGeneration, now: now) }
    }

    func reset() {
        entries.withLock { $0.removeAll(keepingCapacity: false) }
    }
}
