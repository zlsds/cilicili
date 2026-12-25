import Foundation

/// Confined to MPVRuntimeBridge.queue. Both window edges and presentedTime use the host clock.
nonisolated struct MPVPacingDiagnostics {
    enum Boundary {
        case load(rate: Double), seek, pause, resume, rate(Double), stop
    }

    typealias Property = (String) -> String?

    private(set) var segment = 0
    private(set) var reason = "stop"
    private var rate = 1.0
    private var paused = true
    private var windowStart = 0.0
    private var lastValidPresentedTime: Double?
    private var intervals = [Double]()
    private var presented = 0
    private var unpresented = 0
    private var nonMono = 0
    private var previousVO: Int64?
    private var previousDecoder: Int64?

    init?(enabled: Bool) {
        guard enabled else { return nil }
    }

    /// Flush the previous segment before replacing its frame and counter baselines.
    mutating func transition(
        _ boundary: Boundary, at now: Double, drawable: CGSize, property: Property
    ) -> String? {
        var nextRate = rate
        var nextPaused = paused
        let next: String
        switch boundary {
        case .load(let initialRate):
            next = "load"
            nextRate = initialRate
            nextPaused = true
        case .pause:
            guard reason != "stop", !paused else { return nil }
            nextPaused = true
            next = "pause"
        case .resume:
            guard reason != "stop", paused else { return nil }
            nextPaused = false
            next = "resume"
        case .rate(let value):
            guard reason != "stop", abs(value - rate) > 0.001 else { return nil }
            nextRate = value
            next = "rate"
        case .seek:
            guard reason != "stop" else { return nil }
            next = "seek"
        case .stop:
            guard reason != "stop" else { return nil }
            next = "stop"
        }
        let closing = sample(at: now, drawable: drawable, property: property)
        segment += 1
        reason = next
        rate = nextRate
        paused = nextPaused
        windowStart = now
        lastValidPresentedTime = nil
        clearWindow()
        previousVO = nil
        previousDecoder = nil
        return closing.map { "\($0) end=\(next) nextSeg=\(segment)" }
    }

    mutating func record(presentedTime time: Double, segment capturedSegment: Int) {
        guard capturedSegment == segment, reason != "stop" else { return }
        guard time.isFinite, time > 0 else {
            unpresented += 1
            return
        }
        if let last = lastValidPresentedTime {
            guard time > last else {
                nonMono += 1
                return
            }
            intervals.append((time - last) * 1000)
        }
        lastValidPresentedTime = time
        presented += 1
    }

    private mutating func clearWindow() {
        intervals.removeAll(keepingCapacity: true)
        presented = 0
        unpresented = 0
        nonMono = 0
    }

    mutating func sample(at now: Double, drawable: CGSize, property: Property) -> String? {
        let duration = now - windowStart
        guard reason != "stop", duration > 0 else { return nil }
        defer {
            windowStart = now
            clearWindow()
        }
        let stall = max(0, now - (lastValidPresentedTime ?? windowStart))
        intervals.sort()
        func percentile(_ fraction: Double) -> String {
            guard !intervals.isEmpty else { return "na" }
            return Self.number(intervals[Int(ceil(Double(intervals.count) * fraction)) - 1])
        }
        // Allow sub-nanosecond rounding error when subtracting absolute host times.
        let ge40 = intervals.count { $0 >= 40 - 0.000001 }
        let ge60 = intervals.count { $0 >= 60 - 0.000001 }
        let vo = property("frame-drop-count").flatMap(Int64.init)
        let decoder = property("decoder-frame-drop-count").flatMap(Int64.init)
        let voDelta = Self.delta(vo, previous: previousVO)
        let decoderDelta = Self.delta(decoder, previous: previousDecoder)
        previousVO = vo
        previousDecoder = decoder
        // mpv_get_property_string renders MPV_FORMAT_FLAG as yes/no.
        let pausedForCache = property("paused-for-cache") == "yes"
        let avsyncMs = property("avsync").flatMap(Double.init).map { $0 * 1000 }
        func numeric(_ key: String) -> String { Self.number(property(key).flatMap(Double.init)) }
        return "event=mpvDiagV2 seg=\(segment) reason=\(reason) winMs=\(Self.number(duration * 1000))"
            + " segRate=\(Self.number(rate)) paused=\(paused)"
            + " presented=\(presented) presFps=\(Self.number(Double(presented) / duration)) stallMs=\(Self.number(stall * 1000))"
            + " unpresented=\(unpresented) nonMono=\(nonMono) intervals=\(intervals.count)"
            + " p50Ms=\(percentile(0.50)) p95Ms=\(percentile(0.95)) maxMs=\(Self.number(intervals.last)) ge40=\(ge40) ge60=\(ge60)"
            + " voDrop=\(vo.map(String.init) ?? "na") voDropD=\(voDelta)"
            + " decDrop=\(decoder.map(String.init) ?? "na") decDropD=\(decoderDelta)"
            + " pausedForCache=\(pausedForCache) cacheBuf=\(numeric("cache-buffering-state")) cacheDurS=\(numeric("demuxer-cache-duration"))"
            + " hwdecCurrent=\(Self.field(property("hwdec-current"))) hwdecInterop=\(Self.field(property("hwdec-interop")))"
            + " speed=\(numeric("speed")) avsyncMs=\(Self.number(avsyncMs))"
            + " srcFps=\(numeric("container-fps")) estVfFps=\(numeric("estimated-vf-fps"))"
            + " framedrop=\(Self.field(property("options/framedrop"))) drawableW=\(Int(drawable.width)) drawableH=\(Int(drawable.height))"
            + " \(Self.power)"
    }

    func header(drawable: CGSize, property: Property) -> String {
        func option(_ key: String) -> String { Self.field(property("options/" + key)) }
        func numeric(_ key: String) -> String { Self.number(property(key).flatMap(Double.init)) }
        return "event=mpvDiagV2Header seg=\(segment) vo=\(option("vo")) gpuApi=\(option("gpu-api")) gpuContext=\(option("gpu-context"))"
            + " hwdecReq=\(option("hwdec")) framedrop=\(option("framedrop")) videoSync=\(option("video-sync"))"
            + " displayFpsOverride=\(option("display-fps-override")) estimatedDisplayFps=\(numeric("estimated-display-fps"))"
            + " audioBuffer=\(option("audio-buffer")) af=\(option("af")) drawable=\(Int(drawable.width))x\(Int(drawable.height))"
            + " \(Self.power)"
    }

    func hardwareChange(_ raw: String?) -> String {
        "event=mpvDiagV2Hwdec seg=\(segment) hwdecCurrent=\(Self.field(raw))"
    }

    private static func delta(_ value: Int64?, previous: Int64?) -> String {
        guard let value, let previous, previous >= 0 else { return "na" }
        return value < previous ? "reset" : String(value - previous)
    }

    private static func number(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "na" }
        return String(format: "%.2f", value)
    }

    private static func field(_ value: String?) -> String {
        guard let value, !value.isEmpty else { return "none" }
        // Only short option/decoder names and filter parameters belong in a public log.
        guard value.utf8.count <= 128,
              value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_.,:=+@[]".contains($0)) })
        else { return "redacted" }
        return value
    }

    private static var power: String {
        let process = ProcessInfo.processInfo
        let thermal = switch process.thermalState {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
        return "thermal=\(thermal) lowPower=\(process.isLowPowerModeEnabled)"
    }
}

// MARK: - Short-Window Real Presentation Telemetry

/// Explicitly separates compositor drawable presents from verified decoded video PTS
/// advances and mpv clock proxies so callers never conflate redraw cadence with new frames.
nonisolated enum MPVPresentationEvidenceKind: String, Sendable {
    case drawablePresentedTime
    case verifiedVideoPTS
    case mpvTimePosProxy
    case unavailable
}

nonisolated struct MPVPresentationFence: Equatable, Sendable {
    let playbackGeneration: Int
    let seekGeneration: UInt64
}

nonisolated struct MPVPresentationActivityState: Equatable, Sendable {
    var isPlaying: Bool
    var isPaused: Bool
    var isPausedForCache: Bool
    var isSurfaceVisible: Bool
    var isForegroundActive: Bool
    var isAudioOnly: Bool
    var isEOFOrStatic: Bool

    var isActiveForGapSampling: Bool {
        isPlaying && !isPaused && !isPausedForCache && isSurfaceVisible
            && isForegroundActive && !isAudioOnly && !isEOFOrStatic
    }
}

nonisolated struct MPVPresentationWindowSummary: Equatable, Sendable {
    let trigger: MPVPresentationWindowTracker.WindowTrigger
    let fence: MPVPresentationFence
    let windowDurationMs: Double
    let evidenceKind: MPVPresentationEvidenceKind
    let drawablePresentCount: Int
    /// `nil` means decoded/presented video PTS advancement was not independently verified.
    let distinctVideoPTSCount: Int?
    let timePosProxyDeltaSeconds: Double?
    let intervalCount: Int
    let unpresentedCount: Int
    let nonMonotonicCount: Int
    let p50Ms: Double?
    let p95Ms: Double?
    let maxMs: Double?
    let ge40MsCount: Int
    let ge60MsCount: Int
    let excludedInactiveTransitions: Int

    var hasSamples: Bool {
        intervalCount > 0 || drawablePresentCount > 0
    }

    var formattedSummary: String {
        func ms(_ value: Double?) -> String {
            guard let value, value.isFinite else { return "na" }
            return String(format: "%.2f", value)
        }
        let ptsText = distinctVideoPTSCount.map(String.init) ?? "unknown"
        let proxyDeltaText = timePosProxyDeltaSeconds.map {
            $0.isFinite ? String(format: "%.3f", $0) : "na"
        } ?? "na"
        return "event=mpvPresWindow trigger=\(trigger.rawValue)"
            + " gen=\(fence.playbackGeneration) seekGen=\(fence.seekGeneration)"
            + " winMs=\(ms(windowDurationMs)) evidence=\(evidenceKind.rawValue)"
            + " drawablePresents=\(drawablePresentCount) verifiedPTS=\(ptsText)"
            + " timePosProxyDeltaS=\(proxyDeltaText)"
            + " intervals=\(intervalCount) unpresented=\(unpresentedCount) nonMono=\(nonMonotonicCount)"
            + " p50Ms=\(ms(p50Ms)) p95Ms=\(ms(p95Ms)) maxMs=\(ms(maxMs))"
            + " ge40=\(ge40MsCount) ge60=\(ge60MsCount)"
            + " excludedInactive=\(excludedInactiveTransitions)"
    }
}

/// Pure-Swift, bounded short-window presentation gap tracker.
/// Pure observer: never mutates playback clock, AV sync, or frame-drop thresholds.
nonisolated struct MPVPresentationWindowTracker: Sendable {
    enum WindowTrigger: String, Sendable {
        case firstFrame
        case seek
        case resume
        case rateChange
        case stall
    }

    static let maxWindowDurationSeconds: Double = 2.0
    static let maxIntervals: Int = 256

    private struct ActiveWindow: Sendable {
        let trigger: WindowTrigger
        let fence: MPVPresentationFence
        let startedAt: Double
        var activity: MPVPresentationActivityState
        var lastDrawablePresentedTime: Double?
        var drawablePresentCount: Int = 0
        var unpresentedCount: Int = 0
        var nonMonotonicCount: Int = 0
        var intervalsMs: [Double] = []
        var lastVerifiedVideoPTS: Double?
        var distinctVideoPTSCount: Int = 0
        var hasVerifiedVideoPTS: Bool = false
        var firstTimePosProxy: Double?
        var lastTimePosProxy: Double?
        var excludedInactiveTransitions: Int = 0
    }

    private var active: ActiveWindow?

    var isActive: Bool { active != nil }
    var activeFence: MPVPresentationFence? { active?.fence }
    var isActiveForGapSampling: Bool { active?.activity.isActiveForGapSampling ?? false }

    func isExpired(at now: Double) -> Bool {
        guard let window = active else { return false }
        return now - window.startedAt >= Self.maxWindowDurationSeconds
    }

    mutating func beginWindow(
        trigger: WindowTrigger,
        fence: MPVPresentationFence,
        at now: Double,
        activity: MPVPresentationActivityState
    ) {
        active = ActiveWindow(
            trigger: trigger,
            fence: fence,
            startedAt: now,
            activity: activity,
            excludedInactiveTransitions: activity.isActiveForGapSampling ? 0 : 1)
    }

    mutating func updateActivity(_ activity: MPVPresentationActivityState, at now: Double) {
        guard var window = active else { return }
        if now - window.startedAt > Self.maxWindowDurationSeconds {
            // Window budget elapsed; keep active state frozen until `finish(at:)` reads it.
            window.lastDrawablePresentedTime = nil
            window.activity = activity
            active = window
            return
        }
        let wasActive = window.activity.isActiveForGapSampling
        window.activity = activity
        if !activity.isActiveForGapSampling {
            if wasActive {
                window.excludedInactiveTransitions += 1
            }
            // Break gap continuity across pause, background, hidden surface, cache pause, or EOF.
            window.lastDrawablePresentedTime = nil
        }
        active = window
    }

    @discardableResult
    mutating func recordDrawablePresented(
        time: Double,
        fence: MPVPresentationFence,
        at now: Double? = nil,
        autoFinish: Bool = false
    ) -> MPVPresentationWindowSummary? {
        guard var window = active, window.fence == fence else { return nil }
        if let now {
            let elapsed = now - window.startedAt
            if autoFinish ? (elapsed >= Self.maxWindowDurationSeconds) : (elapsed > Self.maxWindowDurationSeconds) {
                return autoFinish ? finish(at: now) : nil
            }
        }
        guard window.activity.isActiveForGapSampling else {
            window.lastDrawablePresentedTime = nil
            active = window
            return nil
        }
        guard time.isFinite, time > 0 else {
            window.unpresentedCount += 1
            active = window
            return nil
        }
        if let last = window.lastDrawablePresentedTime {
            guard time > last else {
                window.nonMonotonicCount += 1
                active = window
                return nil
            }
            if window.intervalsMs.count < Self.maxIntervals {
                window.intervalsMs.append((time - last) * 1000.0)
            }
        }
        window.lastDrawablePresentedTime = time
        window.drawablePresentCount += 1
        active = window
        if autoFinish, window.intervalsMs.count >= Self.maxIntervals {
            return finish(at: now ?? window.startedAt)
        }
        return nil
    }

    /// Records an independently verified video frame PTS advance. Never inferred from drawable presents.
    mutating func recordVideoPTS(_ pts: Double, fence: MPVPresentationFence) {
        guard var window = active, window.fence == fence else { return }
        guard window.activity.isActiveForGapSampling, pts.isFinite, pts >= 0 else { return }
        window.hasVerifiedVideoPTS = true
        if let last = window.lastVerifiedVideoPTS {
            if pts > last {
                window.distinctVideoPTSCount += 1
                window.lastVerifiedVideoPTS = pts
            }
        } else {
            window.distinctVideoPTSCount = 1
            window.lastVerifiedVideoPTS = pts
        }
        active = window
    }

    /// Records mpv `time-pos` / `playback-time` progress proxy separately from drawable presentation time.
    mutating func recordTimePosProxy(_ timePos: Double, fence: MPVPresentationFence) {
        guard var window = active, window.fence == fence else { return }
        guard window.activity.isActiveForGapSampling, timePos.isFinite, timePos >= 0 else { return }
        if window.firstTimePosProxy == nil {
            window.firstTimePosProxy = timePos
        }
        window.lastTimePosProxy = timePos
        active = window
    }

    mutating func cancel() {
        active = nil
    }

    mutating func finish(at now: Double) -> MPVPresentationWindowSummary? {
        guard let window = active else { return nil }
        active = nil
        let rawDurationSeconds = max(0, now - window.startedAt)
        let boundedDurationSeconds = min(rawDurationSeconds, Self.maxWindowDurationSeconds)
        let sorted = window.intervalsMs.sorted()
        func percentile(_ fraction: Double) -> Double? {
            guard !sorted.isEmpty else { return nil }
            let index = max(0, min(sorted.count - 1, Int(ceil(Double(sorted.count) * fraction)) - 1))
            return sorted[index]
        }
        let ge40 = sorted.count { $0 >= 40.0 - 0.000001 }
        let ge60 = sorted.count { $0 >= 60.0 - 0.000001 }
        let proxyDelta: Double? = if let first = window.firstTimePosProxy, let last = window.lastTimePosProxy {
            last - first
        } else {
            nil
        }
        let evidenceKind: MPVPresentationEvidenceKind
        if window.drawablePresentCount > 0 {
            evidenceKind = .drawablePresentedTime
        } else if window.hasVerifiedVideoPTS {
            evidenceKind = .verifiedVideoPTS
        } else if proxyDelta != nil {
            evidenceKind = .mpvTimePosProxy
        } else {
            evidenceKind = .unavailable
        }
        return MPVPresentationWindowSummary(
            trigger: window.trigger,
            fence: window.fence,
            windowDurationMs: boundedDurationSeconds * 1000.0,
            evidenceKind: evidenceKind,
            drawablePresentCount: window.drawablePresentCount,
            distinctVideoPTSCount: window.hasVerifiedVideoPTS ? window.distinctVideoPTSCount : nil,
            timePosProxyDeltaSeconds: proxyDelta,
            intervalCount: sorted.count,
            unpresentedCount: window.unpresentedCount,
            nonMonotonicCount: window.nonMonotonicCount,
            p50Ms: percentile(0.50),
            p95Ms: percentile(0.95),
            maxMs: sorted.last,
            ge40MsCount: ge40,
            ge60MsCount: ge60,
            excludedInactiveTransitions: window.excludedInactiveTransitions)
    }
}
