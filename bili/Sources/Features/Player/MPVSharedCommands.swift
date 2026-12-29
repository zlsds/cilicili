import Foundation

/// Supplemental low-frequency wakeups for the existing strict external-audio
/// readiness predicate. The event's value is not evidence of readiness; the
/// runtime re-reads the selected track and decoded sample rate under its fence.
nonisolated enum MPVAudioReadinessObserver: UInt64, CaseIterable {
    case selected = 31
    case externalFilename = 32
    var name: String {
        switch self {
        case .selected: "current-tracks/audio/selected"
        case .externalFilename: "current-tracks/audio/external-filename"
        }
    }
    static func shouldWake(propertyID: UInt64?, audioReconfigured: Bool = false,
                           active: Bool, fileLoaded: Bool, attachPending: Bool) -> Bool {
        guard active, fileLoaded, !attachPending else { return false }
        return audioReconfigured || propertyID.flatMap(Self.init(rawValue:)) != nil
    }
}

/// Diagnostic only: ordered native event deliveries during one exact pending
/// initial audio-add. Property events have no command/track timestamp; these are
/// queue observations, not physical decode, audible output, or readiness proof.
nonisolated struct MPVAudioPendingEventTiming: Sendable {
    struct Key: Equatable, Sendable {
        enum Attempt: Equatable, Sendable { case mobile(Int), desktop(UUID) }
        let attempt: Attempt
        let seekEpoch: UInt64
        let commandID: UInt64
    }
    enum Observation: Sendable {
        case filenameMatches(Bool), selected(Bool), reconfigured, positiveSampleRate
    }

    let key: Key
    let submittedAt: DispatchTime
    private var exactFilename = false
    private var exactSelected = false
    private var filenameMs: Double?
    private var selectedMs: Double?
    private var reconfigMs: Double?
    private var sampleMs: Double?

    init(key: Key, submittedAt: DispatchTime) {
        self.key = key; self.submittedAt = submittedAt
    }

    mutating func observe(_ observation: Observation, key: Key, at now: DispatchTime) {
        guard self.key == key, now.uptimeNanoseconds >= submittedAt.uptimeNanoseconds else { return }
        let elapsed = Double(now.uptimeNanoseconds - submittedAt.uptimeNanoseconds) / 1e6
        switch observation {
        case .filenameMatches(let matches):
            exactFilename = matches
            if !matches { exactSelected = false }
            if matches, filenameMs == nil { filenameMs = elapsed }
        case .selected(let selected):
            // Never reinterpret an earlier selected event as belonging to this filename.
            exactSelected = exactFilename && selected
            if exactSelected, selectedMs == nil { selectedMs = elapsed }
        case .reconfigured:
            if exactFilename, exactSelected, reconfigMs == nil { reconfigMs = elapsed }
        case .positiveSampleRate:
            if exactFilename, exactSelected, sampleMs == nil { sampleMs = elapsed }
        }
    }

    func fields(for key: Key) -> [String: Double] {
        guard self.key == key else { return [:] }
        var fields: [String: Double] = [:]
        fields["pendingExactFilenameObservedMs"] = filenameMs
        fields["pendingSelectedAfterFilenameObservedMs"] = selectedMs
        fields["pendingReconfigAfterSelectionObservedMs"] = reconfigMs
        fields["pendingPositiveSampleAfterSelectionObservedMs"] = sampleMs
        return fields
    }
}

nonisolated struct MPVHTTPHeaderConfiguration: Equatable, Sendable {
    let referrer: String?
    let userAgent: String?
    let headerFields: [String]
}

nonisolated enum MPVSharedHTTPPolicy {
    static let networkTimeoutOption = "15"

    /// Use the same sanitized media profile on initial native load, direct or
    /// relay, and subsequent external audio attachments. No credentials escape.
    static func mediaHeaderConfiguration(
        referer: String,
        httpHeaders: [String: String]
    ) -> MPVHTTPHeaderConfiguration {
        buildHeaderConfiguration(referer: referer, httpHeaders: DASHAudioRecovery.mediaHeaders(httpHeaders))
    }

    static func buildHeaderConfiguration(
        referer: String,
        httpHeaders: [String: String]
    ) -> MPVHTTPHeaderConfiguration {
        func sanitizeHeaderValue(_ raw: String) -> String? {
            let cleaned = raw
                .replacingOccurrences(of: "\r", with: "")
                .replacingOccurrences(of: "\n", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.isEmpty ? nil : cleaned
        }

        var resolvedReferer = sanitizeHeaderValue(referer)
        var resolvedUserAgent: String?
        var remaining: [(key: String, value: String)] = []

        for key in httpHeaders.keys.sorted() {
            guard let cleanKey = sanitizeHeaderValue(key),
                  let rawValue = httpHeaders[key],
                  let cleanValue = sanitizeHeaderValue(rawValue)
            else { continue }

            let lowered = cleanKey.lowercased()
            if lowered == "referer" || lowered == "referrer" {
                if resolvedReferer == nil { resolvedReferer = cleanValue }
                continue
            }
            if lowered == "user-agent" {
                if resolvedUserAgent == nil { resolvedUserAgent = cleanValue }
                continue
            }
            remaining.append((key: cleanKey, value: cleanValue))
        }

        let headerFields = remaining.map { "\($0.key): \($0.value)" }
        return MPVHTTPHeaderConfiguration(
            referrer: resolvedReferer,
            userAgent: resolvedUserAgent,
            headerFields: headerFields)
    }

    /// Shared HTTP/lavf weak-network tuning for both iOS and macOS libmpv playback.
    /// Intentionally excludes HTTP 429 from retries and never weakens TLS verification.
    static func weakNetworkStreamLavfOptionPairs() -> [(String, String)] {
        [
            ("reconnect", "1"),
            ("reconnect_streamed", "1"),
            ("reconnect_on_network_error", "1"),
            ("reconnect_on_http_error", "408,5xx"),
            ("reconnect_delay_max", "5"),
            ("rw_timeout", "6000000"),
            ("tcp_nodelay", "1"),
            ("http_persistent", "1"),
        ]
    }
}

nonisolated enum MPVSurfaceResizePolicy {
    static func isValidDrawableSize(_ size: CGSize) -> Bool {
        size.width.isFinite && size.height.isFinite && size.width > 1 && size.height > 1
    }

    static func needsDrawableReconfig(_ size: CGSize, since lastSize: CGSize, pending: Bool = false) -> Bool {
        isValidDrawableSize(size)
            && (pending || abs(size.width - lastSize.width) > 1 || abs(size.height - lastSize.height) > 1)
    }

    static func needsLegacyCrop(nativeResizeEvents: Bool, canRenderOnPlaybackFrame: Bool) -> Bool {
        !nativeResizeEvents || !canRenderOnPlaybackFrame
    }

    static func cropOption(videoWidth: Int, videoHeight: Int, useAlternateCrop: Bool) -> String {
        guard useAlternateCrop, videoWidth > 2, videoHeight > 2 else { return "" }
        return "\(videoWidth - 1)x\(videoHeight)+0+0"
    }

    static func temporaryCropOption(videoWidth: Int, videoHeight: Int, original: String) -> String? {
        let alternate = cropOption(videoWidth: videoWidth, videoHeight: videoHeight, useAlternateCrop: true)
        guard !alternate.isEmpty else { return nil }
        return alternate == original
            ? cropOption(videoWidth: videoWidth, videoHeight: videoHeight, useAlternateCrop: false)
            : alternate
    }
}

// MARK: - Shared speed / clock / route C ABI (nonref-equiv-v2)
//
// One source of truth for iOS and macOS. Capability is decided at compile time:
//   * `CILICILI_HAS_PATCHED_LIBMPV`  -> the binary links the patched libmpv that
//     exports cili_speed_cmd / cili_speed_gate / cili_route_revalidate /
//     cili_nonref_debug_state. Linking stock MPVKit with this flag fails at link
//     time (undefined `_cili_*`), never silently.
//   * iOS keeps its existing contract (always patched) unless
//     `CILICILI_STOCK_LIBMPV` is set explicitly.
//   * Otherwise (macOS stock MPVKit 1.1.1) no `_cili_*` symbol is referenced,
//     speed goes through the pre-existing raw `set speed` command and the
//     capability reports `unsupported_stock_libmpv`.

/// Which libmpv speed/clock/route ABI this binary was compiled against.
nonisolated enum MPVNativeSpeedCapability: String, Sendable {
    case patchedNonrefEquivV2 = "patched_nonref_equiv_v2"
    case unsupportedStockLibmpv = "unsupported_stock_libmpv"
    case noLibmpv = "no_libmpv"

    nonisolated static var current: MPVNativeSpeedCapability {
        #if canImport(Libmpv)
            #if CILICILI_HAS_PATCHED_LIBMPV || (os(iOS) && !CILICILI_STOCK_LIBMPV)
                return .patchedNonrefEquivV2
            #else
                return .unsupportedStockLibmpv
            #endif
        #else
            return .noLibmpv
        #endif
    }
}

/// libmpv `mpv_error` values the patched ABI returns (include/mpv/client.h).
nonisolated enum MPVNativeErrorCode {
    static let uninitialized: Int32 = -3      // MPV_ERROR_UNINITIALIZED
    static let invalidParameter: Int32 = -4   // MPV_ERROR_INVALID_PARAMETER
    static let command: Int32 = -12           // MPV_ERROR_COMMAND (stale generation)
}

/// Per-mpv_handle speed-command generation. Never reset by media load/seek.
/// Only touch it on the serial queue that owns the mpv handle.
nonisolated struct MPVSpeedGenerationState: Sendable {
    private(set) var value: UInt64 = 0

    mutating func next() -> UInt64 {
        value &+= 1
        if value == 0 { value = 1 }
        return value
    }
}

nonisolated enum MPVFrameDropPolicy {
    static func mode(for rate: Double, speedStatus: Int32) -> String? {
        guard speedStatus >= 0 else { return nil }
        // Let mpv skip non-reference frames only when high-speed playback falls behind.
        return rate >= 2 ? "decoder+vo" : "vo"
    }
}

/// Result of one speed request. `status` is the raw C/mpv return value.
nonisolated struct MPVNativeSpeedResult: Equatable, Sendable {
    nonisolated enum Outcome: Equatable, Sendable {
        /// Patched core accepted the rate. `continuousClock` mirrors `*used == 1`
        /// (continuous audio timeline admitted); false means the patched core
        /// applied the rate with stock timing (paused, no AO, underrun, ...).
        case applied(continuousClock: Bool)
        /// `generation <= last accepted` on this handle: status -12, `*used == -1`.
        /// The speed property was not touched.
        case staleGeneration
        /// Patched core returned another error (< 0): -4 bad rate/generation,
        /// -3 uninitialized core, or a translated property error.
        case rejected(status: Int32)
        /// Stock MPVKit: pre-existing raw `set speed` command, no clock ABI.
        case stockRaw(status: Int32)
    }

    let status: Int32
    let used: Int32
    /// 0 when no generation was consumed (stock).
    let generation: UInt64
    let capability: MPVNativeSpeedCapability

    var outcome: Outcome {
        Self.classify(status: status, used: used, capability: capability)
    }

    var didApply: Bool {
        switch outcome {
        case .applied: return true
        case .stockRaw(let status): return status >= 0
        case .staleGeneration, .rejected: return false
        }
    }

    static func classify(status: Int32, used: Int32, capability: MPVNativeSpeedCapability) -> Outcome {
        guard capability == .patchedNonrefEquivV2 else { return .stockRaw(status: status) }
        // client.c setproperty_fn writes -1 only on the stale-generation path.
        if used == -1 && status == MPVNativeErrorCode.command { return .staleGeneration }
        if status < 0 { return .rejected(status: status) }
        return .applied(continuousClock: used == 1)
    }
}

/// Snapshot from `cili_nonref_debug_state`. Negative return values are errors
/// and never a latch state; non-negative values are a bitmask.
nonisolated enum MPVNonrefDebugSnapshot: Equatable, Sendable {
    static let latchedFlag: Int32 = 1       // CILI_NONREF_DEBUG_FLAG_LATCHED
    static let ineffectiveFlag: Int32 = 2   // CILI_NONREF_DEBUG_FLAG_INEFFECTIVE

    case state(flags: Int32, score: Int32)
    /// -3 uninitialized core, -4 invalid parameter, or any other negative code.
    case error(code: Int32)
    case unsupportedStockLibmpv

    static func classify(returnValue: Int32, score: Int32) -> MPVNonrefDebugSnapshot {
        returnValue < 0 ? .error(code: returnValue) : .state(flags: returnValue, score: score)
    }

    var isLatched: Bool {
        if case .state(let flags, _) = self { return flags & Self.latchedFlag != 0 }
        return false
    }

    var isIneffective: Bool {
        if case .state(let flags, _) = self { return flags & Self.ineffectiveFlag != 0 }
        return false
    }

    /// Key/value pairs for diagnostics; keys stay compatible with run-device-bench.py.
    var diagnosticPairs: [(String, String)] {
        switch self {
        case .state(let flags, let score):
            var pairs = [("nonrefLatch", flags & Self.latchedFlag != 0 ? "1" : "0"), ("nonrefScore", String(score))]
            if flags & Self.ineffectiveFlag != 0 { pairs.append(("nonrefIneffective", "1")) }
            return pairs
        case .error(let code):
            return [("nonrefLatch", "err"), ("nonrefScore", "-"), ("nonrefErr", String(code))]
        case .unsupportedStockLibmpv:
            return [("nonrefLatch", "unsupported"), ("nonrefScore", "-"),
                    ("mpvSpeedABI", MPVNativeSpeedCapability.unsupportedStockLibmpv.rawValue)]
        }
    }

    var logFields: String {
        diagnosticPairs.map { "\($0.0)=\($0.1)" }.joined(separator: " ")
    }
}

#if canImport(Libmpv)
import Libmpv
import Darwin

nonisolated extension MPVAudioPendingEventTiming {
    /// Reads only the event payload already delivered to the native queue.
    /// No mpv property queries, new observers, callbacks, timers or wakeups.
    mutating func observeNative(_ event: mpv_event, key: Key, expected: String, sampleRatePropertyID: UInt64) {
        guard self.key == key else { return }
        if event.event_id == MPV_EVENT_AUDIO_RECONFIG {
            observe(.reconfigured, key: key, at: .now())
            return
        }
        guard event.event_id == MPV_EVENT_PROPERTY_CHANGE,
              let property = event.data?.assumingMemoryBound(to: mpv_event_property.self).pointee else { return }
        if event.reply_userdata == MPVAudioReadinessObserver.externalFilename.rawValue {
            let matches: Bool
            if property.format == MPV_FORMAT_STRING, let data = property.data,
               let value = data.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee {
                matches = expected.withCString { strcmp(value, $0) == 0 }
            } else { matches = false }
            observe(.filenameMatches(matches), key: key, at: .now())
        } else if event.reply_userdata == MPVAudioReadinessObserver.selected.rawValue {
            let selected = property.format == MPV_FORMAT_FLAG && (property.data?.load(as: Int32.self) ?? 0) != 0
            observe(.selected(selected), key: key, at: .now())
        } else if event.reply_userdata == sampleRatePropertyID, property.format == MPV_FORMAT_DOUBLE,
                  let rate = property.data?.load(as: Double.self), rate.isFinite, rate > 0 {
            observe(.positiveSampleRate, key: key, at: .now())
        }
    }
}

nonisolated enum MPVSharedCommands {
        @discardableResult
        static func setStringArray(_ mpv: OpaquePointer, name: String, values: [String]) -> Int32 {
            let cStrings: [UnsafeMutablePointer<CChar>?] = values.map { strdup($0) }
            defer {
                for pointer in cStrings {
                    if let pointer { free(pointer) }
                }
            }
            var childNodes: [mpv_node] = cStrings.map { pointer in
                var node = mpv_node()
                node.format = MPV_FORMAT_STRING
                node.u.string = pointer
                return node
            }
            return childNodes.withUnsafeMutableBufferPointer { buffer in
                var list = mpv_node_list()
                list.num = Int32(buffer.count)
                list.values = buffer.baseAddress
                list.keys = nil
                return withUnsafeMutablePointer(to: &list) { listPointer in
                    var rootNode = mpv_node()
                    rootNode.format = MPV_FORMAT_NODE_ARRAY
                    rootNode.u.list = listPointer
                    return mpv_set_property(mpv, name, MPV_FORMAT_NODE, &rootNode)
                }
            }
        }

        @discardableResult
        static func setStringMap(
            _ mpv: OpaquePointer,
            name: String,
            entries: [(String, String)],
            asOption: Bool = false
        ) -> Int32 {
            var cKeys: [UnsafeMutablePointer<CChar>?] = entries.map { strdup($0.0) }
            var cValues: [UnsafeMutablePointer<CChar>?] = entries.map { strdup($0.1) }
            defer {
                for pointer in cKeys where pointer != nil { free(pointer) }
                for pointer in cValues where pointer != nil { free(pointer) }
            }
            guard !cKeys.contains(where: { $0 == nil }), !cValues.contains(where: { $0 == nil }) else {
                return Int32(MPV_ERROR_NOMEM.rawValue)
            }
            var childNodes: [mpv_node] = cValues.map { pointer in
                var node = mpv_node()
                node.format = MPV_FORMAT_STRING
                node.u.string = pointer
                return node
            }
            return cKeys.withUnsafeMutableBufferPointer { keyBuffer in
                childNodes.withUnsafeMutableBufferPointer { valueBuffer in
                    var list = mpv_node_list()
                    list.num = Int32(valueBuffer.count)
                    list.values = valueBuffer.baseAddress
                    list.keys = keyBuffer.baseAddress
                    return withUnsafeMutablePointer(to: &list) { listPointer in
                        var rootNode = mpv_node()
                        rootNode.format = MPV_FORMAT_NODE_MAP
                        rootNode.u.list = listPointer
                        if asOption {
                            return mpv_set_option(mpv, name, MPV_FORMAT_NODE, &rootNode)
                        }
                        return mpv_set_property(mpv, name, MPV_FORMAT_NODE, &rootNode)
                    }
                }
            }
        }

        @discardableResult
        static func runCommand(_ mpv: OpaquePointer, _ args: [String], asyncID: UInt64? = nil) -> Int32 {
            let cStrings: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
            defer {
                for pointer in cStrings {
                    if let pointer { free(pointer) }
                }
            }
            var constArgs: [UnsafePointer<CChar>?] = cStrings.map { $0.map { UnsafePointer($0) } }
            constArgs.append(nil)
            return constArgs.withUnsafeMutableBufferPointer { buffer in
                if let asyncID { return mpv_command_async(mpv, asyncID, buffer.baseAddress) }
                return mpv_command(mpv, buffer.baseAddress)
            }
        }

    struct AudioAttachment {let url:String;let id:UInt64}
    struct QueuedAudioAttachment {
        let remaining: [String]
        let nextID: UInt64
        let attachment: AudioAttachment?
        let keepsBackupProbe: Bool
    }
    /// Consume a value snapshot, not an inout reference to the owner's reducer.
    /// Native callbacks retain their original access to the live audio state;
    /// the owner commits these updated queue values after the callbacks return.
    static func attachQueuedAudio(_ mpv: OpaquePointer, from snapshot: SharedAudioStartupState,
        failedURL: String?, canSubmit: (() -> Bool)? = nil,
        onSubmit: ((String, UInt64, Int32) -> Void)? = nil,
        onSubmitFailure: (String, Int32) -> Void) -> QueuedAudioAttachment {
        var candidates = snapshot.remaining, nextID = snapshot.nextCommandID
        let firstCandidate = candidates.first
        let attachment = attachNextAudio(mpv, candidates: &candidates, nextID: &nextID,
            canSubmit: canSubmit, onSubmit: onSubmit, onSubmitFailure: onSubmitFailure)
        let keepsBackupProbe = attachment.map {
            SharedAudioStartupState.keepsBackupProbeAfterAttach(failedURL: failedURL,
                firstCandidate: firstCandidate, attachedURL: $0.url)
        } ?? false
        return .init(remaining: candidates, nextID: nextID, attachment: attachment, keepsBackupProbe: keepsBackupProbe)
    }

    /// One in-flight audio-add; consume only exact approved candidates. Shared by mobile and desktop.
    static func attachNextAudio(_ mpv:OpaquePointer,candidates:inout [String],nextID:inout UInt64,canSubmit:(()->Bool)?=nil,onSubmit:((String,UInt64,Int32)->Void)?=nil,onSubmitFailure:(String,Int32)->Void)->AudioAttachment?{
        while !candidates.isEmpty{
            guard canSubmit?() ?? true else{return nil}
            let candidate=candidates.removeFirst()
            if let url=URL(string:candidate),!SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(url) {continue}
            nextID &+= 1;let id=nextID
            let rc=runCommand(mpv,["audio-add",candidate,"select"],asyncID:id)
            onSubmit?(candidate,id,rc)
            guard rc>=0 else{onSubmitFailure(candidate,rc);continue}
            return AudioAttachment(url:candidate,id:id)
        };return nil
    }
    /// Observation failure is non-fatal; the original samplerate observer and
    /// bounded verification timer remain active on older libmpv builds.
    static func observeAdditionalAudioReadiness(_ handle: OpaquePointer) {
        for property in MPVAudioReadinessObserver.allCases {
            let format = property == .selected ? MPV_FORMAT_FLAG : MPV_FORMAT_STRING
            _ = mpv_observe_property(handle, property.rawValue, property.name, format)
        }
    }

    struct ExternalAudioReadinessSnapshot {
        let filename:String?
        let selected:Bool
        let sampleRate:Double?
    }
    /// Same lazy three reads as the existing gate; queue-owned only. A local
    /// binding can consume this exact snapshot after its positive owned ACK.
    static func externalAudioReadinessSnapshot(_ handle:OpaquePointer,expected:String)->ExternalAudioReadinessSnapshot {
        func string(_ key:String)->String? {
            guard let ptr=mpv_get_property_string(handle,key) else{return nil}
            defer{mpv_free(ptr)}
            return String(cString:ptr)
        }
        let filename=string("current-tracks/audio/external-filename")
        guard filename==expected else{return .init(filename:filename,selected:false,sampleRate:nil)}
        let selected=string("current-tracks/audio/selected")=="yes"
        guard selected else{return .init(filename:filename,selected:false,sampleRate:nil)}
        var samplerate:Double=0
        let read=mpv_get_property(handle,"audio-params/samplerate",MPV_FORMAT_DOUBLE,&samplerate)>=0
        return .init(filename:filename,selected:true,sampleRate:read ? samplerate:nil)
    }
    static func externalAudioIsReady(_ handle:OpaquePointer, expected:String)->Bool {
        let snapshot=externalAudioReadinessSnapshot(handle,expected:expected)
        return snapshot.filename==expected && snapshot.selected && (snapshot.sampleRate ?? 0)>0
    }

    /// C2 only, no default callsite. Complete track-list snapshot *after* the
    /// exact negative audio-add ACK on the same native queue. A failed read,
    /// malformed/unknown item, duplicate key or missing external filename is
    /// inconclusive, never a fabricated empty list. No property polling.
    static func completeExternalAudioFilenamesForRetirement(_ handle:OpaquePointer)->[String]? {
        var root=mpv_node()
        guard mpv_get_property(handle,"track-list",MPV_FORMAT_NODE,&root)>=0 else{return nil}
        defer{mpv_free_node_contents(&root)}
        guard root.format==MPV_FORMAT_NODE_ARRAY,let array=root.u.list?.pointee,
              array.num>=0,array.num<=1024 else{return nil}
        if array.num==0{return []}
        guard let tracks=array.values else{return nil}
        var filenames=[String]()
        for index in 0..<Int(array.num) {
            let entry=tracks[index]
            guard entry.format==MPV_FORMAT_NODE_MAP,let map=entry.u.list?.pointee,
                  map.num>0,map.num<=128,let keys=map.keys,let values=map.values else{return nil}
            var fields=[String:mpv_node]()
            for i in 0..<Int(map.num) {
                guard let key=keys[i],let name=String(validatingCString:key),fields[name]==nil else{return nil}
                fields[name]=values[i]
            }
            guard let type=fields["type"],type.format==MPV_FORMAT_STRING,
                  let raw=type.u.string,let category=String(validatingCString:raw) else{return nil}
            if category=="video" || category=="sub"{continue}
            guard category=="audio",let external=fields["external"],external.format==MPV_FORMAT_FLAG else{return nil}
            if let filename=fields["external-filename"] {
                guard filename.format==MPV_FORMAT_STRING,let raw=filename.u.string,
                      let text=String(validatingCString:raw),!text.isEmpty else{return nil}
                filenames.append(text)
            }else if external.u.flag != 0{return nil}
        }
        return filenames
    }

}

#if CILICILI_HAS_PATCHED_LIBMPV || (os(iOS) && !CILICILI_STOCK_LIBMPV)
    // Exact C ABI of the patched libmpv (player/client.c, nonref-equiv-v2).
    // Note argument order: rate BEFORE generation.
    //   int     cili_speed_cmd(mpv_handle *, double rate, uint64_t generation, int *used);
    //   void    cili_speed_gate(mpv_handle *, uint64_t generation);
    //   void    cili_route_revalidate(mpv_handle *, uint64_t generation);
    //   int32_t cili_nonref_debug_state(mpv_handle *, int32_t *score);
    @_silgen_name("cili_speed_cmd")
    nonisolated private func ciliSpeedCmd(
        _ ctx: OpaquePointer?, _ rate: Double, _ generation: UInt64,
        _ used: UnsafeMutablePointer<Int32>?
    ) -> Int32

    @_silgen_name("cili_speed_gate")
    nonisolated private func ciliSpeedGate(_ ctx: OpaquePointer?, _ generation: UInt64)

    @_silgen_name("cili_route_revalidate")
    nonisolated private func ciliRouteRevalidate(_ ctx: OpaquePointer?, _ generation: UInt64)

    @_silgen_name("cili_nonref_debug_state")
    nonisolated private func ciliNonrefState(_ handle: OpaquePointer?, _ score: UnsafeMutablePointer<Int32>?) -> Int32
#endif

/// Safe wrappers over the four patched symbols. Every call must run on the
/// serial queue that owns `handle` and destroys it; never from an mpv wakeup or
/// render callback (the C side takes the core dispatch lock).
nonisolated enum MPVNativeSpeedABI {
    static var capability: MPVNativeSpeedCapability { MPVNativeSpeedCapability.current }

    /// Patched: strictly newer generation + `cili_speed_cmd`.
    /// Stock: the pre-existing raw `set speed <rate>` command, reported as `.stockRaw`.
    static func setSpeed(
        _ handle: OpaquePointer, rate: Double, generation: inout MPVSpeedGenerationState
    ) -> MPVNativeSpeedResult {
        #if CILICILI_HAS_PATCHED_LIBMPV || (os(iOS) && !CILICILI_STOCK_LIBMPV)
            let next = generation.next()
            var used: Int32 = 0
            let status = ciliSpeedCmd(handle, rate, next, &used)
            return MPVNativeSpeedResult(status: status, used: used, generation: next, capability: .patchedNonrefEquivV2)
        #else
            let status = MPVSharedCommands.runCommand(handle, ["set", "speed", String(rate)])
            return MPVNativeSpeedResult(status: status, used: 0, generation: 0, capability: .unsupportedStockLibmpv)
        #endif
    }

    /// Generation-only gate for load/seek. Never marks the audio route invalid
    /// and never rebuilds the AO (no MPV_EVENT_AUDIO_RECONFIG). Returns the
    /// generation, or nil on stock (nothing to gate).
    @discardableResult
    static func gate(_ handle: OpaquePointer, generation: inout MPVSpeedGenerationState) -> UInt64? {
        #if CILICILI_HAS_PATCHED_LIBMPV || (os(iOS) && !CILICILI_STOCK_LIBMPV)
            let next = generation.next()
            ciliSpeedGate(handle, next)
            return next
        #else
            return nil
        #endif
    }

    /// iOS only: call from a real AVAudioSession route change. Advances the
    /// generation, marks the route invalid, reloads the AO and queues an exact
    /// refresh seek. macOS ao_coreaudio already reloads the AO itself on a
    /// default-device change (hotplug_cb -> ao_request_reload), so calling this
    /// there would only add an extra exact seek.
    @available(macOS, unavailable, message: "macOS relies on ao_coreaudio hotplug reload; see CONTRACT.md")
    @discardableResult
    static func revalidateAudioRoute(_ handle: OpaquePointer, generation: inout MPVSpeedGenerationState) -> UInt64? {
        #if CILICILI_HAS_PATCHED_LIBMPV || (os(iOS) && !CILICILI_STOCK_LIBMPV)
            let next = generation.next()
            ciliRouteRevalidate(handle, next)
            return next
        #else
            return nil
        #endif
    }

    /// Diagnostics only. Poll from the handle-owning serial queue and stop
    /// before `mpv_terminate_destroy` (clear the handle first, then destroy, on
    /// that same queue). Negative values are surfaced as `.error`, never as a
    /// latch state.
    static func nonrefDebugState(_ handle: OpaquePointer) -> MPVNonrefDebugSnapshot {
        #if CILICILI_HAS_PATCHED_LIBMPV || (os(iOS) && !CILICILI_STOCK_LIBMPV)
            var score: Int32 = 0
            let value = ciliNonrefState(handle, &score)
            return MPVNonrefDebugSnapshot.classify(returnValue: value, score: score)
        #else
            return .unsupportedStockLibmpv
        #endif
    }
}
#endif
