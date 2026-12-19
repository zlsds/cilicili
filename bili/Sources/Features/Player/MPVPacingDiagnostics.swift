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
