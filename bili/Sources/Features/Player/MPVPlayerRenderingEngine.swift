import AVFoundation
import AVKit
import Foundation
import OSLog
import QuartzCore
import SwiftUI
import Synchronization
import UIKit
import os

#if canImport(Libmpv)
    import Libmpv
    // cili_* C ABI wrappers live in the shared MPVSharedCommands.swift (MPVNativeSpeedABI).
#endif

// MARK: - Pure Configuration Helpers

nonisolated struct MPVVideoAspectConfiguration: Equatable, Sendable {
    let keepAspect: Bool
    let panscan: Double
}

// MPVSpeedGenerationState and MPVFrameDropPolicy moved to the shared MPVSharedCommands.swift.

nonisolated enum MPVGPUNextEfficiencyPolicy {
    /// Lightweight `vo=gpu-next` scaling/post-processing options to cut GPU/thermal load
    /// during 4K-to-phone downscaling at 90-120 fps while keeping native MoltenVK HDR/EDR intact.
    static let startupOptions: [(String, String)] = [
        ("scale", "bilinear"),
        ("dscale", "bilinear"),
        ("cscale", "bilinear"),
        ("dither", "no"),
        ("deband", "no"),
        ("correct-downscaling", "no"),
        ("sigmoid-upscaling", "no"),
    ]
}

nonisolated struct MPVDisplaySyncPolicy {
    /// Keep the audio clock as master — validated across `Libmpv-v4` / `cili_speed_cmd`
    /// and immune to Low Power Mode / Limit Frame Rate / thermal refresh drops.
    static let videoSync = "audio"

    /// Leave `display-fps-override` at `"0"` (mpv automatic) instead of freezing it
    /// to `UIScreen.maximumFramesPerSecond` (which reports 120 Hz even when capped at 60 Hz).
    static func displayFPSOverride(maximumFramesPerSecond _: Int) -> String {
        "0"
    }
}

/// Real MPV frame/cache sample read on demand during bounded anomaly/stall windows.
nonisolated struct MPVTelemetrySample: Equatable, Sendable {
    let frameDropCount: Int64?
    let decoderFrameDropCount: Int64?
    let voDelayedFrameCount: Int64?
    let demuxerCacheDuration: Double?
    let playbackTime: Double?

    static let empty = MPVTelemetrySample(
        frameDropCount: nil,
        decoderFrameDropCount: nil,
        voDelayedFrameCount: nil,
        demuxerCacheDuration: nil,
        playbackTime: nil)
}

/// Tracks `paused-for-cache` true->false (and terminal stop/unload) transitions, emitting a
/// summary ONLY when the stall lasted `>= 150ms`.
nonisolated struct MPVStallSummaryTracker: Sendable {
    static let minimumDurationMs: Double = 150.0
    private(set) var activeStallStartAt: CFTimeInterval?

    mutating func transition(isPausedForCache: Bool, at now: CFTimeInterval) -> Double? {
        if isPausedForCache {
            if activeStallStartAt == nil {
                activeStallStartAt = now
            }
            return nil
        }
        guard let start = activeStallStartAt else { return nil }
        activeStallStartAt = nil
        let durationMs = max(0, (now - start) * 1_000)
        return durationMs >= Self.minimumDurationMs ? durationMs : nil
    }

    mutating func finishIfActive(at now: CFTimeInterval) -> Double? {
        transition(isPausedForCache: false, at: now)
    }

    mutating func reset() {
        activeStallStartAt = nil
    }

    static func formatSummary(
        durationMs: Double,
        cacheAheadSeconds: Double?,
        rate: Double,
        audioState: String,
        mode: String,
        originHost: String?,
        sample: MPVTelemetrySample,
        terminalReason: String? = nil
    ) -> String {
        let cacheLabel = cacheAheadSeconds.flatMap { $0.isFinite && $0 >= 0 ? String(format: "%.2fs", $0) : nil } ?? "-"
        let rateLabel = String(format: "%.2f", rate)
        let originLabel = MPVStableVideoRangeRelay.strictCDNHostLabel(for: originHost)
        let fd = sample.frameDropCount.map(String.init) ?? "-"
        let dfd = sample.decoderFrameDropCount.map(String.init) ?? "-"
        let vd = sample.voDelayedFrameCount.map(String.init) ?? "-"
        var line = "mpvCacheStall durationMs=\(Int(durationMs.rounded())) cacheAhead=\(cacheLabel) rate=\(rateLabel) audioState=\(audioState) mode=\(mode) origin=\(originLabel) frameDrop=\(fd) decoderFrameDrop=\(dfd) voDelayed=\(vd)"
        if let terminalReason {
            line += " reason=\(terminalReason)"
        }
        return line
    }
}

/// Bounded 2-second telemetry sampling window armed only by cache stalls or playback-rate changes.
/// Coalesces overlapping triggers and never runs continuously.
nonisolated struct MPVBoundedTelemetryWindow: Sendable {
    static let windowDurationSeconds: TimeInterval = 2.0
    static let maxSamples: Int = 4
    static let sampleOffsetsSeconds: [TimeInterval] = [0.5, 1.0, 1.5, 2.0]

    private(set) var isActive = false
    private(set) var trigger = ""
    private(set) var generation = 0
    private(set) var startedAt: CFTimeInterval = 0
    private(set) var baseline: MPVTelemetrySample?
    private(set) var samples: [MPVTelemetrySample] = []

    @discardableResult
    mutating func arm(
        trigger: String,
        generation: Int,
        at now: CFTimeInterval,
        baseline: MPVTelemetrySample? = nil
    ) -> Bool {
        if isActive, self.generation == generation, (now - startedAt) < Self.windowDurationSeconds {
            return false
        }
        self.isActive = true
        self.trigger = trigger
        self.generation = generation
        self.startedAt = now
        self.baseline = baseline
        self.samples = []
        return true
    }

    mutating func recordSample(
        _ sample: MPVTelemetrySample,
        generation: Int,
        at now: CFTimeInterval,
        rate: Double,
        mode: String,
        originHost: String?
    ) -> String? {
        guard isActive, self.generation == generation else { return nil }
        samples.append(sample)
        guard samples.count >= Self.maxSamples || (now - startedAt) >= Self.windowDurationSeconds else {
            return nil
        }
        return finish(at: now, rate: rate, mode: mode, originHost: originHost)
    }

    mutating func finish(
        at now: CFTimeInterval,
        rate: Double,
        mode: String,
        originHost: String?
    ) -> String? {
        guard isActive else { return nil }
        let capturedTrigger = trigger
        let capturedSamples = samples
        let capturedBaseline = baseline
        let elapsedMs = Int(max(0, (now - startedAt) * 1_000).rounded())
        cancel()
        guard let last = capturedSamples.last else { return nil }
        let first = capturedBaseline ?? capturedSamples.first
        let ptDelta: String = {
            guard let startPT = first?.playbackTime, let endPT = last.playbackTime,
                  startPT.isFinite, endPT.isFinite
            else { return "-" }
            return String(format: "%.2fs", endPT - startPT)
        }()
        let cacheLabel = last.demuxerCacheDuration.flatMap { $0.isFinite && $0 >= 0 ? String(format: "%.2fs", $0) : nil } ?? "-"
        let fdLabel = last.frameDropCount.map(String.init) ?? "-"
        let fdDelta: String = {
            guard let startFD = first?.frameDropCount, let endFD = last.frameDropCount else { return "-" }
            return String(endFD - startFD)
        }()
        let dfdLabel = last.decoderFrameDropCount.map(String.init) ?? "-"
        let vdLabel = last.voDelayedFrameCount.map(String.init) ?? "-"
        let originLabel = MPVStableVideoRangeRelay.strictCDNHostLabel(for: originHost)
        return "mpvAnomalySample trigger=\(capturedTrigger) samples=\(capturedSamples.count) windowMs=\(elapsedMs) ptDelta=\(ptDelta) cacheAhead=\(cacheLabel) frameDrop=\(fdLabel) frameDropDelta=\(fdDelta) decoderFrameDrop=\(dfdLabel) voDelayed=\(vdLabel) rate=\(String(format: "%.2f", rate)) mode=\(mode) origin=\(originLabel)"
    }

    mutating func cancel() {
        isActive = false
        trigger = ""
        generation = 0
        startedAt = 0
        baseline = nil
        samples.removeAll(keepingCapacity: false)
    }
}

/// Process-wide registry of MPV runtimes currently draining asynchronously via `shutdownAsync`.
/// Ensures `UIApplication.didEnterBackgroundNotification` synchronously drains any in-flight
/// Metal/MoltenVK teardown even if the owning `MPVPlayerRenderingEngine` was already deallocated.
@MainActor
final class MPVDrainingRuntimeRegistry {
    static let shared = MPVDrainingRuntimeRegistry()

    private enum Entry {
        case synchronous(@MainActor () -> Void)
        case asynchronous(@MainActor (@escaping @Sendable () -> Void) -> Void)
    }

    private var entries: [UUID: Entry] = [:]
    private nonisolated(unsafe) let notificationCenter: NotificationCenter
    private nonisolated(unsafe) var backgroundObserver: NSObjectProtocol?

    init(notificationCenter: NotificationCenter = .default) {
        self.notificationCenter = notificationCenter
        self.backgroundObserver = notificationCenter.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.suspendAllSynchronously()
            }
        }
    }

    deinit {
        if let backgroundObserver {
            notificationCenter.removeObserver(backgroundObserver)
        }
    }

    var count: Int { entries.count }

    @discardableResult
    func register(suspendSynchronously: @escaping @MainActor () -> Void) -> UUID {
        let token = UUID()
        entries[token] = .synchronous(suspendSynchronously)
        return token
    }

    @discardableResult
    func register(suspendAsync: @escaping @MainActor (@escaping @Sendable () -> Void) -> Void) -> UUID {
        let token = UUID()
        entries[token] = .asynchronous(suspendAsync)
        return token
    }

    func unregister(_ token: UUID) {
        entries.removeValue(forKey: token)
    }

    func suspendAllSynchronously(timeoutSeconds: TimeInterval = 0.5) {
        let snapshot = Array(entries.values)
        guard !snapshot.isEmpty else { return }
        let group = DispatchGroup()
        var hasAsync = false
        for entry in snapshot {
            switch entry {
            case .synchronous(let suspend):
                suspend()
            case .asynchronous(let suspendAsync):
                hasAsync = true
                group.enter()
                let completed = OSAllocatedUnfairLock(initialState: false)
                suspendAsync {
                    let shouldLeave = completed.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldLeave { group.leave() }
                }
            }
        }
        if hasAsync {
            _ = group.wait(timeout: .now() + max(0.05, timeoutSeconds))
        }
    }
}

/// Thread-safe async barrier tracking in-flight `shutdownAsync` work across all MPV runtimes.
/// Ensures a subsequent `prepare()` never initializes a new MoltenVK `MPVRuntime` until every
/// prior runtime has finished `mpv_terminate_destroy`, without blocking the MainActor.
nonisolated final class MPVRuntimeDrainCoordinator: @unchecked Sendable {
    static let shared = MPVRuntimeDrainCoordinator()

    private struct State {
        var activeTokens = Set<UUID>()
        var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
        var allDrainsCompletedObservers: [UUID: @Sendable () -> Void] = [:]
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    var activeDrainCount: Int {
        lock.withLock { $0.activeTokens.count }
    }

    @discardableResult
    func addAllDrainsCompletedObserver(_ observer: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        lock.withLock { state in
            state.allDrainsCompletedObservers[id] = observer
        }
        return id
    }

    func removeAllDrainsCompletedObserver(_ id: UUID) {
        lock.withLock { state in
            state.allDrainsCompletedObservers.removeValue(forKey: id)
        }
    }

    @discardableResult
    func beginDrain() -> UUID {
        let token = UUID()
        lock.withLock { state in
            state.activeTokens.insert(token)
        }
        return token
    }

    func endDrain(_ token: UUID) {
        let (waitersToResume, observersToNotify): ([CheckedContinuation<Void, Never>], [@Sendable () -> Void]) = lock.withLock { state in
            guard state.activeTokens.remove(token) != nil, state.activeTokens.isEmpty else {
                return ([], [])
            }
            let waiters = Array(state.waiters.values)
            state.waiters.removeAll(keepingCapacity: false)
            let observers = Array(state.allDrainsCompletedObservers.values)
            return (waiters, observers)
        }
        for waiter in waitersToResume {
            waiter.resume()
        }
        for observer in observersToNotify {
            observer()
        }
    }

    /// Awaits completion of all currently active drains without blocking the caller's actor.
    /// Returns immediately when no drains are active or when the current task is cancelled.
    func waitForAllDrains() async {
        guard activeDrainCount > 0 else { return }
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let shouldResumeImmediately: Bool = lock.withLock { state in
                    if state.activeTokens.isEmpty || Task.isCancelled {
                        return true
                    }
                    state.waiters[waiterID] = continuation
                    return false
                }
                if shouldResumeImmediately {
                    continuation.resume()
                }
            }
        } onCancel: {
            let waiterToResume: CheckedContinuation<Void, Never>? = lock.withLock { state in
                state.waiters.removeValue(forKey: waiterID)
            }
            waiterToResume?.resume()
        }
    }
}

nonisolated struct MPVAutoRateBenchConfig: Sendable {
    struct Step: Sendable {
        let rate: Double
        let seconds: Double
    }

    let steps: [Step]
    let startSeconds: Double?
    let tag: String

    static func fromArguments(_ args: [String] = ProcessInfo.processInfo.arguments) -> MPVAutoRateBenchConfig? {
        func value(after flag: String) -> String? {
            guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
            return args[idx + 1]
        }
        guard let rawSteps = value(after: "--diag-auto-rates") else { return nil }
        let steps: [Step] = rawSteps.split(separator: ",").compactMap { entry in
            let parts = entry.split(separator: ":")
            guard parts.count == 2,
                  let rate = Double(parts[0]), rate.isFinite, rate > 0, rate <= 4,
                  let seconds = Double(parts[1]), seconds.isFinite, seconds >= 1, seconds <= 60 else { return nil }
            return Step(rate: rate, seconds: seconds)
        }
        guard !steps.isEmpty else { return nil }
        let startSeconds = value(after: "--diag-auto-seek").flatMap(Double.init).flatMap { $0 >= 0 && $0.isFinite ? $0 : nil }
        let tag = value(after: "--diag-auto-tag") ?? "bench"
        return MPVAutoRateBenchConfig(steps: steps, startSeconds: startSeconds, tag: tag)
    }
}

nonisolated enum MPVAudioRouteChangePolicy {
    static func isRouteChangingReason(_ reason: AVAudioSession.RouteChangeReason) -> Bool {
        switch reason {
        case .newDeviceAvailable, .oldDeviceUnavailable, .override,
             .routeConfigurationChange, .noSuitableRouteForCategory, .wakeFromSleep:
            return true
        default:
            return false
        }
    }

    static func shouldRevalidate(
        reason: AVAudioSession.RouteChangeReason,
        previousSignature: String?,
        currentSignature: String
    ) -> Bool {
        guard isRouteChangingReason(reason) else { return false }
        guard let previousSignature else { return true }
        return previousSignature != currentSignature
    }
}

// MARK: - Metal Surface & MoltenVK Workarounds

nonisolated private final class WeakMPVMetalLayerBox: @unchecked Sendable {
    weak var layer: MPVMetalLayer?
    init(_ layer: MPVMetalLayer) { self.layer = layer }
}

/// CAMetalLayer subclass carrying MoltenVK/libmpv iOS workarounds:
/// 1. Reject `<= 1` drawable dimensions to avoid MoltenVK 1x1 swapchain flicker (`mpv#13651`).
/// 2. Marshal `wantsExtendedDynamicRangeContent` mutations onto the main thread so
///    `target-colorspace-hint` EDR toggles from libmpv's render thread succeed reliably.
/// Lock-protected arming gate for early-registered `.startupTap` presentation callbacks.
/// Installed on `MPVMetalLayer` as soon as `tapAttempt` is bound so drawables acquired
/// via `nextDrawable()` shortly before `videoAdvanceMs` already carry `addPresentedHandler`.
/// Before `arm(...)` is called (`armedAt == nil`), callbacks return immediately without
/// consuming `claimed`. Once armed, only the first physical presentation satisfying
/// `StartupDrawableQualification.acceptsDrawable(presentedAt:armedAt:observedAt:)` claims.
nonisolated final class MPVStartupTapPresentationGate: @unchecked Sendable {
    struct ArmedContext: Sendable {
        let intent: StartupTapIntent
        let attempt: UUID
        let armedAt: CFTimeInterval
        let generation: Int
        let seek: UInt64
        let runtimeSeekEpoch: UInt64
        let nativeAt: CFTimeInterval
        let observationSource: String
    }
    struct Claim: Sendable {
        let context: ArmedContext
        let presentedAt: CFTimeInterval
        let observedAt: CFTimeInterval
    }
    private struct State: Sendable {
        var armed: ArmedContext?
        var claimed = false
        var invalidated = false
    }

    let attempt: UUID
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(attempt: UUID) {
        self.attempt = attempt
    }

    @discardableResult
    func arm(
        intent: StartupTapIntent,
        armedAt: CFTimeInterval,
        generation: Int,
        seek: UInt64,
        runtimeSeekEpoch: UInt64,
        nativeAt: CFTimeInterval,
        observationSource: String
    ) -> Bool {
        state.withLockUnchecked { s in
            guard !s.invalidated, !s.claimed, s.armed == nil else { return false }
            s.armed = ArmedContext(
                intent: intent,
                attempt: attempt,
                armedAt: armedAt,
                generation: generation,
                seek: seek,
                runtimeSeekEpoch: runtimeSeekEpoch,
                nativeAt: nativeAt,
                observationSource: observationSource)
            return true
        }
    }

    func evaluatePresentation(
        presentedAt: CFTimeInterval,
        observedAt: CFTimeInterval = CACurrentMediaTime()
    ) -> Claim? {
        state.withLockUnchecked { s in
            guard !s.invalidated, !s.claimed, let armed = s.armed else { return nil }
            guard StartupDrawableQualification.acceptsDrawable(
                presentedAt: presentedAt,
                armedAt: armed.armedAt,
                observedAt: observedAt)
            else { return nil }
            s.claimed = true
            return Claim(context: armed, presentedAt: presentedAt, observedAt: observedAt)
        }
    }

    func invalidate() {
        state.withLockUnchecked { s in
            s.invalidated = true
            s.armed = nil
        }
    }

    var isArmed: Bool { state.withLockUnchecked { $0.armed != nil && !$0.invalidated } }
    var isClaimed: Bool { state.withLockUnchecked { $0.claimed } }
    var isInvalidated: Bool { state.withLockUnchecked { $0.invalidated } }
}

nonisolated final class MPVMetalLayer: CAMetalLayer {
    enum PresentationSlot: Int, CaseIterable, Sendable {
        case diagnostics = 0
        case windowTracker = 1
        case startupTap = 2
    }

    private typealias Presentation = @Sendable (Double) -> Void
    private typealias WindowPresentation = @Sendable (Double, Double) -> Void
    private struct SlotEntry {
        var owner: ObjectIdentifier
        var handler: Presentation
    }
    private struct WindowSlotEntry {
        var owner: ObjectIdentifier
        var token: UInt64
        var handler: WindowPresentation
    }
    private struct PresentationSlots {
        var diagnostics: SlotEntry?
        var windowTracker: WindowSlotEntry?
        var startupTap: SlotEntry?
        var hasAny: Bool { diagnostics != nil || windowTracker != nil || startupTap != nil }
        var activeCount: Int { (diagnostics != nil ? 1 : 0) + (windowTracker != nil ? 1 : 0) + (startupTap != nil ? 1 : 0) }
    }

    private let hasPresentationHandler = Atomic<Bool>(false)
    private let presentation = OSAllocatedUnfairLock<PresentationSlots>(initialState: PresentationSlots())

    fileprivate func setPresentationHandler(
        owner: ObjectIdentifier,
        handler: (@Sendable (Double) -> Void)?
    ) {
        setPresentationHandler(slot: .diagnostics, owner: owner, handler: handler)
    }

    func setWindowPresentationHandler(
        owner: ObjectIdentifier,
        token: UInt64 = 0,
        handler: (@Sendable (Double, Double) -> Void)?
    ) {
        presentation.withLockUnchecked { slots in
            if let handler {
                slots.windowTracker = WindowSlotEntry(owner: owner, token: token, handler: handler)
            } else {
                guard let current = slots.windowTracker, current.owner == owner,
                      token == 0 || current.token == token else { return }
                slots.windowTracker = nil
            }
            hasPresentationHandler.store(slots.hasAny, ordering: .releasing)
        }
    }

    func clearWindowPresentationHandler(owner: ObjectIdentifier, token: UInt64) {
        setWindowPresentationHandler(owner: owner, token: token, handler: nil)
    }

    func isWindowPresentationHandlerCurrent(owner: ObjectIdentifier, token: UInt64) -> Bool {
        presentation.withLockUnchecked { slots in
            guard let current = slots.windowTracker else { return false }
            return current.owner == owner && current.token == token
        }
    }

    func setPresentationHandler(
        slot: PresentationSlot,
        owner: ObjectIdentifier,
        handler: (@Sendable (Double) -> Void)?
    ) {
        presentation.withLockUnchecked { slots in
            switch slot {
            case .diagnostics:
                // An older runtime can finish shutdown after this layer has been reused.
                guard handler != nil || slots.diagnostics?.owner == owner else { return }
                slots.diagnostics = handler.map { SlotEntry(owner: owner, handler: $0) }
            case .startupTap:
                guard handler != nil || slots.startupTap?.owner == owner else { return }
                slots.startupTap = handler.map { SlotEntry(owner: owner, handler: $0) }
            case .windowTracker:
                guard handler != nil || slots.windowTracker?.owner == owner else { return }
                slots.windowTracker = handler.map { wrapped in
                    WindowSlotEntry(owner: owner, token: 0) { time, _ in wrapped(time) }
                }
            }
            hasPresentationHandler.store(slots.hasAny, ordering: .releasing)
        }
    }

    var activePresentationSlotCount: Int {
        presentation.withLockUnchecked { $0.activeCount }
    }

    #if DEBUG
        func debugWindowPresentationHandler() -> (@Sendable (Double, Double) -> Void)? {
            presentation.withLockUnchecked { $0.windowTracker?.handler }
        }

        func debugStartupTapPresentationHandler() -> (@Sendable (Double) -> Void)? {
            presentation.withLockUnchecked { $0.startupTap?.handler }
        }

        @discardableResult
        func debugInvokeStartupTapPresentationHandler(presentedTime: Double) -> Bool {
            guard let handler = debugStartupTapPresentationHandler() else { return false }
            handler(presentedTime)
            return true
        }
    #endif

    // The simulator SDK omits both addPresentedHandler and presentedTime.
    #if !targetEnvironment(simulator)
        override func nextDrawable() -> CAMetalDrawable? {
            let drawable = super.nextDrawable()
            if hasPresentationHandler.load(ordering: .acquiring) {
                let handlers: (Presentation?, WindowSlotEntry?, Presentation?) = presentation.withLockUnchecked {
                    ($0.diagnostics?.handler, $0.windowTracker, $0.startupTap?.handler)
                }
                if handlers.0 != nil || handlers.1 != nil || handlers.2 != nil {
                    drawable?.addPresentedHandler { [weak self] presented in
                        let time = presented.presentedTime
                        let observedAt = CACurrentMediaTime()
                        handlers.0?(time)
                        handlers.2?(time)
                        if let windowEntry = handlers.1,
                           let layer = self,
                           layer.isWindowPresentationHandlerCurrent(
                               owner: windowEntry.owner,
                               token: windowEntry.token)
                        {
                            windowEntry.handler(time, observedAt)
                        }
                    }
                }
            }
            return drawable
        }
    #endif

    // A drawable rendered for the previous bounds can survive the fullscreen handoff.
    // MoltenVK may request .resize again on swapchain creation. Never stretch that
    // old canvas; mpv still applies the selected video aspect inside each new drawable.
    override var contentsGravity: CALayerContentsGravity {
        get { super.contentsGravity }
        set { super.contentsGravity = newValue == .resize ? .resizeAspect : newValue }
    }

    override var drawableSize: CGSize {
        get { super.drawableSize }
        set {
            guard newValue.width.isFinite, newValue.height.isFinite,
                  Int(newValue.width) > 1, Int(newValue.height) > 1
            else { return }
            super.drawableSize = newValue
        }
    }

    override var wantsExtendedDynamicRangeContent: Bool {
        get { super.wantsExtendedDynamicRangeContent }
        set {
            if Thread.isMainThread {
                super.wantsExtendedDynamicRangeContent = newValue
            } else {
                let box = WeakMPVMetalLayerBox(self)
                let value = newValue
                DispatchQueue.main.async {
                    box.layer?.applyExtendedDynamicRangeContentOnMain(value)
                }
            }
        }
    }

    private func applyExtendedDynamicRangeContentOnMain(_ value: Bool) {
        super.wantsExtendedDynamicRangeContent = value
    }
}

@MainActor final class MPVMetalHostView: UIView {
    override class var layerClass: AnyClass { MPVMetalLayer.self }

    var onDrawableSizeChanged: ((CGSize) -> Void)?
    var onWindowChanged: (() -> Void)?
    /// Defers `CAMetalLayer.drawableSize` mutation and MoltenVK swapchain recreation during active
    /// 120Hz interactive vertical video drag/spring transitions; commits cleanly on settle.
    var defersDrawableSizeReconfiguration = false {
        didSet {
            guard oldValue != defersDrawableSizeReconfiguration, !defersDrawableSizeReconfiguration else { return }
            syncMetalLayerGeometry()
        }
    }

    var metalLayer: MPVMetalLayer {
        // Guaranteed by `layerClass`.
        layer as! MPVMetalLayer
    }

    var currentDrawablePixelSize: CGSize {
        metalLayer.drawableSize
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        configureView()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureView()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        syncMetalLayerGeometry()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        syncMetalLayerGeometry()
        if window != nil {
            onWindowChanged?()
        }
    }

    func syncMetalLayerGeometry() {
        let scale = resolvedDisplayScale
        var changedDrawableSize: CGSize?
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if contentScaleFactor != scale {
            contentScaleFactor = scale
        }
        metalLayer.contentsScale = scale
        if !defersDrawableSizeReconfiguration, bounds.width > 1, bounds.height > 1 {
            let targetDrawableSize = CGSize(
                width: trunc(bounds.width * scale),
                height: trunc(bounds.height * scale))
            if Int(targetDrawableSize.width) > 1, Int(targetDrawableSize.height) > 1 {
                let currentSize = metalLayer.drawableSize
                if abs(currentSize.width - targetDrawableSize.width) > 0.5
                    || abs(currentSize.height - targetDrawableSize.height) > 0.5
                {
                    metalLayer.drawableSize = targetDrawableSize
                    changedDrawableSize = targetDrawableSize
                }
            }
        }
        CATransaction.commit()
        if let changedDrawableSize {
            onDrawableSizeChanged?(changedDrawableSize)
        }
    }

    private func configureView() {
        backgroundColor = .black
        clipsToBounds = true
        isUserInteractionEnabled = false
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        let scale = resolvedDisplayScale
        contentScaleFactor = scale
        metalLayer.contentsScale = scale
        metalLayer.contentsGravity = .resizeAspect
        metalLayer.framebufferOnly = true
        // Keep the drawable queue bounded and let CoreAnimation present on the
        // display clock without transaction-induced batching.
        metalLayer.maximumDrawableCount = 3
        metalLayer.presentsWithTransaction = false
        metalLayer.backgroundColor = UIColor.black.cgColor
        syncMetalLayerGeometry()
    }

    private var resolvedDisplayScale: CGFloat {
        if let scale = window?.windowScene?.screen.nativeScale, scale > 0 { return scale }
        let traitScale = traitCollection.displayScale
        if traitScale > 0 { return traitScale }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let activeScale = scenes.first(where: { $0.activationState == .foregroundActive })?.screen.nativeScale,
           activeScale > 0
        {
            return activeScale
        }
        if let fallbackScale = scenes.first?.screen.nativeScale, fallbackScale > 0 { return fallbackScale }
        return 3.0
    }
}

// MARK: - libmpv Runtime Event & Bridge

// The MPV property return is not the audio transition or a presented video frame.
nonisolated struct MPVTemporaryRateEdgeTrace: Sendable {
    let fromRate, toRate: Double
    let enqueueTime: CFTimeInterval
    let cachePausedAtEnqueue: Bool

    func message(setBeganAt: CFTimeInterval, setReturnedAt: CFTimeInterval, status: Int32) -> String {
        func monotonicMilliseconds(_ time: CFTimeInterval) -> String {
            String(format: "%.3f", time * 1_000)
        }
        return [
            "event=mpvTemporaryRateEdge",
            "fromRate=\(fromRate)", "toRate=\(toRate)",
            "enqueueMonoMs=\(monotonicMilliseconds(enqueueTime))",
            "setBeginMonoMs=\(monotonicMilliseconds(setBeganAt))",
            "setReturnMonoMs=\(monotonicMilliseconds(setReturnedAt))",
            "setStatus=\(status)", "cachePausedAtEnqueue=\(cachePausedAtEnqueue)",
        ].joined(separator: " ")
    }
}

// Diagnostic classification only: never used by playback/host-avoidance policy.
nonisolated struct MPVAudioStartupEvidence: Equatable, Sendable {
    enum State:String,Sendable {case noCandidate,noTrack,filenameMissing,filenameMismatch,noSampleRate,ready}
    let selected,expectedPresent,observedPresent,exactMatch,sampleRateValid:Bool
    static func inspect(expected:String?,observed:String?,selected:Bool,sampleRate:Double?)->Self {
        Self(selected:selected,expectedPresent:expected != nil,observedPresent:observed?.isEmpty == false,
            exactMatch:expected != nil && expected==observed,sampleRateValid:sampleRate.map{$0.isFinite && $0>0} ?? false)
    }
    var state:State {
        if !expectedPresent{return .noCandidate}
        if !selected{return .noTrack}
        if !observedPresent{return .filenameMissing}
        if !exactMatch{return .filenameMismatch}
        if !sampleRateValid{return .noSampleRate}
        return .ready
    }
}

nonisolated struct MPVAudioStartupTrace:Sendable {
    let id=UUID()
    let generation:Int
    let seekEpoch:UInt64
    let loadAt:CFTimeInterval
    private(set) var fileLoadedAt:CFTimeInterval?
    private(set) var readyAt:CFTimeInterval?
    private(set) var commandID:UInt64?
    private(set) var submittedAt:CFTimeInterval?
    init(generation:Int,seekEpoch:UInt64,loadAt:CFTimeInterval){
        self.generation=generation;self.seekEpoch=seekEpoch;self.loadAt=loadAt
    }
    func accepts(generation:Int,seekEpoch:UInt64,seekPending:Bool,now:CFTimeInterval)->Bool{
        generation==self.generation && seekEpoch==self.seekEpoch && !seekPending && now.isFinite && now>=loadAt && now-loadAt<=30
    }
    mutating func fileLoaded(at now:CFTimeInterval)->Bool{
        guard fileLoadedAt==nil,now.isFinite,now>=loadAt else{return false};fileLoadedAt=now;return true
    }
    mutating func markReady(at now:CFTimeInterval){if readyAt==nil,now.isFinite,now >= (fileLoadedAt ?? loadAt){readyAt=now}}
    mutating func submit(id:UInt64,at now:CFTimeInterval){if now.isFinite,now>=loadAt{commandID=id;submittedAt=now}}
    func ownsCommand(_ id:UInt64)->Bool{commandID==id}
    mutating func returned(id:UInt64){if ownsCommand(id){commandID=nil;submittedAt=nil}}
    static func milliseconds(from start:CFTimeInterval?,to end:CFTimeInterval)->String{
        guard let start,start.isFinite,end.isFinite,end>=start else{return "unknown"}
        return String(format:"%.1f",(end-start)*1_000)
    }
    func fields(at now:CFTimeInterval)->String{
        "attempt=\(id.uuidString) gen=\(generation) seekEpoch=\(seekEpoch) loadToMs=\(Self.milliseconds(from:loadAt,to:now)) fileToMs=\(Self.milliseconds(from:fileLoadedAt,to:now)) readyToMs=\(Self.milliseconds(from:readyAt,to:now))"
    }
}

nonisolated private enum MPVAudioRecoveryEvent: String, Sendable {
    case primaryReady, trying, attached, exhausted
}

nonisolated private struct MPVAudioRecoveryReport: Sendable, Equatable {
    let event: MPVAudioRecoveryEvent
    let host: String
    let audioHost: String?
    let reason: String?
    let nativeLoadToReadyMs,nativeFileToReadyMs:String?
    let nativeSeekEpoch:UInt64?
    let attemptReceipt:SharedAudioAttemptReceipt?
    let didUnpauseImmediately:Bool
    let referenceRetainedAudioToken:UUID?

    init(_ event: MPVAudioRecoveryEvent, url: String? = nil, reason: String? = nil,
         nativeLoadToReadyMs:String?=nil,nativeFileToReadyMs:String?=nil,nativeSeekEpoch:UInt64?=nil,attemptReceipt:SharedAudioAttemptReceipt?=nil,
         didUnpauseImmediately:Bool=false,referenceRetainedAudioToken:UUID?=nil) {
        self.event = event
        self.host = url.map { MPVDeclaredAutoRoutePlan.hostOnlyLabel($0) } ?? "unknown"
        self.audioHost = url.flatMap { raw in
            URL(string: raw)?.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().emptyToNil
        }
        self.reason = reason
        self.nativeLoadToReadyMs=nativeLoadToReadyMs
        self.nativeFileToReadyMs=nativeFileToReadyMs
        self.nativeSeekEpoch=nativeSeekEpoch
        self.attemptReceipt=attemptReceipt
        self.didUnpauseImmediately=didUnpauseImmediately
        self.referenceRetainedAudioToken=referenceRetainedAudioToken
    }
}

/// Actual demuxer seekable intervals are distinct from cache duration/end estimates.
nonisolated struct MPVDemuxerCacheObservation: Equatable, Sendable {
    let seekableRanges: [PlayerBufferedRange]?
    let cacheEnd: Double?
    let duration: Double?

    func containsPreviewTarget(_ time: TimeInterval) -> Bool {
        guard time.isFinite, time >= 0, let seekableRanges else { return false }
        // A preview cannot ask libmpv to fetch an unobserved gap. Preserve the
        // existing tail safety margin, but do not expand the observed head.
        return seekableRanges.contains { time >= $0.start && time <= $0.end - 0.1 }
    }

    /// Computes forward buffered seconds from the real seekable range covering `currentTime`.
    /// Returns `0` when `seekableRanges` is known but does not cover `currentTime`, falling back
    /// to `cacheEnd - safeCurrent` only when `seekableRanges == nil`.
    func bufferAheadSeconds(at currentTime: TimeInterval) -> Double? {
        let safeCurrent = currentTime.isFinite && currentTime >= 0 ? currentTime : 0
        if let seekableRanges {
            if let covering = seekableRanges.first(where: { safeCurrent >= $0.start && safeCurrent <= $0.end }) {
                return max(0, covering.end - safeCurrent)
            }
            return 0
        }
        if let cacheEnd, cacheEnd.isFinite, cacheEnd >= 0 {
            return max(0, cacheEnd - safeCurrent)
        }
        if let duration, duration.isFinite, duration >= 0 {
            return duration
        }
        return nil
    }
}

nonisolated struct MPVDemuxerCacheToken: Equatable, Sendable {
    let mediaGeneration: Int
    let seekGeneration: UInt64
    let cacheRevision: UInt64
}

nonisolated struct MPVPresentationWindowOwnerContext: Equatable, Sendable {
    let token: UInt64
    let metricsID: String
    let title: String
}

/// Owns the native authorization fence independently of the blocking speed/property API.
nonisolated final class MPVNativeUnpauseAuthorization: Sendable {
    nonisolated struct Ticket: Sendable {
        fileprivate let revision: UInt64
        fileprivate let generation: Int
    }
    private struct State {
        var revision: UInt64 = 0
        var generation = 0
        var permit: PlaybackAudioSessionPermit?
        var immediate = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func update(_ permit: PlaybackAudioSessionPermit?, immediate: Bool, generation: Int) {
        state.withLock {
            if $0.generation != generation || $0.permit !== permit {
                $0.revision &+= 1
            }
            $0.generation = generation
            $0.permit = permit
            $0.immediate = immediate
        }
    }

    func ticket(generation: Int, immediate: Bool) -> Ticket? {
        state.withLock {
            guard $0.generation == generation, $0.permit?.isValid == true,
                  !immediate || $0.immediate else { return nil }
            return Ticket(revision: $0.revision, generation: generation)
        }
    }

    /// Recheck immediately before the existing synchronous native unpause. Do
    /// not hold a main-visible lock across a potentially blocking libmpv call.
    func isCurrent(_ ticket: Ticket) -> Bool {
        state.withLock {
            $0.generation == ticket.generation && $0.revision == ticket.revision
                && $0.permit?.isValid == true
        }
    }

    // Only the existing immediate audio-ready optimization queues asynchronous
    // unpause. Do not extend it to ordinary playback: libmpv does not guarantee
    // async commands execute before a later synchronous pause/load.
    func submitImmediate(_ ticket: Ticket, _ enqueue: () -> Int32) -> Int32? {
        state.withLockUnchecked { state in
            guard state.generation == ticket.generation, state.revision == ticket.revision,
                  state.immediate, let permit = state.permit else { return nil }
            return permit.submitIfValid {
                state.immediate = false
                return enqueue()
            }
        }
    }
}

/// Monotonic handle lifetime fence protecting `queue`-thread operations against
/// pointer ABA when a destroyed libmpv handle address is immediately reused.
nonisolated struct MPVHandleIncarnationState: Equatable, Sendable {
    private(set) var incarnation: UInt64 = 0
    private(set) var activeAddress: UInt = 0

    mutating func markCreated(address: UInt) {
        incarnation &+= 1
        activeAddress = address
    }

    mutating func markDestroyed() {
        incarnation &+= 1
        activeAddress = 0
    }

    func matches(incarnation expectedIncarnation: UInt64, address expectedAddress: UInt) -> Bool {
        activeAddress != 0 && incarnation == expectedIncarnation && activeAddress == expectedAddress
    }
}

/// Correlates libmpv `MPV_EVENT_START_FILE` / `MPV_EVENT_END_FILE` `playlist_entry_id`
/// with the exact single-entry `playlist/0/id` queued by `loadfile ... replace`,
/// failing closed on cache observations whenever exact entry identity cannot be proven.
nonisolated struct MPVPlaylistLoadEpochState: Sendable {
    private(set) var highestPriorEntryID: Int64 = 0
    // Frozen before the current load: an unconfirmed START_FILE can advance the live watermark.
    private var priorEntryCeilingAtLoad: Int64 = 0
    private(set) var currentGeneration: Int = 0
    private(set) var expectedMediaPath: String?
    private(set) var expectedEntryID: Int64?
    private(set) var requiresStrictEntryFence: Bool = false
    private(set) var awaitingStartFile: Bool = false
    private(set) var activeEntryID: Int64?
    private(set) var loadedEntryID: Int64?
    private(set) var loadedGeneration: Int?

    mutating func beginLoad(
        generation: Int,
        expectedPath: String,
        priorEntryIDHint: Int64? = nil,
        requiresStrictEntryFence: Bool = false
    ) {
        highestPriorEntryID = max(
            highestPriorEntryID,
            expectedEntryID ?? 0,
            activeEntryID ?? 0,
            loadedEntryID ?? 0,
            priorEntryIDHint ?? 0)
        priorEntryCeilingAtLoad = highestPriorEntryID
        currentGeneration = generation
        expectedMediaPath = expectedPath.isEmpty ? nil : expectedPath
        expectedEntryID = nil
        self.requiresStrictEntryFence = requiresStrictEntryFence
        awaitingStartFile = true
        activeEntryID = nil
        loadedEntryID = nil
        loadedGeneration = nil
    }

    /// Captures the exact single-entry playlist ID immediately after `loadfile ... replace`.
    /// Fails closed (`expectedEntryID = nil`) if playlist count != 1 or ID cannot be proven strictly newer.
    @discardableResult
    mutating func confirmExpectedEntryID(playlistCount: Int64?, firstEntryID: Int64?) -> Bool {
        guard playlistCount == 1,
              let firstEntryID,
              firstEntryID > 0,
              firstEntryID > highestPriorEntryID
        else {
            expectedEntryID = nil
            activeEntryID = nil
            loadedEntryID = nil
            loadedGeneration = nil
            return false
        }
        expectedEntryID = firstEntryID
        return true
    }

    @discardableResult
    mutating func handleStartFile(playlistEntryID: Int64) -> Bool {
        guard playlistEntryID > 0,
              awaitingStartFile,
              let expected = expectedEntryID,
              playlistEntryID == expected
        else {
            if expectedEntryID == nil, playlistEntryID > 0 {
                highestPriorEntryID = max(highestPriorEntryID, playlistEntryID)
            }
            return false
        }
        activeEntryID = expected
        awaitingStartFile = false
        loadedEntryID = nil
        loadedGeneration = nil
        return true
    }

    /// Verifies that an incoming `MPV_EVENT_FILE_LOADED` belongs to the exact
    /// active load attempt (`currentGeneration`, confirmed `expectedEntryID`,
    /// matching `activeEntryID`, single-entry playlist, and expected path).
    func matchesCurrentEntry(
        generation: Int,
        observedPath: String?,
        playlistCount: Int64?,
        playingEntryID: Int64?
    ) -> Bool {
        guard currentGeneration == generation,
              !awaitingStartFile,
              let expected = expectedEntryID,
              activeEntryID == expected,
              playlistCount == 1,
              playingEntryID == expected,
              let expectedMediaPath,
              let observedPath,
              observedPath == expectedMediaPath
        else {
            return false
        }
        return true
    }

    /// Returns whether `MPV_EVENT_FILE_LOADED` should be delivered to playback/audio startup.
    /// Baseline launches (`requiresStrictEntryFence == false`) preserve 1153 delivery semantics;
    /// physically replaced attempts (`requiresStrictEntryFence == true`) fail closed unless
    /// `matchesCurrentEntry(...)` proves exact entry identity.
    func shouldDeliverFileLoaded(
        generation: Int,
        observedPath: String?,
        playlistCount: Int64?,
        playingEntryID: Int64?
    ) -> Bool {
        guard requiresStrictEntryFence else { return true }
        return matchesCurrentEntry(
            generation: generation,
            observedPath: observedPath,
            playlistCount: playlistCount,
            playingEntryID: playingEntryID)
    }

    mutating func handleFileLoaded(
        observedPath: String?,
        playlistCount: Int64?,
        playingEntryID: Int64?
    ) -> Bool {
        guard !awaitingStartFile,
              let expected = expectedEntryID,
              activeEntryID == expected,
              playlistCount == 1,
              playingEntryID == expected,
              let expectedMediaPath,
              let observedPath,
              observedPath == expectedMediaPath
        else {
            loadedEntryID = nil
            loadedGeneration = nil
            return false
        }
        loadedEntryID = expected
        loadedGeneration = currentGeneration
        return true
    }

    func matchesLiveSingleEntry(playlistCount: Int64?, playingEntryID: Int64?) -> Bool {
        guard playlistCount == 1,
              let expected = expectedEntryID,
              activeEntryID == expected,
              loadedEntryID == expected,
              loadedGeneration == currentGeneration,
              playingEntryID == expected
        else { return false }
        return true
    }

    func isPriorTerminalEvent(playlistEntryID id: Int64) -> Bool {
        id > 0 && (id <= priorEntryCeilingAtLoad || expectedEntryID.map { id < $0 } == true)
    }

    mutating func handleEndFile(playlistEntryID: Int64) -> Bool {
        if let expected = expectedEntryID {
            guard playlistEntryID == expected else { return false }
            highestPriorEntryID = max(highestPriorEntryID, expected)
            awaitingStartFile = false
            activeEntryID = nil
            loadedEntryID = nil
            loadedGeneration = nil
            return true
        }
        let isUnstartedOrUnknown = playlistEntryID > highestPriorEntryID || playlistEntryID <= 0
        if playlistEntryID > 0 {
            highestPriorEntryID = max(highestPriorEntryID, playlistEntryID)
        }
        guard isUnstartedOrUnknown else { return false }
        awaitingStartFile = false
        activeEntryID = nil
        loadedEntryID = nil
        loadedGeneration = nil
        return true
    }
}

/// Diagnostic-only, generation-owned wakeup. It does not re-enable normal
/// position callbacks or query mpv. One outstanding signal is enough because
/// the MainActor consumes the latest native observation, not a queued payload.
nonisolated struct MPVStartupTapPositionSignal: Sendable {
    let attempt: UUID
    let expiresAt: CFTimeInterval
    private(set) var observedAt: CFTimeInterval?
    private var lastSignaledAt: CFTimeInterval?
    private var pending = false

    static let minimumSignalInterval: CFTimeInterval = 0

    static func allowsTapMeasurement(resumeTime: TimeInterval, isAudioOnly: Bool, isLive: Bool, isFile: Bool) -> Bool {
        // Existing 1101 cohort: exclude resumed seeks, listening, live and local playback.
        resumeTime <= 0.25 && !isAudioOnly && !isLive && !isFile
    }

    init(attempt: UUID, expiresAt: CFTimeInterval) {
        self.attempt = attempt
        self.expiresAt = expiresAt
    }

    mutating func record(at time: CFTimeInterval) {
        guard time.isFinite, time >= 0, time < expiresAt,
              observedAt.map({ time > $0 }) ?? true else { return }
        observedAt = time
    }

    mutating func claim(now: CFTimeInterval) -> UUID? {
        guard !pending, let observedAt, now.isFinite, now >= observedAt, now < expiresAt,
              lastSignaledAt.map({ observedAt - $0 >= Self.minimumSignalInterval }) ?? true
        else { return nil }
        pending = true
        lastSignaledAt = observedAt
        return attempt
    }

    mutating func acknowledge(_ attempt: UUID) -> Bool {
        guard self.attempt == attempt, pending else { return false }
        pending = false
        return true
    }
}

/// Native-queue startup tap context carrying the lock-protected presentation gate so
/// `MPVRuntimeBridge` can arm `tapPresentationGate` immediately on the MPV native queue
/// the moment real `time-pos` progression is observed (without a MainActor hop).
nonisolated struct MPVNativeStartupTapContext: Sendable {
    let intent: StartupTapIntent
    let attempt: UUID
    let generation: Int
    let seek: UInt64
    let expiresAt: CFTimeInterval
    let gate: MPVStartupTapPresentationGate
}

nonisolated protocol MPVStandbyBridgeHandle: AnyObject, Sendable {
    var standbyInitState: MPVStandbyHandlePolicy.StandbyBridgeInitState { get }
    var didFailStandbyInit: Bool { get }
    func shutdownAsync(onMainCleanup: (@MainActor @Sendable () -> Void)?)
}

/// Pure policy for the 1-slot clean, URL-less / account-less standby `libmpv` handle pool.
/// Pre-warming `mpv_create` + static options + `mpv_initialize` off `@MainActor` removes
/// `prepareInitMs` (32–64 ms) from the critical startup path without carrying any URLs,
/// headers, cookies, credentials, or account state across sessions.
nonisolated enum MPVStandbyHandlePolicy {
    struct Config: Equatable, Sendable {
        let forceHardwareDecode: Bool
        let displayFPSOverride: String
        let prefersConservativePlayback: Bool

        func mismatchMask(against other: Config) -> String {
            var fields: [String] = []
            if forceHardwareDecode != other.forceHardwareDecode { fields.append("hwdec") }
            if displayFPSOverride != other.displayFPSOverride { fields.append("fps") }
            if prefersConservativePlayback != other.prefersConservativePlayback { fields.append("mem") }
            return fields.isEmpty ? "none" : fields.joined(separator: "+")
        }
    }

    enum TakeState: String, Equatable, Sendable {
        case ready
        case pending
        case miss
    }

    struct TakeTelemetry: Equatable, Sendable {
        let takeState: TakeState
        let missReason: String

        static let disabled = TakeTelemetry(takeState: .miss, missReason: "disabled")
    }

    enum StandbyBridgeInitState: Equatable, Sendable {
        case none
        case pending
        case ready
        case failed
    }

    static let maxIdleLifetimeSeconds: TimeInterval = 30.0
    static let postCloseWarmDelayNanoseconds: UInt64 = 350_000_000

    static func shouldWarm(
        isAppActive: Bool,
        enginePreference: PlaybackEnginePreference,
        isRunningUnitTests: Bool = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil,
        hasActivePlayer: Bool = false,
        activeDrainCount: Int = 0,
        pendingStandbyShutdownCount: Int = 0
    ) -> Bool {
        guard isAppActive, !isRunningUnitTests, !hasActivePlayer,
              activeDrainCount == 0, pendingStandbyShutdownCount == 0
        else { return false }
        return enginePreference == .mpv
    }

    static func adoptionFailureReason(
        entryConfig: Config,
        requestedConfig: Config,
        createdAt: CFTimeInterval,
        now: CFTimeInterval,
        didFailInit: Bool
    ) -> String? {
        if didFailInit { return "initFailed" }
        if entryConfig != requestedConfig {
            return "configMismatch:\(entryConfig.mismatchMask(against: requestedConfig))"
        }
        guard createdAt.isFinite, now.isFinite, now >= createdAt,
              (now - createdAt) <= maxIdleLifetimeSeconds
        else {
            return "expired"
        }
        return nil
    }

    static func canAdopt(
        entryConfig: Config,
        requestedConfig: Config,
        createdAt: CFTimeInterval,
        now: CFTimeInterval,
        didFailInit: Bool
    ) -> Bool {
        adoptionFailureReason(
            entryConfig: entryConfig,
            requestedConfig: requestedConfig,
            createdAt: createdAt,
            now: now,
            didFailInit: didFailInit) == nil
    }
}

/// Pure native-queue startup video progression qualifier. Covers the full iOS startup
/// window (170 ms) with lightweight `<10 µs` native polls (cancelled immediately on arm,
/// pause, seek, or stop) and seeds initial baseline at `FILE_LOADED` / unpause without
/// ever modifying `StartupDrawableQualification.acceptsDrawable` or backdating `armedAt`.
nonisolated struct MPVNativeStartupTapQualifier: Sendable {
    static let recheckDelaysMs: [Int] = [
        5, 5, 6, 8, 8, 10, 10, 10, 10, 10, 10, 10, 10, 10, 10, 10, 12, 14,
    ]

    private(set) var context: MPVNativeStartupTapContext?
    private(set) var qualification = StartupDrawableQualification()
    var videoReconfigured = false
    var videoWidth: Int = 0
    var videoHeight: Int = 0
    var sawPlaybackRestart = false
    var isPaused = true
    var isCoreIdle = true
    var isPausedForCache = false
    private(set) var lastObservedAt: CFTimeInterval?
    private(set) var armedContext: MPVStartupTapPresentationGate.ArmedContext?

    var isActive: Bool {
        guard let context, armedContext == nil else { return false }
        return !context.gate.isInvalidated && !context.gate.isClaimed
    }

    var isVideoReadyForQualification: Bool {
        videoReconfigured && videoWidth > 1 && videoHeight > 1
            && sawPlaybackRestart && !isPaused && !isPausedForCache
    }

    mutating func begin(_ context: MPVNativeStartupTapContext?) {
        self.context = context
        qualification = StartupDrawableQualification()
        videoReconfigured = false
        videoWidth = 0
        videoHeight = 0
        sawPlaybackRestart = false
        isPaused = true
        isCoreIdle = true
        isPausedForCache = false
        lastObservedAt = nil
        armedContext = nil
    }

    mutating func clear(attempt: UUID? = nil) {
        if let attempt, context?.attempt != attempt { return }
        context = nil
        qualification = StartupDrawableQualification()
        lastObservedAt = nil
        armedContext = nil
    }

    /// Seed the initial position baseline ONLY once video output is reconfigured and
    /// `PLAYBACK_RESTART` has already occurred (matching `@MainActor` `tapQualification.seedBaseline`),
    /// without ever arming the presentation gate. Prevents streams with non-zero initial PTS
    /// (e.g. `0.033s`) or small initial offsets (`0.1 < resumeTime <= 0.25`) from falsely arming
    /// on frame 0 without genuine frame-to-frame progression.
    @discardableResult
    mutating func seedBaselineIfNeeded(
        position: Double,
        generation: Int,
        fileLoaded: Bool,
        seekPending: Bool,
        seekEpoch: UInt64
    ) -> Bool {
        guard let context, armedContext == nil,
              !context.gate.isInvalidated, !context.gate.isClaimed,
              generation == context.generation,
              seekEpoch == 0, !seekPending,
              fileLoaded,
              sawPlaybackRestart, videoReconfigured, videoWidth > 1, videoHeight > 1,
              position.isFinite, position >= 0
        else { return false }
        return qualification.seedBaseline(position: position, videoReady: true)
    }

    mutating func observe(
        position: Double,
        generation: Int,
        fileLoaded: Bool,
        audioReady: Bool,
        seekPending: Bool,
        seekEpoch: UInt64,
        at nativeAt: CFTimeInterval,
        source: String
    ) -> MPVStartupTapPresentationGate.ArmedContext? {
        guard let context, armedContext == nil,
              !context.gate.isInvalidated, !context.gate.isClaimed,
              generation == context.generation,
              seekEpoch == 0, !seekPending,
              fileLoaded, audioReady,
              isVideoReadyForQualification,
              position.isFinite, position >= 0,
              nativeAt.isFinite, nativeAt >= context.intent.at, nativeAt < context.expiresAt
        else { return nil }
        guard lastObservedAt.map({ nativeAt > $0 }) ?? true else { return nil }
        lastObservedAt = nativeAt
        guard qualification.observe(position: position, videoReady: true, at: nativeAt) else {
            return nil
        }
        guard context.gate.arm(
            intent: context.intent,
            armedAt: nativeAt,
            generation: context.generation,
            seek: context.seek,
            runtimeSeekEpoch: seekEpoch,
            nativeAt: nativeAt,
            observationSource: source)
        else {
            return nil
        }
        let armed = MPVStartupTapPresentationGate.ArmedContext(
            intent: context.intent,
            attempt: context.attempt,
            armedAt: nativeAt,
            generation: context.generation,
            seek: context.seek,
            runtimeSeekEpoch: seekEpoch,
            nativeAt: nativeAt,
            observationSource: source)
        armedContext = armed
        return armed
    }
}

/// Mutated under the bridge position lock. Only observations may advance latestTimePos.
nonisolated struct MPVPositionCacheState: Sendable {
    static let maxDirtyCacheObservationAgeSeconds: CFTimeInterval = 0.35

    let generation: Int
    private(set) var isFileLoaded = false
    private(set) var latestTimePos: Double?
    private(set) var demuxerCacheObservation: MPVDemuxerCacheObservation?
    private(set) var demuxerCacheObservedAt: CFTimeInterval?
    private var cacheObservationDirty = true
    private var cacheObservationRequested = false
    private var cacheRevision: UInt64 = 0
    var hasReportedFirstFrame = false
    private(set) var requestedSeekTarget: Double?
    private(set) var seekGeneration: UInt64 = 0
    private var submittedSeek: UInt64?
    private var observedSeek: UInt64?
    private var startupTapSignal: MPVStartupTapPositionSignal?

    init(generation: Int = 0, startupTapSignal: MPVStartupTapPositionSignal? = nil) {
        self.generation = generation
        self.startupTapSignal = startupTapSignal
    }

    func startupTapObservationTime(for attempt: UUID) -> CFTimeInterval? {
        guard startupTapSignal?.attempt == attempt, isFileLoaded, requestedSeekTarget == nil else { return nil }
        return startupTapSignal?.observedAt
    }

    mutating func claimStartupTapPositionSignal(now: @autoclosure () -> CFTimeInterval) -> UUID? {
        guard let signal = startupTapSignal, isFileLoaded, requestedSeekTarget == nil else { return nil }
        let now = now()
        if now >= signal.expiresAt { startupTapSignal = nil }
        return startupTapSignal?.claim(now: now)
    }

    mutating func acknowledgeStartupTapPositionSignal(_ attempt: UUID) -> Bool {
        startupTapSignal?.acknowledge(attempt) == true
    }

    mutating func clearStartupTapPositionSignal(_ attempt: UUID) {
        if startupTapSignal?.attempt == attempt { startupTapSignal = nil }
    }

    mutating func markFileLoaded(generation: Int) {
        guard self.generation == generation else { return }
        isFileLoaded = true
    }

    mutating func markFileEnded(generation: Int) {
        guard self.generation == generation else { return }
        isFileLoaded = false
        startupTapSignal = nil
        invalidateCacheObservation()
    }

    @discardableResult
    mutating func requestSeek(_ target: Double) -> UInt64 {
        seekGeneration &+= 1
        // Seeking makes the tap-to-start measurement ineligible.
        startupTapSignal = nil
        requestedSeekTarget = target
        invalidateCacheObservation()
        submittedSeek = nil
        observedSeek = nil
        return seekGeneration
    }

    mutating func submitted(_ epoch: UInt64, succeeded: Bool) {
        guard epoch == seekGeneration, requestedSeekTarget != nil else { return }
        if succeeded { submittedSeek = epoch }
        else { requestedSeekTarget = nil }
    }

    mutating func seekStarted() {
        observedSeek = submittedSeek
        invalidateCacheObservation()
    }

    struct ReloadSeekSelection: Equatable, Sendable {
        let seekEpoch: UInt64
        let target: TimeInterval
    }

    func isSeekSubmitted(_ epoch: UInt64) -> Bool {
        submittedSeek == epoch
    }

    func selectReloadSeekTarget(
        currentGeneration: Int,
        deferredSeek: SharedPendingLocalAudioSeek?
    ) -> ReloadSeekSelection? {
        let deferredCandidate: ReloadSeekSelection? = {
            guard let deferredSeek, deferredSeek.generation == currentGeneration else { return nil }
            return ReloadSeekSelection(seekEpoch: deferredSeek.seekEpoch, target: deferredSeek.target)
        }()
        let lockedCandidate: ReloadSeekSelection? = {
            guard generation == currentGeneration, let target = requestedSeekTarget else { return nil }
            return ReloadSeekSelection(seekEpoch: seekGeneration, target: target)
        }()
        switch (deferredCandidate, lockedCandidate) {
        case let (deferred?, locked?):
            return deferred.seekEpoch > locked.seekEpoch ? deferred : locked
        case (nil, let locked?):
            return locked
        case (let deferred?, nil):
            if generation == currentGeneration && seekGeneration >= deferred.seekEpoch {
                return nil
            }
            return deferred
        case (nil, nil):
            return nil
        }
    }

    @discardableResult
    mutating func adoptPendingSeekForReload(appliedEpoch: UInt64?, appliedTarget: TimeInterval?) -> Bool {
        guard let appliedEpoch,
              let appliedTarget,
              seekGeneration == appliedEpoch,
              requestedSeekTarget == appliedTarget
        else { return false }
        submittedSeek = seekGeneration
        observedSeek = seekGeneration
        invalidateCacheObservation()
        return true
    }

    mutating func restart() -> Bool {
        if requestedSeekTarget != nil {
            guard observedSeek == seekGeneration else { return false }
            requestedSeekTarget = nil
            latestTimePos = nil
            submittedSeek = nil
            observedSeek = nil
        }
        return true
    }

    var visibleTimePos: Double? { requestedSeekTarget == nil ? latestTimePos : nil }

    var cacheToken: MPVDemuxerCacheToken? {
        guard isFileLoaded, requestedSeekTarget == nil else { return nil }
        return MPVDemuxerCacheToken(
            mediaGeneration: generation, seekGeneration: seekGeneration, cacheRevision: cacheRevision)
    }

    private mutating func invalidateCacheObservation() {
        cacheRevision &+= 1
        demuxerCacheObservation = nil
        demuxerCacheObservedAt = nil
        cacheObservationDirty = true
        cacheObservationRequested = false
    }

    mutating func markCacheChanged() { cacheObservationDirty = true }

    /// Returns nil when media has not loaded, a seek is pending, or a dirty map
    /// snapshot has aged past `maxDirtyCacheObservationAgeSeconds`. Clean maps
    /// remain valid indefinitely without periodic polling.
    func visibleDemuxerCacheObservation(at now: CFTimeInterval) -> MPVDemuxerCacheObservation? {
        guard isFileLoaded, requestedSeekTarget == nil, let observation = demuxerCacheObservation else {
            return nil
        }
        if cacheObservationDirty {
            guard let observedAt = demuxerCacheObservedAt,
                  (now - observedAt) <= Self.maxDirtyCacheObservationAgeSeconds
            else {
                return nil
            }
        }
        return observation
    }

    /// Property notifications alone never allocate map snapshots. A buffer
    /// consumer claims at most one refresh for the currently observed epoch.
    mutating func claimCacheObservation() -> MPVDemuxerCacheToken? {
        guard cacheObservationDirty, !cacheObservationRequested, let token = cacheToken else { return nil }
        cacheObservationRequested = true
        return token
    }

    func isCacheObservationClaimed(token: MPVDemuxerCacheToken) -> Bool {
        cacheToken == token && cacheObservationRequested
    }

    mutating func abandonCacheObservation(token: MPVDemuxerCacheToken) {
        guard cacheToken == token else { return }
        cacheObservationRequested = false
    }

    @discardableResult
    mutating func validateClaimedCacheObservation(
        token: MPVDemuxerCacheToken,
        isShutDown: Bool,
        runtimeGeneration: Int,
        fileLoadedGeneration: Int? = nil
    ) -> Bool {
        guard !isShutDown,
              isFileLoaded,
              runtimeGeneration == token.mediaGeneration,
              fileLoadedGeneration == nil || fileLoadedGeneration == token.mediaGeneration,
              isCacheObservationClaimed(token: token)
        else {
            abandonCacheObservation(token: token)
            return false
        }
        return true
    }

    @discardableResult
    mutating func observeCache(
        _ observation: MPVDemuxerCacheObservation,
        token: MPVDemuxerCacheToken,
        at observedAt: CFTimeInterval = CACurrentMediaTime()
    ) -> Bool {
        guard cacheToken == token else { return false }
        demuxerCacheObservation = observation
        demuxerCacheObservedAt = observedAt
        cacheObservationDirty = false
        cacheObservationRequested = false
        return true
    }

    mutating func observe(_ seconds: Double, generation: Int, at nativeObservationTime: CFTimeInterval? = nil) -> UInt64? {
        guard self.generation == generation, requestedSeekTarget == nil,
              seconds.isFinite, seconds >= 0 else { return nil }
        latestTimePos = seconds
        // No extra clock read in steady-state playback after the tap signal is cleared.
        if startupTapSignal != nil, isFileLoaded {
            let now = nativeObservationTime ?? CACurrentMediaTime()
            if let signal = startupTapSignal, now >= signal.expiresAt { startupTapSignal = nil }
            else { startupTapSignal?.record(at: now) }
        }
        return hasReportedFirstFrame ? nil : seekGeneration
    }
}

nonisolated private enum MPVRuntimeEvent: Sendable {
    case fileLoaded
    case openedVideoURLHost(String?)
    case audioOutputDiagnostic(String, UInt64)
    case externalAudioWaitDeadline(CFTimeInterval)
    case audioRecovery(MPVAudioRecoveryReport)
    case acceptedLocalAudioSeekRetired(target: TimeInterval, rawURL: String, isRefreshPausedFrame: Bool)
    case audioStartupDiagnostic(String, UInt64)
    case videoReconfig
    case playbackRestart(UInt64)
    case endFileEOF
    case endFileError(code: Int32, message: String, videoReceipt: MPVDirectVideoOpenReceipt?)
    case endFileUnexpected(reasonCode: UInt32, errorCode: Int32)
    case referenceNativeQueueIssued(UUID)
    case referenceNativeQueueRetired(UUID)
    case loadCommandResult(code: Int32, message: String, submittedAt: CFTimeInterval)
    case timePos(Double, UInt64)
    // No media-time payload: the receiver takes a current-generation native cache snapshot.
    case startupTapPositionAvailable(UUID)
    case startupTapNativeArmed(MPVStartupTapPresentationGate.ArmedContext)
    case duration(Double)
    case pause(Bool)
    case pausedForCache(Bool)
    case eofReached(Bool)
    case videoWidth(Int)
    case videoHeight(Int)
    case hwdecCurrent(String?)
    case coreIdle(Bool)
    case videoSigPeak(Double)
}

nonisolated private struct MobileExperimentalAudioAttachment: Sendable {
    let relay: MPVStableVideoRangeRelay
    let owner: MPVAudioRelayBindingExperiment.Owner
    let raw: URL
    let authorization: SharedForegroundAudioAuthorization
    func discard() { relay.discardExperimentalAudioRoute(for: owner) }
}

nonisolated private struct MPVLoadRequest: Sendable {
    static let mediaPolicyExcludedMessage="当前线路已按播放设置排除 MCDN"
    let primaryURL: String
    let directVideoOpenCandidate: URL?
    let audioFiles: [String]
    let fallbackAudio: [String]?
    let deferredInitialPrimary: String?
    let awaitingOverlappedAudio: Bool
    let mobileLocalAudio: MobileExperimentalAudioAttachment?
    let backupProbeLease: MPVAudioStartupPrecheck.BackupProbeLease?
    let outerAudioBudgetSeconds: TimeInterval
    let audioRecoveryScope: PlaybackCDNRouteHealthScope
    let audioAttemptReceipt: SharedAudioAttemptReceipt?
    let referenceRetainedAudioPlan:MacDeclaredPlaybackPlan?
    let recoveryHeaders: MPVHTTPHeaderConfiguration
    let headers: MPVHTTPHeaderConfiguration
    let resumeTime: TimeInterval
    let resumeAuthorization: (@Sendable () -> Bool)?
    let onResumeTargetRejected: (@Sendable () -> Void)?
    let isVideoEnabled: Bool
    let forceHardwareDecode: Bool
    let playbackRate: Double
    let volumePercent: Double
    let isMuted: Bool
    let aspect: MPVVideoAspectConfiguration
    let generation: Int
}

#if canImport(Libmpv)
    nonisolated private enum MPVObservedProperty: UInt64, CaseIterable {
        case timePos = 1
        case duration = 2
        case pause = 3
        case pausedForCache = 4
        case eofReached = 5
        case demuxerCacheTime = 6
        case videoWidth = 7
        case videoHeight = 8
        case hwdecCurrent = 9
        case coreIdle = 10
        case videoSigPeak = 11
        case audioSampleRate = 13

        var name: String {
            switch self {
            case .timePos: "time-pos"
            case .duration: "duration"
            case .pause: "pause"
            case .pausedForCache: "paused-for-cache"
            case .eofReached: "eof-reached"
            case .demuxerCacheTime: "demuxer-cache-time"
            case .videoWidth: "video-params/w"
            case .videoHeight: "video-params/h"
            case .hwdecCurrent: "hwdec-current"
            case .coreIdle: "core-idle"
            case .videoSigPeak: "video-params/sig-peak"
            case .audioSampleRate: "audio-params/samplerate"
            }
        }

        var format: mpv_format {
            switch self {
            case .timePos, .duration, .demuxerCacheTime, .videoSigPeak, .audioSampleRate: MPV_FORMAT_DOUBLE
            case .pause, .pausedForCache, .eofReached, .coreIdle: MPV_FORMAT_FLAG
            case .videoWidth, .videoHeight: MPV_FORMAT_INT64
            case .hwdecCurrent: MPV_FORMAT_STRING
            }
        }
    }

    nonisolated private enum MPVRuntimeError: LocalizedError {
        case createFailed
        case initializeFailed(Int32, String)

        var errorDescription: String? {
            switch self {
            case .createFailed:
                "无法创建 libmpv 播放实例"
            case let .initializeFailed(code, message):
                "libmpv 初始化失败 (\(code)): \(message)"
            }
        }
    }

    nonisolated private final class MPVWakeupBox: @unchecked Sendable {
        weak var bridge: MPVRuntimeBridge?
        init(_ bridge: MPVRuntimeBridge) { self.bridge = bridge }
    }

    nonisolated final class RetainedMPVLayerBox: @unchecked Sendable {
        let layer: MPVMetalLayer
        init(_ layer: MPVMetalLayer) { self.layer = layer }
    }

    /// Serializes every libmpv C API call and event drain onto a dedicated queue so
    /// the main actor never blocks on libmpv or MoltenVK teardown.
    nonisolated final class MPVRuntimeBridge: MPVStandbyBridgeHandle, @unchecked Sendable {
        fileprivate typealias EventBatchHandler = @Sendable (Int, [MPVRuntimeEvent]) -> Void

        enum InitializeOutcome: Equatable, Sendable {
            case coldCreated
            case adoptedStandby
            case reusedExistingSessionHandle
            case standbyFallbackSurfaceChanged
            case standbyFallbackInitFailed
        }

        private static let queueKey = DispatchSpecificKey<UInt8>()
        private static let queueValue: UInt8 = 1
        private static let shaderCachePathLock = OSAllocatedUnfairLock<String?>(initialState: nil)

        let queue = DispatchQueue(label: "cc.bili.mpv-engine", qos: .userInitiated)
        private let drainStateLock = OSAllocatedUnfairLock(initialState: false)
        private let positionCacheLock = OSAllocatedUnfairLock(initialState: MPVPositionCacheState())
        private let unpauseAuthorization = MPVNativeUnpauseAuthorization()
        private let eventHandlerLock = OSAllocatedUnfairLock<EventBatchHandler?>(initialState: nil)
        private struct StandbyBridgeState: Sendable {
            var initState: MPVStandbyHandlePolicy.StandbyBridgeInitState = .none
            var readyConfig: HandleConfiguration? = nil
            var isShutDown: Bool = false
        }
        private let standbyInitStateLock = OSAllocatedUnfairLock<StandbyBridgeState>(initialState: StandbyBridgeState())

        var standbyInitState: MPVStandbyHandlePolicy.StandbyBridgeInitState {
            standbyInitStateLock.withLock { $0.initState }
        }

        var didFailStandbyInit: Bool {
            standbyInitState == .failed
        }

        fileprivate func bindEventHandler(_ handler: @escaping EventBatchHandler) {
            eventHandlerLock.withLockUnchecked { $0 = handler }
        }

        private func eventHandler(_ generation: Int, _ events: [MPVRuntimeEvent]) {
            let handler = eventHandlerLock.withLockUnchecked { $0 }
            handler?(generation, events)
        }

        // Accessed exclusively on `queue`.
        private struct HandleConfiguration: Equatable, Sendable {
            let widValue: Int64
            let forceHardwareDecode: Bool
            let displayFPSOverride: String
        }
        private var mpv: OpaquePointer?
        private var standbyHandleAvailableForAdoption = false
        private var handleIncarnationState = MPVHandleIncarnationState()
        private var handleIncarnation: UInt64 { handleIncarnationState.incarnation }
        private var wakeupToken: UnsafeMutableRawPointer?
        private var retainedLayerBox: RetainedMPVLayerBox?
        private var handleConfig: HandleConfiguration?
        private var currentGeneration: Int = 0
        private var fileLoadedGeneration: Int?
        private var playlistLoadEpoch = MPVPlaylistLoadEpochState()
        private var directVideoOnlyOpenCandidate: URL?
        // Demuxer range-map reads are demand-driven; property changes merely
        // mark dirty. Coalesce frequent consumers, with a forced load/restart refresh.
        private var lastCacheObservationAt: CFTimeInterval = -.infinity
        private var cacheObservationWorkItem: DispatchWorkItem?
        private var didScheduleAudioOutputSample = false
        private var audioOutputPauseFence: UInt64 = 0
        private var audioStartup = SharedAudioStartupState()
        private var audioReceiptFence:SharedAudioReceiptEpochFence?
        private var recordedFailureAudioURL: String?
        private var audioRecoveryScope: PlaybackCDNRouteHealthScope?
        private var audioRecoveryEpoch: UInt64 = 0
        private var audioStartupTrace:MPVAudioStartupTrace?
        private var audioPendingEventTiming:MPVAudioPendingEventTiming?
        private var audioRecoveryTimer: DispatchWorkItem?
        private var exhaustedAudioRecovery = false
        private struct ReferenceRetainedAudioOffer {
            let token:UUID
            let generation:Int
            let seekEpoch:UInt64
            let incarnation:UInt64
            let path:String
            let oldPlan:MacDeclaredPlaybackPlan
            let deadline:DispatchTime
        }
        private var referenceRetainedOffer:ReferenceRetainedAudioOffer?
        private var referenceRetainedEligible=false
        private var referenceRetainedSawRestart=false
        private var referenceRetainedObservedAdvance=false
        private var recoveryHeaders: MPVHTTPHeaderConfiguration?
        private var backupProbeLease: MPVAudioStartupPrecheck.BackupProbeLease?
        private var mobileLocalAudio: MobileExperimentalAudioAttachment?
        private var mobileLocalTokenURL: URL?
        /// Tracks accepted local-relay audio ownership across `audioStartup.reset()`
        /// so post-startup seeks advance the relay epoch instead of discarding it.
        private var acceptedMobileLocalAudioOwner: MPVAudioRelayBindingExperiment.Owner?
        private var acceptedMobileLocalAudioSeekEpoch: UInt64 = 0
        private var activeLoadRequest: MPVLoadRequest?
        private var pendingLocalAudioSeek: SharedPendingLocalAudioSeek?
        private var speedGeneration = MPVSpeedGenerationState()
        private var lastRequestedSpeed: Double = 1.0
        private var lastSpeedStatus: Int32 = 0
        private var hasAppliedScaletempoFilter = false
        private var lastAppliedAudioBufferOption: String?
        private var nativeStartupTap = MPVNativeStartupTapQualifier()
        private var startupTapPollWorkItem: DispatchWorkItem?
        private var startupTapPollEpoch: UInt64 = 0
        private var lastVolumePercent: Double = 100
        private var lastMuted: Bool = false
        private var lastAudioSilencedAt: CFTimeInterval? = CACurrentMediaTime()
        private var lastAspect: MPVVideoAspectConfiguration?
        private var lastVideoTrackMode: String?
        private var lastAppliedCacheSecs: Int = 0
        private var lastAppliedHysteresisSecs: Int = 0
        private var isShutDown = false
        private var pacing: MPVPacingDiagnostics?
        private var pacingTimer: DispatchSourceTimer?
        private var pacingPreferenceObserver: NSObjectProtocol?
        private static let pacingSpeedID: UInt64 = 12
        private let autoBenchConfig = MPVAutoRateBenchConfig.fromArguments()
        private var autoBenchStarted = false
        private var autoBenchWorkItem: DispatchWorkItem?

        convenience init() {
            self.init(eventHandler: nil)
        }

        fileprivate init(eventHandler: EventBatchHandler?) {
            if let eventHandler {
                self.eventHandlerLock.withLockUnchecked { $0 = eventHandler }
            }
            queue.setSpecific(key: Self.queueKey, value: Self.queueValue)
        }

        private static func ensureShaderCacheDirectoryPath() -> String? {
            if let cached = shaderCachePathLock.withLock({ $0 }) {
                return cached
            }
            guard let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
                return nil
            }
            let dirURL = cachesDir.appendingPathComponent("mpv-shader-cache", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
                let path = dirURL.path
                shaderCachePathLock.withLock { $0 = path }
                return path
            } catch {
                return nil
            }
        }

        func latestPositionSnapshot(forGeneration generation: Int) -> MPVPositionCacheState? {
            positionCacheLock.withLock { $0.generation == generation ? $0 : nil }
        }

        func setUnpausePermit(_ permit: PlaybackAudioSessionPermit?, immediate: Bool, forGeneration generation: Int) {
            unpauseAuthorization.update(permit, immediate: immediate, generation: generation)
        }

        func consumeStartupTapPositionSignal(forGeneration generation: Int, attempt: UUID) -> MPVPositionCacheState? {
            positionCacheLock.withLock { state in
                guard state.generation == generation, state.acknowledgeStartupTapPositionSignal(attempt) else { return nil }
                return state
            }
        }

        func clearStartupTapPositionSignal(forGeneration generation: Int, attempt: UUID) {
            positionCacheLock.withLock { state in
                guard state.generation == generation else { return }
                state.clearStartupTapPositionSignal(attempt)
            }
            queue.async { [weak self] in
                guard let self, self.currentGeneration == generation else { return }
                if self.nativeStartupTap.context?.attempt == attempt {
                    self.cancelStartupTapRecheckLocked()
                    self.nativeStartupTap.clear(attempt: attempt)
                }
            }
        }

        func requestDemuxerCacheObservation(forGeneration generation: Int) {
            let token = positionCacheLock.withLock { state -> MPVDemuxerCacheToken? in
                guard state.generation == generation else { return nil }
                return state.claimCacheObservation()
            }
            guard let token else { return }
            queue.async { [weak self] in
                guard let self else { return }
                let accepted = self.positionCacheLock.withLock { state in
                    state.validateClaimedCacheObservation(
                        token: token,
                        isShutDown: self.isShutDown,
                        runtimeGeneration: self.currentGeneration,
                        fileLoadedGeneration: self.fileLoadedGeneration)
                }
                guard accepted else { return }
                self.scheduleDemuxerCacheObservation(claimedToken: token)
            }
        }

        func readTelemetrySample(
            forGeneration generation: Int,
            completion: @escaping @Sendable (MPVTelemetrySample) -> Void
        ) {
            let token = positionCacheLock.withLock { $0.cacheToken }
            queue.async { [weak self] in
                guard let self, !self.isShutDown, self.currentGeneration == generation,
                      let token, token.mediaGeneration == generation,
                      self.positionCacheLock.withLock({ $0.cacheToken == token }), let handle = self.mpv else {
                    completion(.empty)
                    return
                }
                let sample = MPVTelemetrySample(
                    frameDropCount: Self.int64Property(handle, "frame-drop-count"),
                    decoderFrameDropCount: Self.int64Property(handle, "decoder-frame-drop-count"),
                    voDelayedFrameCount: Self.int64Property(handle, "vo-delayed-frame-count"),
                    demuxerCacheDuration: Self.doubleProperty(handle, "demuxer-cache-duration").flatMap {
                        $0.isFinite && $0 >= 0 ? $0 : nil
                    },
                    playbackTime: Self.doubleProperty(handle, "playback-time").flatMap {
                        $0.isFinite && $0 >= 0 ? $0 : nil
                    })
                completion(self.positionCacheLock.withLock({ $0.cacheToken == token }) ? sample : .empty)
            }
        }

        func markFirstFrameReported(generation: Int) {
            positionCacheLock.withLock { state in
                guard state.generation == generation else { return }
                state.hasReportedFirstFrame = true
            }
        }

        func recordSeekTarget(_ target: Double, generation: Int) {
            guard target.isFinite, target >= 0 else { return }
            positionCacheLock.withLock { state in
                guard state.generation == generation else { return }
                _ = state.requestSeek(target)
            }
        }

        private func createHandleLocked(config: HandleConfiguration) -> Result<OpaquePointer, MPVRuntimeError> {
            _ = Self.configureMoltenVKEnvOnce
            guard let handle = mpv_create() else {
                return .failure(MPVRuntimeError.createFailed)
            }

            var wid = config.widValue
            mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &wid)

            // Metal via MoltenVK + gpu-next
            Self.setOptionString(handle, "vo", "gpu-next")
            Self.setOptionString(handle, "gpu-api", "vulkan")
            Self.setOptionString(handle, "gpu-context", "moltenvk")
            Self.setOptionString(handle, "gpu-shader-cache", "yes")
            if let shaderCacheDir = Self.ensureShaderCacheDirectoryPath() {
                Self.setOptionString(handle, "gpu-shader-cache-dir", shaderCacheDir)
            }
            for (option, value) in MPVGPUNextEfficiencyPolicy.startupOptions {
                Self.setOptionString(handle, option, value)
            }
            Self.setOptionString(handle, "video-sync", MPVDisplaySyncPolicy.videoSync)
            Self.setOptionString(handle, "display-fps-override", config.displayFPSOverride)
            Self.setOptionString(handle, "hwdec", config.forceHardwareDecode ? "videotoolbox" : "auto")
            Self.setOptionString(handle, "video-rotate", "no")
            Self.setOptionString(handle, "keep-open", "yes")
            Self.setOptionString(handle, "terminal", "no")
            Self.setOptionString(handle, "osc", "no")
            Self.setOptionString(handle, "osd-level", "0")
            Self.setOptionString(handle, "input-default-bindings", "no")
            Self.setOptionString(handle, "input-vo-keyboard", "no")
            Self.setOptionString(handle, "ytdl", "no")
            Self.setOptionString(handle, "load-scripts", "no")

            // Keep pitch preservation enabled; mount scaletempo2 lazily only when playback rate != 1.0x
            // to avoid extra audio-filter startup buffering on default 1.0x opens.
            // Retain the proven 200ms ao_audiounit buffer across local and wireless routes to avoid
            // Dolby Vision / high-bitrate AudioUnit underruns.
            let initialAudioBuffer = MPVPlayerRenderingEngine.resolvedAudioBufferOption()
            Self.setOptionString(handle, "audio-pitch-correction", "yes")
            Self.setOptionString(handle, "audio-buffer", initialAudioBuffer)
            self.lastAppliedAudioBufferOption = initialAudioBuffer
            self.hasAppliedScaletempoFilter = false

            // Buffering & responsive high-resolution seeking
            let demuxerBuffer = MPVDemuxerBufferPolicy.configuration(
                prefersConservativePlayback: PlaybackEnvironment.current.shouldPreferConservativePlayback)
            for (key,value) in MPVDemuxerBufferPolicy.startupOptions(configuration:demuxerBuffer) {
                Self.setOptionString(handle,key,value)
            }
            Self.setOptionString(handle, "network-timeout", MPVSharedHTTPPolicy.networkTimeoutOption)
            Self.setStringMap(
                handle,
                name: "stream-lavf-o",
                entries: MPVSharedHTTPPolicy.weakNetworkStreamLavfOptionPairs(),
                asOption: true)
            self.lastAppliedCacheSecs = demuxerBuffer.cacheSecs
            self.lastAppliedHysteresisSecs = demuxerBuffer.hysteresisSecs
            Self.setOptionString(handle, "hr-seek", "yes")
            Self.setOptionString(handle, "hr-seek-framedrop", "yes")

            // Always enable target-colorspace-hint once before mpv_initialize (never toggle at runtime).
            Self.setOptionString(
                handle,
                "target-colorspace-hint",
                MPVPlayerRenderingEngine.initialTargetColorspaceHintOption)

            // Start paused until `play()` is explicitly invoked.
            Self.setOptionString(handle, "pause", "yes")

            let initStatus = mpv_initialize(handle)
            guard initStatus >= 0 else {
                let message = Self.errorString(initStatus)
                mpv_terminate_destroy(handle)
                return .failure(MPVRuntimeError.initializeFailed(initStatus, message))
            }

            self.mpv = handle
            self.handleIncarnationState.markCreated(address: UInt(bitPattern: handle))
            for property in MPVObservedProperty.allCases {
                mpv_observe_property(handle, property.rawValue, property.name, property.format)
            }
            MPVSharedCommands.observeAdditionalAudioReadiness(handle)

            let box = MPVWakeupBox(self)
            let token = Unmanaged.passRetained(box).toOpaque()
            self.wakeupToken = token
            mpv_set_wakeup_callback(handle, { context in
                guard let context else { return }
                let wakeup = Unmanaged<MPVWakeupBox>.fromOpaque(context).takeUnretainedValue()
                wakeup.bridge?.scheduleEventDrain()
            }, token)
            return .success(handle)
        }

        private func destroyHandleForRetirementLocked(_ handle: OpaquePointer) {
            cancelStartupTapRecheckLocked()
            nativeStartupTap.clear()
            hasAppliedScaletempoFilter = false
            lastAppliedAudioBufferOption = nil
            if pacing != nil { pacingBoundary(.stop, handle) }
            Self.setFlagProperty(handle, "pause", true)
            Self.setPropertyString(handle, "vid", "no")
            mpv_set_wakeup_callback(handle, nil, nil)
            if mpv == handle {
                mpv = nil
            }
            standbyInitStateLock.withLock { $0.readyConfig = nil }
            handleIncarnationState.markDestroyed()
            mpv_terminate_destroy(handle)
            if let token = wakeupToken {
                wakeupToken = nil
                Unmanaged<MPVWakeupBox>.fromOpaque(token).release()
            }
        }

        func prewarmStandbyHandle(
            layerBox: RetainedMPVLayerBox,
            widValue: Int64,
            forceHardwareDecode: Bool,
            displayFPSOverride: String
        ) {
            standbyInitStateLock.withLock { state in
                guard !state.isShutDown else { return }
                state.initState = .pending
                state.readyConfig = nil
            }
            queue.async { [weak self] in
                guard let self, !self.isShutDown, self.mpv == nil else {
                    self?.standbyInitStateLock.withLock { state in
                        if state.initState == .pending { state.initState = .failed }
                        state.readyConfig = nil
                    }
                    return
                }
                let config = HandleConfiguration(
                    widValue: widValue,
                    forceHardwareDecode: forceHardwareDecode,
                    displayFPSOverride: displayFPSOverride)
                self.retainedLayerBox = layerBox
                self.handleConfig = config
                switch self.createHandleLocked(config: config) {
                case .success:
                    self.standbyHandleAvailableForAdoption = true
                    self.standbyInitStateLock.withLock { state in
                        guard !state.isShutDown else { return }
                        state.initState = .ready
                        state.readyConfig = config
                    }
                case .failure:
                    self.standbyHandleAvailableForAdoption = false
                    self.standbyInitStateLock.withLock { state in
                        state.initState = .failed
                        state.readyConfig = nil
                    }
                    self.releaseLayerBoxOnMain()
                }
            }
        }

        /// Zero-suspension fast path when a prewarmed standby handle is already
        /// `.ready` with an identical configuration (`widValue`, `forceHardwareDecode`,
        /// `displayFPSOverride`). Atomically consumes the standby readiness snapshot
        /// under lock and enqueues a lightweight FIFO `queue.async` generation update
        /// strictly before any subsequent `loadMedia` on the serial `queue`.
        func tryAdoptReadyStandbySynchronously(
            widValue: Int64,
            forceHardwareDecode: Bool,
            displayFPSOverride: String,
            generation: Int
        ) -> InitializeOutcome? {
            let requested = HandleConfiguration(
                widValue: widValue,
                forceHardwareDecode: forceHardwareDecode,
                displayFPSOverride: displayFPSOverride)
            let adopted = standbyInitStateLock.withLock { state -> Bool in
                guard !state.isShutDown,
                      state.initState == .ready,
                      state.readyConfig == requested
                else { return false }
                state.readyConfig = nil
                return true
            }
            guard adopted else { return nil }
            queue.async { [weak self] in
                guard let self, !self.isShutDown else { return }
                self.currentGeneration = generation
                self.standbyHandleAvailableForAdoption = false
            }
            return .adoptedStandby
        }

        #if DEBUG
        func debugSeedStandbyStateForTesting(
            initState: MPVStandbyHandlePolicy.StandbyBridgeInitState,
            widValue: Int64?,
            forceHardwareDecode: Bool = true,
            displayFPSOverride: String = "120"
        ) {
            let config = widValue.map {
                HandleConfiguration(
                    widValue: $0,
                    forceHardwareDecode: forceHardwareDecode,
                    displayFPSOverride: displayFPSOverride)
            }
            standbyInitStateLock.withLock { state in
                state.initState = initState
                state.readyConfig = (initState == .ready) ? config : nil
            }
            queue.sync {
                self.handleConfig = config
                self.standbyHandleAvailableForAdoption = (initState == .ready && config != nil)
            }
        }

        func debugQueueStateSnapshot() -> (currentGeneration: Int, standbyHandleAvailableForAdoption: Bool) {
            queue.sync {
                (self.currentGeneration, self.standbyHandleAvailableForAdoption)
            }
        }
        #endif

        func initializeIfNeeded(
            layerBox: RetainedMPVLayerBox,
            widValue: Int64,
            forceHardwareDecode: Bool,
            displayFPSOverride: String,
            generation: Int
        ) async throws -> InitializeOutcome {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<InitializeOutcome, Error>) in
                queue.async { [weak self] in
                    guard let self, !self.isShutDown else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    self.currentGeneration = generation
                    let standbyStateBeforeInit = self.standbyInitStateLock.withLock { state -> MPVStandbyHandlePolicy.StandbyBridgeInitState in
                        state.readyConfig = nil
                        return state.initState
                    }
                    let canAdoptStandby = self.standbyHandleAvailableForAdoption
                    self.standbyHandleAvailableForAdoption = false
                    var didDestroyForSurfaceChange = false
                    if let existing = self.mpv {
                        if let prior = self.handleConfig {
                            if prior.widValue != widValue {
                                // Surface pointer changed unexpectedly; fall back to clean recreation.
                                didDestroyForSurfaceChange = true
                                self.destroyHandleForRetirementLocked(existing)
                                self.releaseLayerBoxOnMain()
                            } else {
                                if prior.forceHardwareDecode != forceHardwareDecode {
                                    Self.setPropertyString(existing, "hwdec", forceHardwareDecode ? "videotoolbox" : "auto")
                                }
                                if prior.displayFPSOverride != displayFPSOverride {
                                    Self.setPropertyString(existing, "display-fps-override", displayFPSOverride)
                                }
                                self.handleConfig = HandleConfiguration(
                                    widValue: widValue,
                                    forceHardwareDecode: forceHardwareDecode,
                                    displayFPSOverride: displayFPSOverride)
                                continuation.resume(returning: canAdoptStandby ? .adoptedStandby : .reusedExistingSessionHandle)
                                return
                            }
                        } else {
                            continuation.resume(returning: canAdoptStandby ? .adoptedStandby : .reusedExistingSessionHandle)
                            return
                        }
                    }
                    let config = HandleConfiguration(
                        widValue: widValue,
                        forceHardwareDecode: forceHardwareDecode,
                        displayFPSOverride: displayFPSOverride)
                    // Keep the CAMetalLayer strongly retained until after `mpv_terminate_destroy`.
                    self.retainedLayerBox = layerBox
                    self.handleConfig = config
                    switch self.createHandleLocked(config: config) {
                    case .success:
                        let outcome: InitializeOutcome
                        if didDestroyForSurfaceChange && canAdoptStandby {
                            outcome = .standbyFallbackSurfaceChanged
                        } else if standbyStateBeforeInit == .failed {
                            outcome = .standbyFallbackInitFailed
                        } else {
                            outcome = .coldCreated
                        }
                        continuation.resume(returning: outcome)
                    case .failure(let error):
                        self.releaseLayerBoxOnMain()
                        continuation.resume(throwing: error)
                    }
                }
            }
        }

        private static var pacingEnabled: Bool {
            #if targetEnvironment(simulator)
                // Without presentation timestamps a simulator would report a permanent stall.
                false
            #else
                MPVAutoRateBenchConfig.fromArguments() != nil
                    || UserDefaults.standard.bool(forKey: LibraryStore.playerPerformanceOverlayEnabledKey)
            #endif
        }

        private func startPacingIfEnabled(_ handle: OpaquePointer, rate: Double) {
            guard Self.pacingEnabled else {
                if pacing != nil { disablePacing(handle) }
                return
            }
            if pacing == nil {
                pacing = MPVPacingDiagnostics(enabled: true)
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.setEventHandler { [weak self] in
                    guard let self, let handle = self.mpv, let layer = self.retainedLayerBox?.layer else { return }
                    guard Self.pacingEnabled else { return self.disablePacing(handle) }
                    if let line = self.pacing?.sample(at: CACurrentMediaTime(), drawable: layer.drawableSize,
                                                     property: { Self.stringProperty(handle, $0) }) {
                        PlayerMetricsLog.diagnostic(line + " " + MPVNativeSpeedABI.nonrefDebugState(handle).logFields)
                    }
                }
                pacingTimer = timer
                timer.activate()
                pacingPreferenceObserver = NotificationCenter.default.addObserver(
                    forName: UserDefaults.didChangeNotification, object: UserDefaults.standard, queue: nil
                ) { [weak self] _ in
                    guard !Self.pacingEnabled else { return }
                    self?.queue.async { [weak self] in
                        guard let self, let handle = self.mpv, self.pacing != nil else { return }
                        self.disablePacing(handle)
                    }
                }
                // Only applied speed changes should split a segment, regardless of who requested them.
                mpv_observe_property(handle, Self.pacingSpeedID, "speed", MPV_FORMAT_DOUBLE)
            }
            pacingBoundary(.load(rate: rate), handle)
        }

        private func disablePacing(_ handle: OpaquePointer) {
            pacingTimer?.cancel()
            pacingTimer = nil
            if let pacingPreferenceObserver {
                NotificationCenter.default.removeObserver(pacingPreferenceObserver)
                self.pacingPreferenceObserver = nil
            }
            mpv_unobserve_property(handle, Self.pacingSpeedID)
            retainedLayerBox?.layer.setPresentationHandler(owner: ObjectIdentifier(self), handler: nil)
            pacing = nil
        }

        private func pacingBoundary(_ boundary: MPVPacingDiagnostics.Boundary, _ handle: OpaquePointer) {
            guard let previous = pacing?.segment, let layer = retainedLayerBox?.layer else { return }
            guard Self.pacingEnabled else { return disablePacing(handle) }
            if let closing = pacing?.transition(boundary, at: CACurrentMediaTime(), drawable: layer.drawableSize,
                                                property: { Self.stringProperty(handle, $0) }) {
                PlayerMetricsLog.diagnostic(closing + " " + MPVNativeSpeedABI.nonrefDebugState(handle).logFields)
            }
            guard let segment = pacing?.segment, segment != previous else { return }
            if case .stop = boundary {
                PlayerMetricsLog.diagnostic("event=mpvDiagV2Segment seg=\(segment) reason=stop")
                disablePacing(handle)
                return
            }
            layer.setPresentationHandler(owner: ObjectIdentifier(self)) { [weak self] time in
                self?.queue.async { [weak self] in
                    self?.pacing?.record(presentedTime: time, segment: segment)
                }
            }
            pacingTimer?.schedule(deadline: .now() + 1, repeating: .seconds(1))
        }

        fileprivate func loadMedia(_ request: MPVLoadRequest, startupTapSignal: MPVStartupTapPositionSignal? = nil,
                       nativeTapContext: MPVNativeStartupTapContext? = nil,
                       referencePermit:SharedReferenceNativeQueuePermit?=nil) {
            let receiptFence=positionCacheLock.withLock { state -> SharedAudioReceiptEpochFence in
                state = MPVPositionCacheState(generation: request.generation, startupTapSignal: startupTapSignal)
                return .init(generation:state.generation,seekEpoch:state.seekGeneration)
            }
            queue.async { [weak self] in
                guard let self, !self.isShutDown, let handle = self.mpv else { return }
                self.cancelStartupTapRecheckLocked()
                self.nativeStartupTap.begin(nativeTapContext)
                func rejectRetiredReference(_ permit:SharedReferenceNativeQueuePermit,configured:Bool) {
                    request.backupProbeLease?.dispose();request.mobileLocalAudio?.discard()
                    if configured,self.currentGeneration==request.generation {
                        self.cancelAudioRecovery(handle,discardAcceptedLocalAudio:true)
                        self.fileLoadedGeneration=nil;self.audioStartupTrace=nil
                    }
                    self.positionCacheLock.withLock{$0.markFileEnded(generation:request.generation)}
                    self.eventHandler(request.generation,[.referenceNativeQueueRetired(permit.id)])
                }
                func generationCurrent()->Bool {
                    self.positionCacheLock.withLock{$0.generation==request.generation}
                }
                if let permit=referencePermit,(!generationCurrent() || !permit.permitsPending(generation:request.generation)) {
                    rejectRetiredReference(permit,configured:false);return
                }
                let submittedURLs=[request.primaryURL]+request.audioFiles+(request.fallbackAudio ?? [])+[request.deferredInitialPrimary].compactMap{$0}
                guard submittedURLs.compactMap(URL.init(string:)).allSatisfy({ SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0) }) else {
                    request.backupProbeLease?.dispose()
                    self.cancelAudioRecovery(handle)
                    self.playlistLoadEpoch = MPVPlaylistLoadEpochState()
                    _=Self.runCommand(handle,["stop"])
                    self.eventHandler(request.generation,[.loadCommandResult(code:-1,message:MPVLoadRequest.mediaPolicyExcludedMessage,submittedAt:CACurrentMediaTime())])
                    return
                }
                // Discard stale events from any prior load before advancing generation.
                var drainedPriorEntryID: Int64 = 0
                while let event = mpv_wait_event(handle, 0), event.pointee.event_id != MPV_EVENT_NONE {
                    switch event.pointee.event_id {
                    case MPV_EVENT_SHUTDOWN:
                        if self.pacing != nil { self.pacingBoundary(.stop, handle) }
                        return
                    case MPV_EVENT_START_FILE:
                        if let data = event.pointee.data {
                            let entryID = data.assumingMemoryBound(to: mpv_event_start_file.self).pointee.playlist_entry_id
                            drainedPriorEntryID = max(drainedPriorEntryID, entryID)
                        }
                    case MPV_EVENT_END_FILE:
                        if let data = event.pointee.data {
                            let entryID = data.assumingMemoryBound(to: mpv_event_end_file.self).pointee.playlist_entry_id
                            drainedPriorEntryID = max(drainedPriorEntryID, entryID)
                        }
                    default:
                        break
                    }
                }
                let currentPlayingEntryID: Int64 = Self.int64Property(handle, "playlist-playing-pos").flatMap { pos in
                    guard pos >= 0 else { return nil }
                    return Self.int64Property(handle, "playlist/\(pos)/id")
                } ?? 0
                let pendingFirstEntryID: Int64 = (Self.int64Property(handle, "playlist-count") == 1)
                    ? (Self.int64Property(handle, "playlist/0/id") ?? 0) : 0
                let priorEntryIDHint = max(drainedPriorEntryID, currentPlayingEntryID, pendingFirstEntryID)

                self.startPacingIfEnabled(handle, rate: request.playbackRate)
                self.cancelAudioRecovery(handle, discardAcceptedLocalAudio: true)
                self.activeLoadRequest = request
                self.referenceRetainedEligible=request.referenceRetainedAudioPlan != nil
                self.referenceRetainedSawRestart=false
                self.referenceRetainedObservedAdvance=false
                self.pendingLocalAudioSeek = nil
                let hasDeferredPrimary = request.deferredInitialPrimary != nil
                self.backupProbeLease = request.backupProbeLease
                self.mobileLocalAudio = request.mobileLocalAudio
                self.mobileLocalTokenURL = nil
                self.acceptedMobileLocalAudioOwner = nil
                self.acceptedMobileLocalAudioSeekEpoch = 0
                let verifiesExternalAudio = request.awaitingOverlappedAudio || request.fallbackAudio != nil || hasDeferredPrimary
                let isResume = request.resumeTime > 0.25
                if request.awaitingOverlappedAudio {
                    self.audioStartup.beginAwaitingPrecheck(
                        mediaURL: request.primaryURL,
                        outerBudget: request.outerAudioBudgetSeconds,
                        isResume: isResume)
                    self.audioReceiptFence = receiptFence
                } else {
                    self.audioStartup.begin(mediaURL: verifiesExternalAudio ? request.primaryURL : nil,
                        primary: request.fallbackAudio == nil ? nil : request.audioFiles.first,
                        deferred: request.deferredInitialPrimary, fallback: request.fallbackAudio ?? [],
                        outerBudget: request.outerAudioBudgetSeconds,
                        isPrimary: hasDeferredPrimary || !request.audioFiles.isEmpty,
                        receipt: request.audioAttemptReceipt,
                        isResume: isResume)
                    self.audioReceiptFence = request.audioAttemptReceipt == nil ? nil : receiptFence
                }
                self.recordedFailureAudioURL = nil
                self.audioRecoveryScope = verifiesExternalAudio ? request.audioRecoveryScope : nil
                self.exhaustedAudioRecovery = false
                self.recoveryHeaders = request.recoveryHeaders
                self.directVideoOnlyOpenCandidate = nil
                self.playlistLoadEpoch.beginLoad(
                    generation: request.generation,
                    expectedPath: request.primaryURL,
                    priorEntryIDHint: priorEntryIDHint > 0 ? priorEntryIDHint : nil)
                self.currentGeneration = request.generation
                self.didScheduleAudioOutputSample = false
                self.audioOutputPauseFence = 0
                self.fileLoadedGeneration = nil
                self.cacheObservationWorkItem?.cancel()
                self.cacheObservationWorkItem = nil

                Self.setFlagProperty(handle, "pause", true)
                Self.setPropertyString(handle, "hwdec", request.forceHardwareDecode ? "videotoolbox" : "auto")
                let videoMode = request.isVideoEnabled ? "auto" : "no"
                self.lastVideoTrackMode = videoMode
                Self.setPropertyString(handle, "vid", videoMode)

                Self.setStringMap(
                    handle,
                    name: "stream-lavf-o",
                    entries: MPVSharedHTTPPolicy.weakNetworkStreamLavfOptionPairs())
                Self.setPropertyString(handle, "referrer", request.headers.referrer ?? "")
                Self.setPropertyString(handle, "user-agent", request.headers.userAgent ?? "")
                let headerFieldsStatus = Self.setStringArray(handle, name: "http-header-fields", values: request.headers.headerFields)
                let audioFilesStatus = Self.setStringArray(handle, name: "audio-files", values: (hasDeferredPrimary || request.awaitingOverlappedAudio) ? [] : request.audioFiles)

                let startValue: String
                if let benchStart = self.autoBenchConfig?.startSeconds {
                    startValue = String(format: "%.3f", benchStart)
                } else if request.resumeTime > 0.1, request.resumeAuthorization?() != false {
                    startValue = String(format: "%.3f", request.resumeTime)
                } else {
                    if request.resumeTime > 0.1 { request.onResumeTargetRejected?() }
                    startValue = "none"
                }
                Self.setPropertyString(handle, "start", startValue)
                self.cancelAutoBench()

                // A new load gates any older speed command without touching
                // the audio route; the generation lives on this mpv handle.
                let resolvedAudioBuffer = MPVPlayerRenderingEngine.resolvedAudioBufferOption()
                if self.lastAppliedAudioBufferOption != resolvedAudioBuffer {
                    Self.setPropertyString(handle, "audio-buffer", resolvedAudioBuffer)
                    self.lastAppliedAudioBufferOption = resolvedAudioBuffer
                }
                if !MPVPlayerRenderingEngine.requiresAudioTimeStretchFilter(for: request.playbackRate),
                   self.hasAppliedScaletempoFilter
                {
                    Self.setPropertyString(handle, "af", "")
                    self.hasAppliedScaletempoFilter = false
                }
                self.gateSpeedLocked(handle)
                _ = self.applySpeedLocked(handle, rate: request.playbackRate)
                self.lastVolumePercent = request.volumePercent
                self.lastMuted = request.isMuted
                self.lastAspect = request.aspect
                Self.setDoubleProperty(handle, "volume", request.volumePercent)
                Self.setFlagProperty(handle, "mute", request.isMuted)
                Self.setFlagProperty(handle, "keepaspect", request.aspect.keepAspect)
                Self.setDoubleProperty(handle, "panscan", request.aspect.panscan)
                Self.setPropertyString(handle, "video-crop", "")

                let loadSubmittedAt = CACurrentMediaTime()
                if headerFieldsStatus < 0 || (!hasDeferredPrimary && !request.awaitingOverlappedAudio && !request.audioFiles.isEmpty && audioFilesStatus < 0) {
                    let status = headerFieldsStatus < 0 ? headerFieldsStatus : audioFilesStatus
                    self.fileLoadedGeneration = nil
                    self.audioStartupTrace = nil
                    self.positionCacheLock.withLock { $0.markFileEnded(generation: request.generation) }
                    self.eventHandler(request.generation, [.loadCommandResult(code: status, message: Self.errorString(status), submittedAt: loadSubmittedAt)])
                    return
                }
                self.audioStartup.loadStart = self.audioStartup.active ? DispatchTime.now() : nil
                if self.audioStartup.active,request.isVideoEnabled {
                    self.audioStartupTrace=MPVAudioStartupTrace(generation:request.generation,seekEpoch:0,loadAt:loadSubmittedAt)
                }
                // Last possible check before libmpv sees an approved path. No
                // MainActor hop, await, new URL, or replacement grant here.
                if let permit=referencePermit,(!generationCurrent() || !permit.claim(generation:request.generation)) {
                    rejectRetiredReference(permit,configured:true);return
                }
                let loadStatus = Self.runCommand(handle, ["loadfile", request.primaryURL, "replace"])
                if loadStatus >= 0 {
                    self.audioStartup.markInitialLoadSubmitted()
                    let count = Self.int64Property(handle, "playlist-count")
                    let firstEntryID = count == 1 ? Self.int64Property(handle, "playlist/0/id") : nil
                    let entryConfirmed = self.playlistLoadEpoch.confirmExpectedEntryID(
                        playlistCount: count,
                        firstEntryID: firstEntryID)
                    if entryConfirmed, (hasDeferredPrimary || request.awaitingOverlappedAudio), audioFilesStatus >= 0, request.isVideoEnabled {
                        self.directVideoOnlyOpenCandidate = request.directVideoOpenCandidate
                    }
                } else {
                    self.fileLoadedGeneration = nil
                    self.audioStartupTrace = nil
                    self.positionCacheLock.withLock { $0.markFileEnded(generation: request.generation) }
                }
                let loadEvent: MPVRuntimeEvent = loadStatus < 0
                    ? .loadCommandResult(code: loadStatus, message: Self.errorString(loadStatus), submittedAt: loadSubmittedAt)
                    : .loadCommandResult(code: 0, message: "accepted", submittedAt: loadSubmittedAt)
                if let permit=referencePermit {
                    self.eventHandler(request.generation,[.referenceNativeQueueIssued(permit.id),loadEvent])
                }else {self.eventHandler(request.generation,[loadEvent])}
                if let pacing = self.pacing, Self.pacingEnabled, let layer = self.retainedLayerBox?.layer {
                    PlayerMetricsLog.diagnostic(pacing.header(drawable: layer.drawableSize,
                        property: { Self.stringProperty(handle, $0) }))
                }
            }
        }

        private func cancelAutoBench() {
            autoBenchWorkItem?.cancel()
            autoBenchWorkItem = nil
            autoBenchStarted = false
        }

        private func startAutoBenchIfNeeded(_ handle: OpaquePointer) {
            guard let config = autoBenchConfig, !autoBenchStarted else { return }
            guard Self.stringProperty(handle, "pause") == "no" else { return }
            autoBenchStarted = true
            let spec = config.steps.map { "\($0.rate):\($0.seconds)" }.joined(separator: ",")
            PlayerMetricsLog.diagnostic("event=autoBench tag=\(config.tag) phase=start steps=\(spec)")
            scheduleAutoBenchStep(index: 0, config: config)
        }

        private func scheduleAutoBenchStep(index: Int, config: MPVAutoRateBenchConfig) {
            guard !isShutDown, autoBenchStarted else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.isShutDown, self.autoBenchStarted, let handle = self.mpv else { return }
                if index >= config.steps.count {
                    _ = self.applySpeedLocked(handle, rate: 1.0)
                    PlayerMetricsLog.diagnostic("event=autoBench tag=\(config.tag) phase=done")
                    self.autoBenchWorkItem = nil
                    return
                }
                let step = config.steps[index]
                let status = self.applySpeedLocked(handle, rate: step.rate)
                PlayerMetricsLog.diagnostic("event=autoBench tag=\(config.tag) phase=step index=\(index) rate=\(step.rate) durationS=\(step.seconds) status=\(status)")
                self.scheduleAutoBenchStep(index: index + 1, config: config)
            }
            autoBenchWorkItem = work
            let delay: TimeInterval = index == 0 ? 1.0 : config.steps[index - 1].seconds
            queue.asyncAfter(deadline: .now() + delay, execute: work)
        }

        func clearAudioStartupTrace() {
            queue.async { [weak self] in
                self?.audioStartupTrace = nil
            }
        }

        private static func audioOutputFields(_ handle: OpaquePointer) -> String {
            func number(_ key: String) -> String {
                guard let n = doubleProperty(handle, key), n.isFinite else { return "unknown" }
                return String(format: "%.3f", n)
            }
            func token(_ key: String) -> String {
                guard let value = stringProperty(handle, key), !value.isEmpty,
                      value.count <= 48, value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) })
                else { return "unknown" }
                return value
            }
            let mute = flagProperty(handle, "mute").map { $0 ? "1" : "0" } ?? "unknown"
            return "volume=\(number("volume")) mute=\(mute) ao=\(token("current-ao")) audioCodec=\(token("audio-codec-name")) outFormat=\(token("audio-out-params/format")) outRate=\(number("audio-out-params/samplerate")) audioPTS=\(number("audio-pts")) timePos=\(number("time-pos"))"
        }

        private func captureAudioOutputAfterUnpause(_ handle: OpaquePointer, unpauseStatus: Int32) {
            let generation = currentGeneration
            let fence = positionCacheLock.withLock { ($0.generation, $0.seekGeneration, $0.requestedSeekTarget != nil) }
            guard !didScheduleAudioOutputSample, unpauseStatus >= 0, fileLoadedGeneration == generation,
                  fence.0 == generation, !fence.2 else { return }
            didScheduleAudioOutputSample = true
            let pauseFence = audioOutputPauseFence
            // Defer initial audio-output property snapshot past the first-frame/AO-open critical window
            // so synchronous mpv_get_property reads never contend with ao_audiounit on libmpv's core lock.
            queue.asyncAfter(deadline: .now() + .milliseconds(350)) { [weak self] in
                guard let self, !self.isShutDown, self.currentGeneration == generation,
                      self.fileLoadedGeneration == generation, self.audioOutputPauseFence == pauseFence,
                      self.positionCacheLock.withLock({ $0.generation == generation && $0.seekGeneration == fence.1 && $0.requestedSeekTarget == nil }),
                      let handle = self.mpv, Self.flagProperty(handle, "pause") == false else { return }
                self.eventHandler(generation, [.audioOutputDiagnostic("phase=unpause \(Self.audioOutputFields(handle))", fence.1)])
            }
            queue.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, !self.isShutDown, self.currentGeneration == generation,
                      self.fileLoadedGeneration == generation, self.audioOutputPauseFence == pauseFence, let handle = self.mpv,
                      self.positionCacheLock.withLock({ $0.generation == generation && $0.seekGeneration == fence.1 && $0.requestedSeekTarget == nil }),
                      Self.flagProperty(handle, "pause") == false else { return }
                self.eventHandler(generation, [.audioOutputDiagnostic("phase=unpausePlus2s \(Self.audioOutputFields(handle))", fence.1)])
            }
        }

        func setPaused(_ paused: Bool, generation: Int? = nil) {
            let ticket = generation.flatMap { unpauseAuthorization.ticket(generation: $0, immediate: false) }
            queue.async { [weak self] in
                guard let self, !self.isShutDown, let handle = self.mpv else { return }
                if paused {
                    self.cancelStartupTapRecheckLocked()
                    self.nativeStartupTap.clear()
                    Self.setFlagProperty(handle, "pause", true)
                    if self.lastAudioSilencedAt == nil {
                        self.lastAudioSilencedAt = CACurrentMediaTime()
                    }
                    self.audioOutputPauseFence &+= 1
                    self.audioStartupTrace = nil
                    return
                }
                guard !self.audioStartup.active, !self.exhaustedAudioRecovery,
                      generation == self.currentGeneration, let ticket else { return }
                if self.lastSpeedStatus < 0 {
                    _ = self.applySpeedLocked(handle, rate: self.lastRequestedSpeed)
                }
                guard self.unpauseAuthorization.isCurrent(ticket) else { return }
                let status = Self.setFlagProperty(handle, "pause", false)
                if status >= 0, !self.lastMuted, self.lastVolumePercent > 0.01 {
                    self.lastAudioSilencedAt = nil
                }
                self.captureAudioOutputAfterUnpause(handle, unpauseStatus: status)
                if status >= 0, self.nativeStartupTap.isActive {
                    self.nativeStartupTap.isPaused = false
                    if let coreIdle = Self.flagProperty(handle, "core-idle") {
                        self.nativeStartupTap.isCoreIdle = coreIdle
                    }
                    if let pausedForCache = Self.flagProperty(handle, "paused-for-cache") {
                        self.nativeStartupTap.isPausedForCache = pausedForCache
                    }
                    if let pos = Self.doubleProperty(handle, MPVObservedProperty.timePos.name), pos.isFinite, pos >= 0 {
                        var immediateBatch: [MPVRuntimeEvent] = []
                        self.evaluateNativeStartupTapLocked(position: pos, source: "nativeUnpause", into: &immediateBatch)
                        if !immediateBatch.isEmpty {
                            self.eventHandler(self.currentGeneration, immediateBatch)
                        }
                    }
                    if self.nativeStartupTap.isActive {
                        self.scheduleStartupVideoAdvanceRecheckLocked(for: self.currentGeneration)
                    }
                }
                if let trace=self.activeAudioStartupTrace(),trace.readyAt != nil {
                    self.eventHandler(self.currentGeneration,[.audioStartupDiagnostic("phase=unpauseCommand rc=\(status) \(trace.fields(at:CACurrentMediaTime()))",trace.seekEpoch)])
                    self.audioStartupTrace=nil
                }
            }
        }

        func setSpeed(_ speed: Double, temporaryRateTrace: MPVTemporaryRateEdgeTrace? = nil) {
            queue.async { [weak self] in
                guard let self, !self.isShutDown, let handle = self.mpv else { return }
                guard let temporaryRateTrace else {
                    _ = self.applySpeedLocked(handle, rate: speed)
                    return
                }
                let setBeganAt = CACurrentMediaTime()
                let status = self.applySpeedLocked(handle, rate: speed)
                let setReturnedAt = CACurrentMediaTime()
                Task.detached(priority: .utility) {
                    PlayerMetricsLog.diagnostic(temporaryRateTrace.message(
                        setBeganAt: setBeganAt, setReturnedAt: setReturnedAt, status: status))
                }
            }
        }

        /// Only for an actual AVAudioSession route change: advance the
        /// generation and ask MPV/core to rebuild the AO and revalidate route
        /// latency/capabilities. Never called from seek or loadMedia.
        func revalidateAudioRoute() {
            queue.async { [weak self] in
                guard let self, !self.isShutDown, let handle = self.mpv else { return }
                MPVNativeSpeedABI.revalidateAudioRoute(handle, generation: &self.speedGeneration)
            }
        }

        /// Generation-only gate for load/seek; does not mark a route invalid.
        private func gateSpeedLocked(_ handle: OpaquePointer) {
            MPVNativeSpeedABI.gate(handle, generation: &self.speedGeneration)
        }

        @discardableResult
        private func applySpeedLocked(_ handle: OpaquePointer, rate: Double) -> Int32 {
            if MPVPlayerRenderingEngine.requiresAudioTimeStretchFilter(for: rate), !self.hasAppliedScaletempoFilter {
                if Self.setPropertyString(handle, "af", MPVPlayerRenderingEngine.audioFilterOption) >= 0 {
                    self.hasAppliedScaletempoFilter = true
                }
            }
            let status = MPVNativeSpeedABI.setSpeed(handle, rate: rate, generation: &self.speedGeneration).status
            self.lastRequestedSpeed = rate
            self.lastSpeedStatus = status
            // Keep this on the speed queue, including the paused setup before loadfile.
            // Changing vd-lavc-* at runtime would rebuild the video chain and seek.
            if let mode = MPVFrameDropPolicy.mode(for: rate, speedStatus: status) {
                Self.setPropertyString(handle, "framedrop", mode)
            }
            if status >= 0 {
                let prefersConservative = PlaybackEnvironment.current.shouldPreferConservativePlayback
                let target=MPVDemuxerBufferPolicy.rateTarget(profile:.mobile,playbackRate:rate,
                    prefersConservativePlayback:prefersConservative)
                let scaledCacheSecs=target?.cacheSecs ?? self.lastAppliedCacheSecs
                let scaledHysteresisSecs=target?.hysteresisSecs ?? self.lastAppliedHysteresisSecs
                if scaledCacheSecs != self.lastAppliedCacheSecs {
                    Self.setDoubleProperty(handle, "cache-secs", Double(scaledCacheSecs))
                    self.lastAppliedCacheSecs = scaledCacheSecs
                }
                if scaledHysteresisSecs != self.lastAppliedHysteresisSecs {
                    Self.setDoubleProperty(handle, "demuxer-hysteresis-secs", Double(scaledHysteresisSecs))
                    self.lastAppliedHysteresisSecs = scaledHysteresisSecs
                }
            }
            return status
        }

        func setAudioState(volumePercent: Double, isMuted: Bool) {
            queue.async { [weak self] in
                guard let self, !self.isShutDown else { return }
                self.lastVolumePercent = volumePercent
                self.lastMuted = isMuted
                guard let handle = self.mpv else { return }
                Self.setDoubleProperty(handle, "volume", volumePercent)
                Self.setFlagProperty(handle, "mute", isMuted)
                if isMuted || volumePercent <= 0.01 {
                    if self.lastAudioSilencedAt == nil { self.lastAudioSilencedAt = CACurrentMediaTime() }
                } else if Self.flagProperty(handle, "pause") == false {
                    self.lastAudioSilencedAt = nil
                }
            }
        }

        /// Ramps volume smoothly to 0 on the off-MainActor runtime queue before muting/pausing
        /// so CoreAudio's `ao_audiounit` never suffers a hard non-zero DC-step click on navigation exit.
        private func rampAudioToSilenceLocked(_ handle: OpaquePointer, ensureRenderQuantumFlush: Bool) {
            let isUnpaused = Self.flagProperty(handle, "pause") == false
            let wasAudible = isUnpaused && !self.lastMuted && self.lastVolumePercent > 0.01
            if wasAudible {
                let baseVolume = self.lastVolumePercent
                for factor in [0.60, 0.25, 0.0] {
                    Self.setDoubleProperty(handle, "volume", baseVolume * factor)
                    usleep(6_000)
                }
                Self.setFlagProperty(handle, "mute", true)
                self.lastVolumePercent = 0
                self.lastMuted = true
                self.lastAudioSilencedAt = CACurrentMediaTime()
            } else if !self.lastMuted || self.lastVolumePercent > 0.01 {
                Self.setDoubleProperty(handle, "volume", 0)
                Self.setFlagProperty(handle, "mute", true)
                self.lastVolumePercent = 0
                self.lastMuted = true
                if self.lastAudioSilencedAt == nil { self.lastAudioSilencedAt = CACurrentMediaTime() }
            }
            if ensureRenderQuantumFlush, let silencedAt = self.lastAudioSilencedAt {
                let elapsed = CACurrentMediaTime() - silencedAt
                let minimumFlushSeconds = 0.025
                if elapsed < minimumFlushSeconds {
                    let remainingMicros = useconds_t(max(0, min(minimumFlushSeconds - elapsed, minimumFlushSeconds)) * 1_000_000)
                    if remainingMicros > 0 { usleep(remainingMicros) }
                }
            }
        }

        func softMuteAndPauseForNavigation() {
            queue.async { [weak self] in
                guard let self, !self.isShutDown, let handle = self.mpv else { return }
                self.cancelStartupTapRecheckLocked()
                self.nativeStartupTap.clear()
                self.audioOutputPauseFence &+= 1
                self.audioStartupTrace = nil
                self.rampAudioToSilenceLocked(handle, ensureRenderQuantumFlush: false)
                Self.setFlagProperty(handle, "pause", true)
            }
        }

        func setAspect(_ aspect: MPVVideoAspectConfiguration) {
            queue.async { [weak self] in
                guard let self, !self.isShutDown else { return }
                self.lastAspect = aspect
                guard let handle = self.mpv else { return }
                Self.setFlagProperty(handle, "keepaspect", aspect.keepAspect)
                Self.setDoubleProperty(handle, "panscan", aspect.panscan)
            }
        }

        func setVideoTrackMode(_ mode: String) {
            queue.async { [weak self] in
                guard let self, !self.isShutDown else { return }
                self.lastVideoTrackMode = mode
                guard let handle = self.mpv else { return }
                Self.setPropertyString(handle, "vid", mode)
            }
        }

        func triggerSurfaceResizeReconfig(cropOption: String, refreshPausedFrame: Bool) {
            queue.async { [weak self] in
                guard let self, !self.isShutDown, let handle = self.mpv else { return }
                Self.setPropertyString(handle, "video-crop", cropOption)
                if refreshPausedFrame {
                    self.refreshPausedFrameSafelyLocked(handle)
                }
            }
        }

        func refreshPausedFrameIfNeeded() {
            queue.async { [weak self] in
                guard let self, !self.isShutDown, let handle = self.mpv else { return }
                self.refreshPausedFrameSafelyLocked(handle)
            }
        }

        private func refreshPausedFrameSafelyLocked(_ handle: OpaquePointer) {
            guard self.fileLoadedGeneration == self.currentGeneration else { return }
            let isPaused = Self.flagProperty(handle, "pause") == true
            guard MPVPlayerRenderingEngine.canRunPausedFrameRedrawSeek(
                isMPVPaused: isPaused,
                hasAcceptedLocalAudio: self.acceptedMobileLocalAudioOwner != nil,
                hasPendingExperimentalAudioAttach: self.audioStartup.experimentalRelayCommandID != nil
            ) else { return }
            if self.pacing != nil { self.pacingBoundary(.seek, handle) }
            _ = Self.runCommand(handle, ["seek", "0", "relative+exact"])
        }

        private static let configureMoltenVKEnvOnce: Void = {
            setenv("MVK_CONFIG_RESUME_LOST_DEVICE", "1", 1)
        }()

        func suspendVideoOutputAsync(pausePlayback: Bool, completion: @escaping @Sendable () -> Void) {
            let work = { [weak self] in
                defer { completion() }
                guard let self, !self.isShutDown, let handle = self.mpv else { return }
                if pausePlayback {
                    self.cancelStartupTapRecheckLocked()
                    self.nativeStartupTap.clear()
                    self.audioStartupTrace = nil
                    Self.setFlagProperty(handle, "pause", true)
                }
                Self.setPropertyString(handle, "vid", "no")
            }
            if DispatchQueue.getSpecific(key: Self.queueKey) == Self.queueValue {
                work()
            } else {
                queue.async {
                    work()
                }
            }
        }

        func suspendVideoOutputSynchronously(pausePlayback: Bool, timeoutSeconds: TimeInterval = 0.5) {
            if DispatchQueue.getSpecific(key: Self.queueKey) == Self.queueValue {
                suspendVideoOutputAsync(pausePlayback: pausePlayback, completion: {})
            } else {
                let semaphore = DispatchSemaphore(value: 0)
                suspendVideoOutputAsync(pausePlayback: pausePlayback) {
                    semaphore.signal()
                }
                _ = semaphore.wait(timeout: .now() + max(0.05, timeoutSeconds))
            }
        }

        func seek(to target: TimeInterval, keyframesOnly: Bool = false,
                  authorization: (@Sendable () -> Bool)? = nil,
                  onNativeCommandIssued: (@Sendable (Double) -> Void)? = nil,
                  completion: (@Sendable () -> Void)? = nil) {
            let (generation, epoch) = positionCacheLock.withLock { ($0.generation, $0.seekGeneration) }
            let mode = keyframesOnly ? "absolute+keyframes" : "absolute"
            let targetString = String(format: "%.3f", max(target, 0))
            queue.async { [weak self] in
                defer { completion?() }
                guard let self, !self.isShutDown else { return }
                // libmpv seek/restart events have no command ID. Drain prior events BEFORE
                // capturing `self.mpv` because draining may retire and recreate the handle
                // (possibly at the same heap address).
                self.drainEventsOnQueue()
                guard !self.isShutDown,
                      generation == self.currentGeneration,
                      let handle = self.mpv
                else { return }
                self.referenceRetainedOffer=nil;self.referenceRetainedEligible=false
                let activeIncarnation = self.handleIncarnation
                let activeAddress = UInt(bitPattern: handle)
                guard self.handleIncarnationState.matches(
                    incarnation: activeIncarnation,
                    address: activeAddress)
                else { return }
                guard self.positionCacheLock.withLock({ state in
                    state.generation == generation && generation == self.currentGeneration && state.seekGeneration == epoch
                        && state.requestedSeekTarget == target
                        && !state.isSeekSubmitted(epoch)
                }) else { return }
                if authorization?() == false {
                    self.positionCacheLock.withLock { $0.submitted(epoch, succeeded: false) }
                    return
                }
                if self.audioStartup.experimentalRelayCommandID != nil, self.acceptedMobileLocalAudioOwner == nil {
                    // A history seek's authority must never be lost in the
                    // legacy user-seek coalescing slot.
                    if authorization != nil {
                        self.positionCacheLock.withLock { $0.submitted(epoch, succeeded: false) }
                        return
                    }
                    // Initial local audio attach is still in-flight/unverified: coalesce and retain
                    // the latest seek target instead of discarding mobileLocalAudio underneath it.
                    self.pendingLocalAudioSeek = SharedPendingLocalAudioSeek(
                        generation: generation,
                        seekEpoch: epoch,
                        target: target,
                        keyframesOnly: keyframesOnly)
                    return
                }
                if self.pacing != nil { self.pacingBoundary(.seek, handle) }
                self.gateSpeedLocked(handle)
                if let local = self.mobileLocalAudio {
                    if self.acceptedMobileLocalAudioOwner == local.owner {
                        self.acceptedMobileLocalAudioSeekEpoch &+= 1
                        if !local.relay.advanceExperimentalAudioSeek(for: local.owner, to: self.acceptedMobileLocalAudioSeekEpoch) {
                            self.positionCacheLock.withLock { state in
                                guard state.generation == self.currentGeneration else { return }
                                state.submitted(epoch, succeeded: false)
                            }
                            let event = self.retireAcceptedLocalAudioSeek(handle, target: target, rawURL: local.raw.absoluteString)
                            self.eventHandler(self.currentGeneration, [event])
                            return
                        }
                    } else {
                        local.discard()
                        self.mobileLocalAudio = nil
                        self.mobileLocalTokenURL = nil
                        self.acceptedMobileLocalAudioOwner = nil
                        self.acceptedMobileLocalAudioSeekEpoch = 0
                    }
                }
                guard authorization?() != false else {
                    self.positionCacheLock.withLock { $0.submitted(epoch, succeeded: false) }
                    return
                }
                onNativeCommandIssued?(CACurrentMediaTime())
                let status = Self.runCommand(handle, ["seek", targetString, mode])
                self.positionCacheLock.withLock { state in
                    guard state.generation == self.currentGeneration else { return }
                    state.submitted(epoch, succeeded: status >= 0)
                }
                if status < 0 { self.scheduleDemuxerCacheObservation(force: true) }
            }
        }

        func shutdownAsync(onMainCleanup: (@MainActor @Sendable () -> Void)? = nil) {
            standbyInitStateLock.withLock { state in
                state.isShutDown = true
                state.readyConfig = nil
            }
            positionCacheLock.withLock { $0 = MPVPositionCacheState() }
            queue.async { [self] in
                guard !self.isShutDown else {
                    if let onMainCleanup {
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated { onMainCleanup() }
                        }
                    }
                    return
                }
                self.isShutDown = true
                self.standbyHandleAvailableForAdoption = false
                self.cancelStartupTapRecheckLocked()
                self.nativeStartupTap.clear()
                self.activeLoadRequest = nil
                self.pendingLocalAudioSeek = nil
                self.fileLoadedGeneration = nil
                self.playlistLoadEpoch = MPVPlaylistLoadEpochState()
                self.directVideoOnlyOpenCandidate = nil
                self.cacheObservationWorkItem?.cancel()
                self.cacheObservationWorkItem = nil
                self.cancelAutoBench()
                if let handle = self.mpv {
                    if self.pacing != nil { self.pacingBoundary(.stop, handle) }
                    self.cancelAudioRecovery(handle, discardAcceptedLocalAudio: true)
                    // Foreground stop is intentionally asynchronous. The
                    // runtime queue performs a bounded off-MainActor audio silence
                    // flush and GPU detach before destroying mpv, preventing pops.
                    self.rampAudioToSilenceLocked(handle, ensureRenderQuantumFlush: true)
                    Self.setFlagProperty(handle, "pause", true)
                    Self.setPropertyString(handle, "vid", "no")
                    mpv_set_wakeup_callback(handle, nil, nil)
                    self.mpv = nil
                    self.handleIncarnationState.markDestroyed()
                    mpv_terminate_destroy(handle)
                }
                if let token = self.wakeupToken {
                    self.wakeupToken = nil
                    Unmanaged<MPVWakeupBox>.fromOpaque(token).release()
                }
                self.releaseLayerBoxOnMain(additionalCleanup: onMainCleanup)
            }
        }

        private func releaseLayerBoxOnMain(additionalCleanup: (@MainActor @Sendable () -> Void)? = nil) {
            let layerBox = retainedLayerBox
            retainedLayerBox = nil
            guard layerBox != nil || additionalCleanup != nil else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    additionalCleanup?()
                }
                _ = layerBox
            }
        }

        private func cancelAudioRecovery(_ handle: OpaquePointer,preservesStartupTrace:Bool=false,discardAcceptedLocalAudio:Bool=false) {
            referenceRetainedOffer=nil
            referenceRetainedEligible=false
            if !preservesStartupTrace{audioStartupTrace=nil}
            audioPendingEventTiming=nil
            if let pendingAudioCommand=audioStartup.pendingCommand { mpv_abort_async_command(handle, pendingAudioCommand) }
            let preservesAccepted = !discardAcceptedLocalAudio
                && mobileLocalAudio != nil
                && acceptedMobileLocalAudioOwner == mobileLocalAudio?.owner
            if !preservesAccepted {
                mobileLocalAudio?.discard()
                mobileLocalAudio = nil
                mobileLocalTokenURL = nil
                acceptedMobileLocalAudioOwner = nil
                acceptedMobileLocalAudioSeekEpoch = 0
            }
            audioStartup.reset()
            pendingLocalAudioSeek = nil
            audioReceiptFence=nil
            audioRecoveryTimer?.cancel()
            audioRecoveryTimer = nil
            audioRecoveryEpoch &+= 1
            recordedFailureAudioURL = nil
            audioRecoveryScope = nil
            recoveryHeaders = nil
            backupProbeLease?.dispose()
            backupProbeLease = nil
        }

        func cancelPendingAudioRecovery() {
            queue.async { [weak self] in
                guard let self, !self.isShutDown, let handle = self.mpv else { return }
                self.exhaustedAudioRecovery = false
                self.activeLoadRequest = nil
                self.pendingLocalAudioSeek = nil
                Self.setFlagProperty(handle, "pause", true)
                self.cancelAudioRecovery(handle, discardAcceptedLocalAudio: true)
            }
        }

        private static func stringProperty(_ handle: OpaquePointer, _ key: String) -> String? {
            guard let ptr = mpv_get_property_string(handle, key) else { return nil }
            defer { mpv_free(ptr) }
            return String(cString: ptr)
        }

        private static func doubleProperty(_ handle: OpaquePointer, _ key: String) -> Double? {
            var value: Double = 0
            return mpv_get_property(handle, key, MPV_FORMAT_DOUBLE, &value) >= 0 ? value : nil
        }

        private func scheduleDemuxerCacheObservation(
            force: Bool = false,
            claimedToken: MPVDemuxerCacheToken? = nil
        ) {
            let resolvedToken = positionCacheLock.withLock { state -> MPVDemuxerCacheToken? in
                guard !isShutDown,
                      fileLoadedGeneration == currentGeneration,
                      let token = state.cacheToken,
                      token.mediaGeneration == currentGeneration
                else {
                    if let claimedToken { state.abandonCacheObservation(token: claimedToken) }
                    return nil
                }
                if let claimedToken, token != claimedToken {
                    state.abandonCacheObservation(token: claimedToken)
                }
                return token
            }
            guard let token = resolvedToken else { return }
            if force {
                cacheObservationWorkItem?.cancel()
                cacheObservationWorkItem = nil
            }
            let now = CACurrentMediaTime()
            let remaining = 0.25 - (now - lastCacheObservationAt)
            if !force, remaining > 0 {
                // An old epoch may still have a coalesced work item on this queue.
                // The current demand claim is unique; replace that item rather
                // than leaving the new epoch's claim waiting indefinitely.
                cacheObservationWorkItem?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.cacheObservationWorkItem = nil
                    self.readDemuxerCacheObservation(token: token)
                }
                cacheObservationWorkItem = work
                queue.asyncAfter(deadline: .now() + remaining, execute: work)
                return
            }
            cacheObservationWorkItem?.cancel()
            cacheObservationWorkItem = nil
            readDemuxerCacheObservation(token: token)
        }

        private static func singleEntryPlayingState(_ handle: OpaquePointer) -> (count: Int64?, playingID: Int64?) {
            let count = Self.int64Property(handle, "playlist-count")
            guard count == 1, Self.int64Property(handle, "playlist-playing-pos") == 0 else {
                return (count, nil)
            }
            return (count, Self.int64Property(handle, "playlist/0/id"))
        }

        private func readDemuxerCacheObservation(token: MPVDemuxerCacheToken) {
            guard !isShutDown, let handle = mpv,
                  currentGeneration == token.mediaGeneration,
                  fileLoadedGeneration == token.mediaGeneration,
                  positionCacheLock.withLock({ $0.cacheToken == token }),
                  Self.flagProperty(handle, "seeking") != true else {
                positionCacheLock.withLock { $0.abandonCacheObservation(token: token) }
                return
            }
            let preState = Self.singleEntryPlayingState(handle)
            guard playlistLoadEpoch.matchesLiveSingleEntry(
                playlistCount: preState.count,
                playingEntryID: preState.playingID)
            else {
                fileLoadedGeneration = nil
                positionCacheLock.withLock {
                    $0.abandonCacheObservation(token: token)
                    $0.markFileEnded(generation: token.mediaGeneration)
                }
                return
            }
            let observedAt = CACurrentMediaTime()
            lastCacheObservationAt = observedAt
            let observation = Self.readDemuxerCacheState(handle)
            let postState = Self.singleEntryPlayingState(handle)
            // A user seek or playlist replacement may have arrived during libmpv reads.
            guard Self.flagProperty(handle, "seeking") != true,
                  playlistLoadEpoch.matchesLiveSingleEntry(
                    playlistCount: postState.count,
                    playingEntryID: postState.playingID)
            else {
                positionCacheLock.withLock { $0.abandonCacheObservation(token: token) }
                return
            }
            positionCacheLock.withLock { _ = $0.observeCache(observation, token: token, at: observedAt) }
        }

        private static func nodeMapValue(_ node: mpv_node, key: String) -> mpv_node? {
            guard node.format == MPV_FORMAT_NODE_MAP, let list = node.u.list?.pointee,
                  list.num > 0, let keys = list.keys, let values = list.values else { return nil }
            for index in 0..<Int(list.num) {
                if let name = keys[index], String(cString: name) == key { return values[index] }
            }
            return nil
        }

        private static func nodeNumber(_ node: mpv_node?) -> Double? {
            guard let node else { return nil }
            let value: Double
            switch node.format {
            case MPV_FORMAT_DOUBLE: value = node.u.double_
            case MPV_FORMAT_INT64: value = Double(node.u.int64)
            default: return nil
            }
            return value.isFinite ? value : nil
        }

        private static func nodeSeekableRanges(_ node: mpv_node?) -> [PlayerBufferedRange]? {
            guard let node, node.format == MPV_FORMAT_NODE_ARRAY, let list = node.u.list?.pointee,
                  list.num >= 0, list.num <= 1024 else { return nil }
            guard list.num > 0 else { return [] }
            guard let values = list.values else { return nil }
            var ranges: [PlayerBufferedRange] = []
            ranges.reserveCapacity(Int(list.num))
            for index in 0..<Int(list.num) {
                let entry = values[index]
                guard let start = nodeNumber(nodeMapValue(entry, key: "start")),
                      let end = nodeNumber(nodeMapValue(entry, key: "end")),
                      end >= start else { return nil }
                if end > max(start, 0) {
                    ranges.append(PlayerBufferedRange(start: max(start, 0), end: end))
                }
            }
            let sorted = ranges.sorted { $0.start < $1.start }
            var merged: [PlayerBufferedRange] = []
            for range in sorted {
                if let last = merged.last, range.start <= last.end {
                    merged[merged.count - 1] = PlayerBufferedRange(
                        start: last.start, end: max(last.end, range.end))
                } else {
                    merged.append(range)
                }
            }
            return merged
        }

        private static func readDemuxerCacheState(_ handle: OpaquePointer) -> MPVDemuxerCacheObservation {
            var root = mpv_node()
            var ranges: [PlayerBufferedRange]?
            var cacheEnd: Double?
            var duration: Double?
            if mpv_get_property(handle, "demuxer-cache-state", MPV_FORMAT_NODE, &root) >= 0 {
                defer { mpv_free_node_contents(&root) }
                ranges = nodeSeekableRanges(nodeMapValue(root, key: "seekable-ranges"))
                cacheEnd = nodeNumber(nodeMapValue(root, key: "cache-end"))
                duration = nodeNumber(nodeMapValue(root, key: "cache-duration"))
            }
            // Keep scalar estimates for live-edge/telemetry if the native map omits
            // them. They never imply target coverage or a seekable interval.
            cacheEnd = (cacheEnd ?? doubleProperty(handle, "demuxer-cache-time")).flatMap {
                $0.isFinite && $0 >= 0 ? $0 : nil
            }
            duration = (duration ?? doubleProperty(handle, "demuxer-cache-duration")).flatMap {
                $0.isFinite && $0 >= 0 ? $0 : nil
            }
            return MPVDemuxerCacheObservation(seekableRanges: ranges, cacheEnd: cacheEnd, duration: duration)
        }

        private static func flagProperty(_ handle: OpaquePointer, _ key: String) -> Bool? {
            var value: Int32 = 0
            return mpv_get_property(handle, key, MPV_FORMAT_FLAG, &value) >= 0 ? value != 0 : nil
        }

        private static func int64Property(_ handle: OpaquePointer, _ key: String) -> Int64? {
            var value: Int64 = 0
            return mpv_get_property(handle, key, MPV_FORMAT_INT64, &value) >= 0 ? value : nil
        }

        /// Proactively seed core state on `MPV_EVENT_FILE_LOADED` in case mpv coalesced
        /// property-change notifications across consecutive identically-dimensioned videos.
        /// Emitted before `.fileLoaded` so resumed `time-pos` never triggers first-frame early.
        private func cancelStartupTapRecheckLocked() {
            startupTapPollEpoch &+= 1
            startupTapPollWorkItem?.cancel()
            startupTapPollWorkItem = nil
        }

        private func refreshNativeStartupTapVideoSizeLocked(_ handle: OpaquePointer) {
            if nativeStartupTap.videoWidth <= 1 {
                if let width = Self.int64Property(handle, MPVObservedProperty.videoWidth.name).flatMap({ $0 > 0 ? Int($0) : nil })
                    ?? Self.int64Property(handle, "dwidth").flatMap({ $0 > 0 ? Int($0) : nil })
                {
                    nativeStartupTap.videoWidth = width
                }
            }
            if nativeStartupTap.videoHeight <= 1 {
                if let height = Self.int64Property(handle, MPVObservedProperty.videoHeight.name).flatMap({ $0 > 0 ? Int($0) : nil })
                    ?? Self.int64Property(handle, "dheight").flatMap({ $0 > 0 ? Int($0) : nil })
                {
                    nativeStartupTap.videoHeight = height
                }
            }
        }

        private func evaluateNativeStartupTapLocked(
            position: Double,
            source: String,
            into batch: inout [MPVRuntimeEvent]
        ) {
            guard nativeStartupTap.isActive else { return }
            let generation = currentGeneration
            let audioReady = !audioStartup.active && !exhaustedAudioRecovery
            let cacheMeta = positionCacheLock.withLock {
                ($0.generation == generation && $0.isFileLoaded, $0.requestedSeekTarget != nil, $0.seekGeneration)
            }
            let fileLoaded = fileLoadedGeneration == generation && cacheMeta.0
            let nativeAt = CACurrentMediaTime()
            guard let armed = nativeStartupTap.observe(
                position: position,
                generation: generation,
                fileLoaded: fileLoaded,
                audioReady: audioReady,
                seekPending: cacheMeta.1,
                seekEpoch: cacheMeta.2,
                at: nativeAt,
                source: source)
            else { return }
            cancelStartupTapRecheckLocked()
            positionCacheLock.withLock { state in
                guard state.generation == generation else { return }
                state.clearStartupTapPositionSignal(armed.attempt)
            }
            batch.append(.startupTapNativeArmed(armed))
        }

        private func scheduleStartupVideoAdvanceRecheckLocked(for generation: Int, step: Int = 0) {
            let delaysMs = MPVNativeStartupTapQualifier.recheckDelaysMs
            guard !isShutDown, currentGeneration == generation, nativeStartupTap.isActive,
                  step < delaysMs.count else { return }
            if step == 0 {
                cancelStartupTapRecheckLocked()
            }
            let pollEpoch = startupTapPollEpoch
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.isShutDown,
                      self.startupTapPollEpoch == pollEpoch,
                      self.currentGeneration == generation,
                      self.nativeStartupTap.isActive,
                      let handle = self.mpv
                else { return }
                if let paused = Self.flagProperty(handle, "pause") {
                    self.nativeStartupTap.isPaused = paused
                }
                if let coreIdle = Self.flagProperty(handle, "core-idle") {
                    self.nativeStartupTap.isCoreIdle = coreIdle
                }
                if let pausedForCache = Self.flagProperty(handle, "paused-for-cache") {
                    self.nativeStartupTap.isPausedForCache = pausedForCache
                }
                self.refreshNativeStartupTapVideoSizeLocked(handle)
                if Self.flagProperty(handle, "seeking") != true,
                   let pos = Self.doubleProperty(handle, MPVObservedProperty.timePos.name),
                   pos.isFinite, pos >= 0
                {
                    let now = CACurrentMediaTime()
                    self.positionCacheLock.withLock { state in
                        guard state.generation == generation, state.requestedSeekTarget == nil else { return }
                        _ = state.observe(pos, generation: generation, at: now)
                    }
                    var batch: [MPVRuntimeEvent] = []
                    self.evaluateNativeStartupTapLocked(position: pos, source: "nativePoll", into: &batch)
                    if !batch.isEmpty {
                        self.eventHandler(generation, batch)
                    }
                }
                if self.nativeStartupTap.isActive, self.startupTapPollEpoch == pollEpoch {
                    self.scheduleStartupVideoAdvanceRecheckLocked(for: generation, step: step + 1)
                }
            }
            startupTapPollWorkItem = work
            queue.asyncAfter(deadline: .now() + .milliseconds(delaysMs[step]), execute: work)
        }

        private func recordObservedPosition(_ position: Double, into batch: inout [MPVRuntimeEvent]) {
            let generation = currentGeneration
            if referenceRetainedEligible,fileLoadedGeneration==generation,referenceRetainedSawRestart,
               let request=activeLoadRequest,position.isFinite,position > request.resumeTime+0.05 {
                referenceRetainedObservedAdvance=true
            }
            let now = CACurrentMediaTime()
            let (legacyEpoch, tapSignal) = positionCacheLock.withLock { state -> (UInt64?, UUID?) in
                guard state.generation == generation, state.requestedSeekTarget == nil,
                      position.isFinite, position >= 0 else { return (nil, nil) }
                let epoch = state.observe(position, generation: generation, at: now)
                return (epoch, state.claimStartupTapPositionSignal(now: now))
            }
            if let legacyEpoch { batch.append(.timePos(position, legacyEpoch)) }
            evaluateNativeStartupTapLocked(position: position, source: "nativeTimePos", into: &batch)
            if nativeStartupTap.armedContext == nil, let tapSignal {
                batch.append(.startupTapPositionAvailable(tapSignal))
            }
        }

        private func seedCoreProperties(from handle: OpaquePointer, into batch: inout [MPVRuntimeEvent]) {
            if let duration = Self.doubleProperty(handle, MPVObservedProperty.duration.name),
               duration.isFinite, duration > 0
            {
                batch.append(.duration(duration))
            }
            if let paused = Self.flagProperty(handle, MPVObservedProperty.pause.name) {
                nativeStartupTap.isPaused = paused
                batch.append(.pause(paused))
            }
            if let pausedForCache = Self.flagProperty(handle, MPVObservedProperty.pausedForCache.name) {
                nativeStartupTap.isPausedForCache = pausedForCache
                batch.append(.pausedForCache(pausedForCache))
            }
            if let coreIdle = Self.flagProperty(handle, MPVObservedProperty.coreIdle.name) {
                nativeStartupTap.isCoreIdle = coreIdle
                batch.append(.coreIdle(coreIdle))
            }
            let width = Self.int64Property(handle, MPVObservedProperty.videoWidth.name)
                .flatMap { $0 > 0 ? Int($0) : nil }
                ?? Self.int64Property(handle, "dwidth").flatMap { $0 > 0 ? Int($0) : nil }
            let height = Self.int64Property(handle, MPVObservedProperty.videoHeight.name)
                .flatMap { $0 > 0 ? Int($0) : nil }
                ?? Self.int64Property(handle, "dheight").flatMap { $0 > 0 ? Int($0) : nil }
            if let width {
                nativeStartupTap.videoWidth = width
                batch.append(.videoWidth(width))
            }
            if let height {
                nativeStartupTap.videoHeight = height
                batch.append(.videoHeight(height))
            }
            if let timePos = Self.doubleProperty(handle, MPVObservedProperty.timePos.name),
               timePos.isFinite, timePos >= 0
            {
                recordObservedPosition(timePos, into: &batch)
            }
            scheduleDemuxerCacheObservation(force: true)
        }

        // mpv publishes FILE_LOADED after opening the external demuxer, not after
        // decoding audio. A selected track plus its decoded input format is the
        // signal; neither a track entry nor audible output is required by itself.
        private static func externalAudioIsReady(_ handle: OpaquePointer, expected: String) -> Bool {
            MPVSharedCommands.externalAudioIsReady(handle, expected:expected)
        }

        private func activeAudioStartupTrace(now:CFTimeInterval=CACurrentMediaTime())->MPVAudioStartupTrace?{
            guard let trace=audioStartupTrace else{return nil}
            let state=positionCacheLock.withLock{($0.generation,$0.seekGeneration,$0.requestedSeekTarget != nil)}
            guard currentGeneration==state.0,trace.accepts(generation:currentGeneration,seekEpoch:state.1,seekPending:state.2,now:now)
            else{audioStartupTrace=nil;return nil}
            return trace
        }
        private static func diagnosticAudioHost(_ raw:String?)->String{
            guard let raw,let host=URL(string:raw)?.host else{return "unknown"}
            return MPVDeclaredAutoRoutePlan.hostOnlyLabel(host)
        }
        private static func audioStartupReadinessFields(_ handle:OpaquePointer,expected:String?)->String{
            let observed=Self.stringProperty(handle,"current-tracks/audio/external-filename")
            let selected=Self.stringProperty(handle,"current-tracks/audio/selected")=="yes"
            let evidence=MPVAudioStartupEvidence.inspect(expected:expected,observed:observed,selected:selected,
                sampleRate:Self.doubleProperty(handle,"audio-params/samplerate"))
            return "verification=\(evidence.state.rawValue) expectedHost=\(Self.diagnosticAudioHost(expected)) observedHost=\(Self.diagnosticAudioHost(observed)) exactMatch=\(evidence.exactMatch) selected=\(evidence.selected) rateValid=\(evidence.sampleRateValid)"
        }
        private static func audioStartupVerifiedReadyFields(expected:String?)->String{
            let host=Self.diagnosticAudioHost(expected)
            let expectedPresent=expected != nil
            let state=expectedPresent ? MPVAudioStartupEvidence.State.ready.rawValue : MPVAudioStartupEvidence.State.noCandidate.rawValue
            return "verification=\(state) expectedHost=\(host) observedHost=\(host) exactMatch=\(expectedPresent) selected=true rateValid=true"
        }
        private func logAudioStartup(_ phase:String,fields:String="",into batch:inout[MPVRuntimeEvent]){
            let now=CACurrentMediaTime()
            guard let trace=activeAudioStartupTrace(now:now) else{return}
            batch.append(.audioStartupDiagnostic("phase=\(phase) \(trace.fields(at:now)) \(fields)",trace.seekEpoch))
        }

        private func recordAudioHostFailure(_ rawURL: String?, reason: String) {
            guard let rawURL, let scope = audioRecoveryScope, scope.isCurrent(), !scope.isUnknown else { return }
            // Idempotent per audio candidate: timeout -> abort reply -> exhausted must record only once.
            // Keep external-audio recovery failures out of shared PlaybackCDNRouteHealthStore so
            // unconfirmed noTrack/noSampleRate errors never poison healthy video hosts.
            guard recordedFailureAudioURL != rawURL else { return }
            recordedFailureAudioURL = rawURL
            MPVExternalAudioHostAvoidance.shared.markAvoided(host: rawURL, scope: scope, reason: reason)
        }

        private func clearAudioHostAvoidance(_ rawURL: String?) {
            guard let rawURL, let scope = audioRecoveryScope, scope.isCurrent(), !scope.isUnknown else { return }
            MPVExternalAudioHostAvoidance.shared.clear(host: rawURL, scope: scope)
        }

        private static func hasReferenceRetainedVideo(_ handle:OpaquePointer)->Bool {
            stringProperty(handle,"current-tracks/video/selected")=="yes"
                && (int64Property(handle,"video-params/w") ?? 0)>1
                && (int64Property(handle,"video-params/h") ?? 0)>1
                && flagProperty(handle,"eof-reached") != true
        }
        private static func hasNoReferenceDecodedAudio(_ handle:OpaquePointer)->Bool {
            stringProperty(handle,"current-tracks/audio/selected") != "yes"
                && !(doubleProperty(handle,"audio-params/samplerate").map{$0.isFinite && $0>0} ?? false)
        }
        private func makeReferenceRetainedOffer(_ handle:OpaquePointer,reason:String?,receiptIsCurrent:Bool)->ReferenceRetainedAudioOffer? {
            let now=DispatchTime.now()
            guard referenceRetainedEligible,referenceRetainedOffer==nil,receiptIsCurrent,
                  let request=activeLoadRequest,let plan=request.referenceRetainedAudioPlan,
                  request.generation==currentGeneration,request.isVideoEnabled,
                  let receipt=audioStartup.attemptReceipt,receipt.isValid,receipt.admittedURLs==Set(plan.audioCandidates),
                  let fence=audioReceiptFence,fence.seekEpoch==0,
                  let path=audioStartup.mediaURL,path==request.primaryURL,
                  reason != "endBeforeAudioReady",reason != "headerErr",reason != "localAudioInconclusive",
                  audioRecoveryScope==plan.scope,plan.scope.isCurrent(),plan.networkSelection == .current(),
                  plan.manualManifest.map({PlayURLMediaExpiration.isReusable(expirationDate:$0.expiresAt)})==true,
                  mobileLocalAudio==nil,audioStartup.experimentalRelayCommandID==nil,
                  audioStartup.acceptedExperimentalRelay==nil,
                  let actualPosition=Self.doubleProperty(handle,"time-pos"),actualPosition.isFinite,
                  actualPosition<=request.resumeTime+0.05,Self.hasNoReferenceDecodedAudio(handle),
                  MacRetainedAudioCompatibilityPolicy.allows(ownerAllows:true,
                    hardDeadline:audioStartup.deadline.map{now >= $0} ?? true,
                    fileLoaded:fileLoadedGeneration==currentGeneration,restarted:referenceRetainedSawRestart,
                    advanced:referenceRetainedObservedAdvance,pathMatches:Self.stringProperty(handle,"path")==path,
                    healthyVideo:Self.hasReferenceRetainedVideo(handle),pendingCommand:audioStartup.pendingCommand != nil,
                    receiptExhausted:receipt.hasExhaustedEligible),Self.setFlagProperty(handle,"pause",true)>=0 else{return nil}
            return .init(token:UUID(),generation:currentGeneration,seekEpoch:fence.seekEpoch,incarnation:handleIncarnation,
                path:path,oldPlan:plan,deadline:now + 2)
        }
        func retireReferenceRetainedAudio(generation:Int) {
            queue.async{[weak self] in
                guard let self,self.currentGeneration==generation else{return}
                self.referenceRetainedEligible=false
                if let parked=self.referenceRetainedOffer {
                    self.referenceRetainedOffer=nil
                    if let handle=self.mpv,Self.stringProperty(handle,"path")==parked.path {
                        self.playlistLoadEpoch = MPVPlaylistLoadEpochState()
                        _=Self.runCommand(handle,["stop"])
                    }
                }
            }
        }
        func reattachReferenceRetainedAudio(token:UUID,generation:Int,plan:MacDeclaredPlaybackPlan,ordered:[URL],
            receipt:SharedAudioAttemptReceipt,lease:MPVAudioStartupPrecheck.BackupProbeLease?,
            ownerCurrent:@escaping @Sendable ()->Bool,completion:@escaping @Sendable(Bool)->Void) {
            queue.async{[weak self] in
                guard let self,let offer=self.referenceRetainedOffer,offer.token==token else{lease?.dispose();completion(false);return}
                // One opaque parked token belongs to one attempt. It cannot be
                // replayed after rejection, timeout, a load, or a seek.
                self.referenceRetainedOffer=nil
                guard !self.isShutDown,ownerCurrent(),self.currentGeneration==generation,offer.generation==generation,
                      self.handleIncarnation==offer.incarnation,DispatchTime.now()<offer.deadline,
                      let handle=self.mpv,let request=self.activeLoadRequest,request.generation==generation,
                      self.positionCacheLock.withLock({$0.generation==generation && $0.seekGeneration==offer.seekEpoch && $0.requestedSeekTarget==nil}),
                      self.fileLoadedGeneration==generation,self.referenceRetainedSawRestart,!self.referenceRetainedObservedAdvance,
                      self.audioStartup.pendingCommand==nil,Self.stringProperty(handle,"path")==offer.path,
                      Self.flagProperty(handle,"pause")==true,Self.hasReferenceRetainedVideo(handle),Self.hasNoReferenceDecodedAudio(handle),
                      let position=Self.doubleProperty(handle,"time-pos"),position.isFinite,position<=request.resumeTime+0.05,
                      let oldManifest=offer.oldPlan.manualManifest,let manifest=plan.manualManifest,
                      oldManifest.bvid==manifest.bvid,oldManifest.cid==manifest.cid,
                      offer.oldPlan.scope==plan.scope,plan.scope.isCurrent(),
                      offer.oldPlan.accountMID==plan.accountMID,offer.oldPlan.credentialVersion==plan.credentialVersion,
                      offer.oldPlan.networkSelection==plan.networkSelection,plan.networkSelection == .current(),
                      offer.oldPlan.streamSource==plan.streamSource,
                      MacRetainedAudioCompatibilityPolicy.matchesSignedVideo(old:offer.oldPlan.variant.videoStream,new:plan.variant.videoStream,
                        oldURL:offer.oldPlan.variant.videoURL,newURL:plan.variant.videoURL,oldCandidates:offer.oldPlan.videoCandidates,
                        newCandidates:plan.videoCandidates,expiration:manifest.expiresAt),
                      receipt.isValid,receipt.matchesDeclaredStream(plan.variant.audioStream),receipt.admittedURLs==Set(plan.audioCandidates),!ordered.isEmpty,
                      ordered.allSatisfy({plan.audioCandidates.contains($0) && DASHAudioRecovery.accepts($0) && !receipt.exactFailedURLs.contains($0) && SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0)})
                else{lease?.dispose();completion(false);return}
                // Same Mac rearm reducer, no loadfile, no new video listener,
                // no forced unpause. Current audio-session authorization still owns playback.
                self.exhaustedAudioRecovery=false;self.backupProbeLease=lease
                self.audioRecoveryScope=plan.scope;self.recoveryHeaders=request.recoveryHeaders
                self.audioReceiptFence = .init(generation:generation,seekEpoch:offer.seekEpoch)
                self.audioStartup.begin(mediaURL:offer.path,primary:nil,deferred:nil,fallback:ordered.map(\.absoluteString),
                    outerBudget:request.outerAudioBudgetSeconds,isPrimary:false,receipt:receipt)
                let now=DispatchTime.now();self.audioStartup.loadStart=now
                _=self.audioStartup.reduce(.fileLoaded(selected:false,now:now))
                completion(true)
                var batch:[MPVRuntimeEvent]=[]
                self.checkExternalAudioRecoveryIfNeeded(handle,into:&batch)
                if !batch.isEmpty {self.eventHandler(generation,batch)}
                if self.mpv != nil,self.audioStartup.active{self.scheduleAudioRecoveryDeadlineCheck(epoch:self.audioRecoveryEpoch)}
            }
        }

        private func finishAudioRecovery(
            _ handle: OpaquePointer,
            status: MPVAudioRecoveryEvent,
            audioURL: String?,
            expectedTrackURL: String? = nil,
            reason: String? = nil,
            into batch: inout [MPVRuntimeEvent]
        ) {
            let targetURL = audioURL ?? audioStartup.expectedURL
            if status == .primaryReady || status == .attached {
                clearAudioHostAvoidance(targetURL)
            } else if status == .exhausted {
                if reason != "headerErr" && reason != "localAudioInconclusive" {
                    recordAudioHostFailure(targetURL, reason: reason ?? "timeout")
                }
                cancelStartupTapRecheckLocked()
                nativeStartupTap.clear()
                exhaustedAudioRecovery = true
                Self.setFlagProperty(handle, "pause", true)
            }
            let now=CACurrentMediaTime(),trace=activeAudioStartupTrace(now:now)
            let isReady=status == .primaryReady || status == .attached
            if trace != nil, isReady {
                audioStartupTrace?.markReady(at:now)
            }
            var didUnpauseImmediately = false
            if isReady, let ticket = unpauseAuthorization.ticket(generation: currentGeneration, immediate: true) {
                if lastSpeedStatus < 0 { _ = applySpeedLocked(handle, rate: lastRequestedSpeed) }
                // Non-blocking async unpause BEFORE diagnostic property reads so libmpv's core
                // starts playback immediately without stalling runtime.queue on AudioUnit/property locks.
                if let unpauseStatus = unpauseAuthorization.submitImmediate(ticket, {
                    Self.setFlagPropertyAsync(handle,"pause",false)
                }) {
                    if let activeTrace=activeAudioStartupTrace(now:now),activeTrace.readyAt != nil {
                        batch.append(.audioStartupDiagnostic("phase=unpauseCommand rc=\(unpauseStatus) immediate=1 async=1 \(activeTrace.fields(at:CACurrentMediaTime()))",activeTrace.seekEpoch))
                    }
                    captureAudioOutputAfterUnpause(handle,unpauseStatus:unpauseStatus)
                    didUnpauseImmediately=(unpauseStatus >= 0)
                    if didUnpauseImmediately, nativeStartupTap.isActive {
                        nativeStartupTap.isPaused = false
                        let cacheMeta = positionCacheLock.withLock {
                            ($0.generation == currentGeneration && $0.isFileLoaded, $0.requestedSeekTarget != nil, $0.seekGeneration, $0.latestTimePos)
                        }
                        if let seedPos = cacheMeta.3 {
                            nativeStartupTap.seedBaselineIfNeeded(
                                position: seedPos,
                                generation: currentGeneration,
                                fileLoaded: fileLoadedGeneration == currentGeneration && cacheMeta.0,
                                seekPending: cacheMeta.1,
                                seekEpoch: cacheMeta.2)
                        }
                        scheduleStartupVideoAdvanceRecheckLocked(for: currentGeneration)
                    }
                }
            }
            if trace != nil {
                let expected = expectedTrackURL ?? targetURL
                // When isReady is true, externalAudioIsReady / externalAudioReadinessSnapshot just verified
                // exact match, selection, and positive sample rate; avoid blocking mpv_get_property right after async unpause.
                let readinessFields = (isReady
                    ? Self.audioStartupVerifiedReadyFields(expected: expected)
                    : Self.audioStartupReadinessFields(handle, expected: expected))
                    + (expectedTrackURL != nil ? " logicalHost=\(Self.diagnosticAudioHost(targetURL))" : "")
                logAudioStartup(status.rawValue, fields: readinessFields, into: &batch)
                if didUnpauseImmediately { audioStartupTrace = nil }
            }
            let receiptFence=audioReceiptFence
            // recordSeekTarget updates the cache synchronously, before the native
            // queue sees EVENT_SEEK. Never mint a receipt with that newer epoch.
            let receiptIsCurrent=positionCacheLock.withLock { state in
                receiptFence?.matches(generation:state.generation,seekEpoch:state.seekGeneration)==true
            }
            if status == .exhausted,let seekEpoch=receiptFence?.seekEpoch {
                let scope=audioRecoveryScope
                let receipt=audioStartup.attemptReceipt
                let fields=SharedAudioTerminalEvidence.nativeFields(raw:targetURL,admitted:receipt?.admittedURLs ?? [],
                    receiptCurrent:receiptIsCurrent && scope?.isCurrent()==true && receipt?.isValid==true,
                    pendingCommand:audioStartup.pendingCommand != nil,
                    abortRequested:audioStartup.pendingCommand.flatMap{audioStartup.abortWasRequested(for:$0)} ?? false,
                    reason:reason ?? "timeout",selected:nil,observedMatches:nil,sampleRateValid:nil,
                    seekEpoch:seekEpoch,networkEpoch:scope?.networkGeneration,
                    probePlan:receipt?.diagnosticProbePlan,owner:.mobile(currentGeneration))
                // Native transport remains explicitly unobserved; prefix 206 proves only the earlier request.
                let message=fields.sorted(by:{$0.key<$1.key}).map{"\($0.key)=\($0.value)"}.joined(separator:" ")
                batch.append(.audioStartupDiagnostic("phase=audioTerminalEvidenceV1 gen=\(currentGeneration) \(message)",seekEpoch))
            }
            let retainedOffer=status == .exhausted ? makeReferenceRetainedOffer(handle,reason:reason,receiptIsCurrent:receiptIsCurrent):nil
            let report=MPVAudioRecoveryReport(status,url:targetURL,reason:reason,
                nativeLoadToReadyMs:isReady ? trace.map{MPVAudioStartupTrace.milliseconds(from:$0.loadAt,to:now)}:nil,
                nativeFileToReadyMs:isReady ? trace.map{MPVAudioStartupTrace.milliseconds(from:$0.fileLoadedAt,to:now)}:nil,
                nativeSeekEpoch:isReady ? trace?.seekEpoch:receiptFence?.seekEpoch,
                attemptReceipt:(receiptIsCurrent && reason != "localAudioInconclusive") ? audioStartup.attemptReceipt:nil,
                didUnpauseImmediately:didUnpauseImmediately,referenceRetainedAudioToken:retainedOffer?.token)
            cancelAudioRecovery(handle,preservesStartupTrace:isReady && !didUnpauseImmediately)
            if let retainedOffer {
                referenceRetainedOffer=retainedOffer
                referenceRetainedEligible=false
                queue.asyncAfter(deadline:retainedOffer.deadline){[weak self] in
                    guard let self,self.currentGeneration==retainedOffer.generation,
                          self.referenceRetainedOffer?.token==retainedOffer.token else{return}
                    self.referenceRetainedOffer=nil
                    // Only the bounded parked owner is retired. A newer load or
                    // reattached owner has a different token and is untouched.
                    if let handle=self.mpv,Self.stringProperty(handle,"path")==retainedOffer.path {
                        self.playlistLoadEpoch = MPVPlaylistLoadEpochState()
                        _=Self.runCommand(handle,["stop"])
                    }
                }
            }
            batch.append(.audioRecovery(report))
            if didUnpauseImmediately, !batch.isEmpty {
                eventHandler(currentGeneration, batch)
                batch.removeAll(keepingCapacity: true)
            }
        }

        private func submitMobileDeferredRaw(_ handle:OpaquePointer,raw deferredPrimary:String,id:UInt64,into batch:inout [MPVRuntimeEvent]) {
            if let headers = recoveryHeaders {
                guard Self.setPropertyString(handle,"referrer",headers.referrer ?? "") >= 0,
                      Self.setStringArray(handle,name:"http-header-fields",values:headers.headerFields) >= 0 else {
                    finishAudioRecovery(handle,status:.exhausted,audioURL:deferredPrimary,reason:"headerErr",into:&batch)
                    return
                }
                recoveryHeaders = nil
            }
            let rc=MPVSharedCommands.runCommand(handle,["audio-add",deferredPrimary,"select"],asyncID:id)
            if let trace=activeAudioStartupTrace() {
                audioStartupTrace?.submit(id:id,at:CACurrentMediaTime())
                if rc>=0 {
                    audioPendingEventTiming = .init(key:.init(attempt:.mobile(currentGeneration),seekEpoch:trace.seekEpoch,commandID:id),submittedAt:.now())
                }
                logAudioStartup("attachSubmitted",fields:"cmd=\(id) rc=\(rc) candidateHost=\(Self.diagnosticAudioHost(deferredPrimary)) initialPrimary=1",into:&batch)
            }
            let submitted=DispatchTime.now()
            let receipt=audioStartup.reduce(.deferredSubmit(id:id,status:rc,now:submitted,
                verifiedBackup:rc<0 ? backupProbeLease?.verifiedBackupIfCurrent():nil))
            if rc<0 {
                applyAudioReceipt(receipt,now:submitted,into:&batch)
                checkExternalAudioRecoveryIfNeeded(handle,into:&batch)
                if audioStartup.active{scheduleAudioRecoveryDeadlineCheck(epoch:audioRecoveryEpoch)}
            } else {
                let epoch=audioRecoveryEpoch,gen=currentGeneration
                let seekEpoch=positionCacheLock.withLock{$0.seekGeneration}
                let lease=backupProbeLease
                queue.asyncAfter(deadline:.now()+MPVAudioRecoveryTiming.attachCommandTimeout){[weak self] in
                    guard let self,!self.isShutDown,self.audioRecoveryEpoch==epoch,self.currentGeneration==gen,
                          self.positionCacheLock.withLock({$0.seekGeneration==seekEpoch}),
                          self.audioStartup.awaitingInitial(id),let handle=self.mpv else{return}
                    let now=DispatchTime.now()
                    guard case .abort(_,let deadline,_)=self.audioStartup.reduce(.initialTimeout(id:id,now:now,
                        verifiedBackup:lease?.verifiedBackupIfCurrent())) else{return}
                    var abortBatch:[MPVRuntimeEvent]=[]
                    self.publishAudioDeadline(deadline,now:now,into:&abortBatch)
                    if let trace=self.activeAudioStartupTrace(),trace.ownsCommand(id){
                        let clock=CACurrentMediaTime()
                        abortBatch.append(.audioStartupDiagnostic(
                            "phase=initialPrimaryAbortTimeout cmd=\(id) commandMs=\(MPVAudioStartupTrace.milliseconds(from:trace.submittedAt,to:clock)) \(trace.fields(at:clock))",trace.seekEpoch))
                    }
                    if !abortBatch.isEmpty{self.eventHandler(self.currentGeneration,abortBatch)}
                    mpv_abort_async_command(handle,id)
                    self.scheduleAudioRecoveryDeadlineCheck(epoch:epoch)
                }
            }
        }

        private func retireAcceptedLocalAudioSeek(
            _ handle: OpaquePointer, target: TimeInterval, rawURL: String, isRefreshPausedFrame: Bool = false
        ) -> MPVRuntimeEvent {
            cancelStartupTapRecheckLocked()
            nativeStartupTap.clear()
            exhaustedAudioRecovery = true
            Self.setFlagProperty(handle, "pause", true)
            cancelAudioRecovery(handle, discardAcceptedLocalAudio: true)
            return .acceptedLocalAudioSeekRetired(target: target, rawURL: rawURL, isRefreshPausedFrame: isRefreshPausedFrame)
        }

        private func executeDeferredLocalAudioSeek(
            _ deferredSeek: SharedPendingLocalAudioSeek?,
            handle: OpaquePointer,
            into batch: inout [MPVRuntimeEvent]
        ) {
            guard let deferredSeek, deferredSeek.generation == currentGeneration else { return }
            guard positionCacheLock.withLock({ state in
                state.generation == deferredSeek.generation
                    && state.seekGeneration == deferredSeek.seekEpoch
                    && state.requestedSeekTarget == deferredSeek.target
                    && !state.isSeekSubmitted(deferredSeek.seekEpoch)
            }) else { return }
            if pacing != nil { pacingBoundary(.seek, handle) }
            gateSpeedLocked(handle)
            if let local = mobileLocalAudio, acceptedMobileLocalAudioOwner == local.owner {
                acceptedMobileLocalAudioSeekEpoch &+= 1
                if !local.relay.advanceExperimentalAudioSeek(for: local.owner, to: acceptedMobileLocalAudioSeekEpoch) {
                    positionCacheLock.withLock { state in
                        guard state.generation == currentGeneration else { return }
                        state.submitted(deferredSeek.seekEpoch, succeeded: false)
                    }
                    batch.append(retireAcceptedLocalAudioSeek(handle, target: deferredSeek.target, rawURL: local.raw.absoluteString))
                    return
                }
            }
            let mode = deferredSeek.keyframesOnly ? "absolute+keyframes" : "absolute"
            let targetString = String(format: "%.3f", max(deferredSeek.target, 0))
            let status = Self.runCommand(handle, ["seek", targetString, mode])
            positionCacheLock.withLock { state in
                guard state.generation == currentGeneration else { return }
                state.submitted(deferredSeek.seekEpoch, succeeded: status >= 0)
            }
            if status < 0 { scheduleDemuxerCacheObservation(force: true) }
        }

        private func retireMobileLocalAudioToRawFallback(
            handle: OpaquePointer,
            local: MobileExperimentalAudioAttachment?,
            into batch: inout [MPVRuntimeEvent]
        ) {
            let now = DispatchTime.now()
            let fallbackPlan = audioStartup.experimentalRawFallbackPlan(now: now)
            let baseRequest = activeLoadRequest
            let localAuthorized = local.map {
                $0.authorization.permitsRawFallback() && PlayURLMediaExpiration.isReusable(expirationDate: $0.owner.reusableUntil)
            } ?? true
            let deferredSeek = pendingLocalAudioSeek
            let preDestroyObservedPos = Self.doubleProperty(handle, MPVObservedProperty.timePos.name)
            let fallbackAudioURL = local?.raw.absoluteString ?? audioStartup.expectedURL
            if let pendingCmd = audioStartup.pendingCommand {
                mpv_abort_async_command(handle, pendingCmd)
            }
            local?.discard()
            if let activeLocal = mobileLocalAudio, activeLocal.owner != local?.owner {
                activeLocal.discard()
            }
            mobileLocalAudio = nil
            mobileLocalTokenURL = nil
            acceptedMobileLocalAudioOwner = nil
            acceptedMobileLocalAudioSeekEpoch = 0
            pendingLocalAudioSeek = nil

            guard let fallbackPlan,
                  let baseRequest,
                  baseRequest.generation == currentGeneration,
                  localAuthorized,
                  let rebuildConfig = handleConfig,
                  retainedLayerBox != nil,
                  URL(string: baseRequest.primaryURL).map { SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0) } == true
            else {
                finishAudioRecovery(handle, status: .exhausted, audioURL: fallbackAudioURL, reason: "localAudioInconclusive", into: &batch)
                return
            }

            logAudioStartup("experimentalLocalRetireToRaw", fields: "candidateHost=\(Self.diagnosticAudioHost(fallbackPlan.primaryRawURL))", into: &batch)
            let preservedLease = backupProbeLease
            let preservedHeaders = recoveryHeaders ?? baseRequest.recoveryHeaders
            audioRecoveryTimer?.cancel()
            audioRecoveryTimer = nil
            audioRecoveryEpoch &+= 1
            let retirementEpoch = audioRecoveryEpoch
            let retirementGen = currentGeneration
            audioPendingEventTiming = nil
            recordedFailureAudioURL = nil
            audioReceiptFence = nil
            exhaustedAudioRecovery = false
            directVideoOnlyOpenCandidate = nil

            // Satisfy SharedAudioStartupState's whole-handle retirement invariant:
            // destroy the old mpv handle synchronously on `queue` so any in-flight
            // local audio-add command or stale playlist entry is physically retired
            // before creating a clean replacement handle for constrained raw fallback.
            destroyHandleForRetirementLocked(handle)

            let replacementConfig = HandleConfiguration(
                widValue: rebuildConfig.widValue,
                forceHardwareDecode: baseRequest.forceHardwareDecode,
                displayFPSOverride: rebuildConfig.displayFPSOverride)
            guard case .success(let newHandle) = createHandleLocked(config: replacementConfig) else {
                audioStartup.reset()
                backupProbeLease?.dispose()
                backupProbeLease = nil
                recoveryHeaders = nil
                audioRecoveryScope = nil
                playlistLoadEpoch = MPVPlaylistLoadEpochState()
                fileLoadedGeneration = nil
                cacheObservationWorkItem?.cancel()
                cacheObservationWorkItem = nil
                positionCacheLock.withLock { state in
                    guard state.generation == currentGeneration else { return }
                    state.markFileEnded(generation: currentGeneration)
                }
                batch.append(.audioRecovery(MPVAudioRecoveryReport(
                    .exhausted,
                    url: fallbackPlan.primaryRawURL,
                    reason: "localAudioInconclusive",
                    attemptReceipt: nil)))
                return
            }

            let postInitNow = DispatchTime.now()
            let postInitLocalAuthorized = local.map {
                $0.authorization.permitsRawFallback() && PlayURLMediaExpiration.isReusable(expirationDate: $0.owner.reusableUntil)
            } ?? true
            guard !isShutDown,
                  currentGeneration == retirementGen,
                  retainedLayerBox != nil,
                  postInitLocalAuthorized,
                  postInitNow < fallbackPlan.deadline,
                  URL(string: baseRequest.primaryURL).map({ SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0) }) == true
            else {
                playlistLoadEpoch = MPVPlaylistLoadEpochState()
                fileLoadedGeneration = nil
                cacheObservationWorkItem?.cancel()
                cacheObservationWorkItem = nil
                positionCacheLock.withLock { state in
                    guard state.generation == currentGeneration else { return }
                    state.markFileEnded(generation: currentGeneration)
                }
                backupProbeLease = preservedLease
                recoveryHeaders = preservedHeaders
                audioRecoveryScope = baseRequest.audioRecoveryScope
                if isShutDown {
                    backupProbeLease?.dispose()
                    backupProbeLease = nil
                    audioStartup.reset()
                    return
                }
                finishAudioRecovery(newHandle, status: .exhausted, audioURL: fallbackPlan.primaryRawURL, reason: "localAudioInconclusive", into: &batch)
                return
            }

            let appliedReloadSeek = positionCacheLock.withLock { state in
                state.selectReloadSeekTarget(currentGeneration: currentGeneration, deferredSeek: deferredSeek)
            }
            let targetTime: TimeInterval = appliedReloadSeek?.target
                ?? preDestroyObservedPos
                ?? baseRequest.resumeTime

            guard audioStartup.beginConstrainedExperimentalRawFallback(
                mediaURL: baseRequest.primaryURL,
                plan: fallbackPlan,
                retiredPriorHandle: true,
                now: postInitNow)
            else {
                playlistLoadEpoch = MPVPlaylistLoadEpochState()
                fileLoadedGeneration = nil
                cacheObservationWorkItem?.cancel()
                cacheObservationWorkItem = nil
                positionCacheLock.withLock { state in
                    guard state.generation == currentGeneration else { return }
                    state.markFileEnded(generation: currentGeneration)
                }
                backupProbeLease = preservedLease
                recoveryHeaders = preservedHeaders
                audioRecoveryScope = baseRequest.audioRecoveryScope
                finishAudioRecovery(newHandle, status: .exhausted, audioURL: fallbackPlan.primaryRawURL, reason: "localAudioInconclusive", into: &batch)
                return
            }
            backupProbeLease = preservedLease
            recoveryHeaders = preservedHeaders
            audioRecoveryScope = baseRequest.audioRecoveryScope
            playlistLoadEpoch = MPVPlaylistLoadEpochState()
            playlistLoadEpoch.beginLoad(
                generation: currentGeneration,
                expectedPath: baseRequest.primaryURL,
                priorEntryIDHint: nil,
                requiresStrictEntryFence: true)
            fileLoadedGeneration = nil
            cacheObservationWorkItem?.cancel()
            cacheObservationWorkItem = nil
            speedGeneration = MPVSpeedGenerationState()

            startPacingIfEnabled(newHandle, rate: lastRequestedSpeed)
            Self.setFlagProperty(newHandle, "pause", true)
            Self.setPropertyString(newHandle, "hwdec", baseRequest.forceHardwareDecode ? "videotoolbox" : "auto")
            Self.setPropertyString(newHandle, "vid", lastVideoTrackMode ?? (baseRequest.isVideoEnabled ? "auto" : "no"))
            Self.setStringMap(
                newHandle,
                name: "stream-lavf-o",
                entries: MPVSharedHTTPPolicy.weakNetworkStreamLavfOptionPairs())
            Self.setPropertyString(newHandle, "referrer", baseRequest.headers.referrer ?? "")
            Self.setPropertyString(newHandle, "user-agent", baseRequest.headers.userAgent ?? "")
            let headerFieldsStatus = Self.setStringArray(newHandle, name: "http-header-fields", values: baseRequest.headers.headerFields)
            let audioFilesStatus = Self.setStringArray(newHandle, name: "audio-files", values: [])
            let startValue = targetTime > 0.1 ? String(format: "%.3f", targetTime) : "none"
            Self.setPropertyString(newHandle, "start", startValue)
            _ = applySpeedLocked(newHandle, rate: lastRequestedSpeed)
            Self.setDoubleProperty(newHandle, "volume", lastVolumePercent)
            Self.setFlagProperty(newHandle, "mute", lastMuted)
            let effectiveAspect = lastAspect ?? baseRequest.aspect
            Self.setFlagProperty(newHandle, "keepaspect", effectiveAspect.keepAspect)
            Self.setDoubleProperty(newHandle, "panscan", effectiveAspect.panscan)
            Self.setPropertyString(newHandle, "video-crop", "")

            let loadStatus = (headerFieldsStatus >= 0 && audioFilesStatus >= 0)
                ? Self.runCommand(newHandle, ["loadfile", baseRequest.primaryURL, "replace"]) : -1
            guard loadStatus >= 0 else {
                finishAudioRecovery(newHandle, status: .exhausted, audioURL: fallbackPlan.primaryRawURL, reason: "localAudioInconclusive", into: &batch)
                return
            }
            let count = Self.int64Property(newHandle, "playlist-count")
            let firstEntryID = count == 1 ? Self.int64Property(newHandle, "playlist/0/id") : nil
            _ = playlistLoadEpoch.confirmExpectedEntryID(playlistCount: count, firstEntryID: firstEntryID)
            positionCacheLock.withLock { state in
                guard state.generation == currentGeneration else { return }
                state.markFileEnded(generation: currentGeneration)
                state.adoptPendingSeekForReload(
                    appliedEpoch: appliedReloadSeek?.seekEpoch,
                    appliedTarget: appliedReloadSeek?.target)
            }
            publishAudioDeadline(fallbackPlan.deadline, now: postInitNow, into: &batch)
            let deadlineWork = DispatchWorkItem { [weak self] in
                guard let self, !self.isShutDown,
                      self.audioRecoveryEpoch == retirementEpoch,
                      self.currentGeneration == retirementGen,
                      self.audioStartup.active,
                      let handle = self.mpv
                else { return }
                var timeoutBatch: [MPVRuntimeEvent] = []
                if self.audioStartup.deadline == nil {
                    self.finishAudioRecovery(
                        handle, status: .exhausted,
                        audioURL: self.audioStartup.expectedURL ?? fallbackPlan.primaryRawURL,
                        reason: "timeout", into: &timeoutBatch)
                } else {
                    self.checkExternalAudioRecoveryIfNeeded(handle, into: &timeoutBatch)
                }
                if !timeoutBatch.isEmpty { self.eventHandler(self.currentGeneration, timeoutBatch) }
            }
            audioRecoveryTimer = deadlineWork
            queue.asyncAfter(deadline: fallbackPlan.deadline, execute: deadlineWork)
        }

        private func applyMobileLocalAudioEffect(_ effect:SharedAudioStartupState.RelayEffect,
            handle:OpaquePointer,local:MobileExperimentalAudioAttachment,into batch:inout [MPVRuntimeEvent]) {
            switch effect {
            case .ignore,.submitLocal:return
            case .wait:
                scheduleAudioRecoveryDeadlineCheck(epoch:audioRecoveryEpoch)
            case .abort(let id):
                mpv_abort_async_command(handle,id)
                scheduleAudioRecoveryDeadlineCheck(epoch:audioRecoveryEpoch)
            case .awaitExactNegativeRetirement(let id):
                let complete=MPVSharedCommands.completeExternalAudioFilenamesForRetirement(handle)
                let next=audioStartup.reduceExperimentalRelay(.negativeRetirement(completeExternalAudioFilenames:complete),
                    id:id,now:.now(),current:local.owner,mediaMatches:Self.stringProperty(handle,"path")==audioStartup.mediaURL)
                applyMobileLocalAudioEffect(next,handle:handle,local:local,into:&batch)
            case .submitOriginalDirect(let raw,let id):
                let deferredSeek = pendingLocalAudioSeek
                pendingLocalAudioSeek = nil
                logAudioStartup("experimentalLocalRetirement",fields:"candidateHost=\(Self.diagnosticAudioHost(raw))",into:&batch)
                local.discard();mobileLocalAudio=nil;mobileLocalTokenURL=nil
                submitMobileDeferredRaw(handle,raw:raw,id:id,into:&batch)
                executeDeferredLocalAudioSeek(deferredSeek, handle: handle, into: &batch)
            case .ready(let raw):
                guard local.authorization.permitsLocalStartup(),local.relay.markExperimentalAudioAccepted(for:local.owner) else {
                    retireMobileLocalAudioToRawFallback(handle: handle, local: local, into: &batch)
                    return
                }
                let deferredSeek = pendingLocalAudioSeek
                pendingLocalAudioSeek = nil
                acceptedMobileLocalAudioOwner=local.owner
                acceptedMobileLocalAudioSeekEpoch=local.owner.seekEpoch
                logAudioStartup("experimentalLocalVerified",fields:"candidateHost=\(Self.diagnosticAudioHost(raw))",into:&batch)
                let attachedTrackURL = mobileLocalTokenURL?.absoluteString
                finishAudioRecovery(handle,status:.primaryReady,audioURL:raw,expectedTrackURL:attachedTrackURL,into:&batch)
                executeDeferredLocalAudioSeek(deferredSeek, handle: handle, into: &batch)
            case .rebuildInconclusive:
                retireMobileLocalAudioToRawFallback(handle: handle, local: local, into: &batch)
            }
        }

        private func checkExternalAudioRecoveryIfNeeded(_ handle: OpaquePointer, into batch: inout [MPVRuntimeEvent]) {
            if let id=audioStartup.experimentalRelayCommandID {
                guard let local=mobileLocalAudio,let tokenURL=mobileLocalTokenURL else {
                    retireMobileLocalAudioToRawFallback(handle: handle, local: mobileLocalAudio, into: &batch)
                    return
                }
                let now=DispatchTime.now()
                let matches=Self.stringProperty(handle,"path")==audioStartup.mediaURL
                let effect:SharedAudioStartupState.RelayEffect
                if !matches || audioStartup.experimentalOriginalDeadline.map({now >= $0})==true {
                    effect=audioStartup.reduceExperimentalRelay(.timeout,id:id,now:now,current:local.owner,mediaMatches:matches)
                } else if audioStartup.pendingCommand != nil {
                    scheduleAudioRecoveryDeadlineCheck(epoch:audioRecoveryEpoch);return
                } else {
                    let observed=MPVSharedCommands.externalAudioReadinessSnapshot(handle,expected:tokenURL.absoluteString)
                    effect=audioStartup.reduceExperimentalRelay(.readiness(observedFilename:observed.filename,selected:observed.selected,
                        sampleRate:observed.sampleRate),id:id,now:now,current:local.owner,mediaMatches:matches,
                        matchesCurrentToken:{url,owner in local.relay.matchesCurrentExperimentalAudioURL(url,for:owner)})
                }
                applyMobileLocalAudioEffect(effect,handle:handle,local:local,into:&batch)
                return
            }
            let now = DispatchTime.now()
            let inspectionState=audioStartup
            guard let event=inspectionState.inspectOrdinaryAudio(now:now,
                pathMatches:{ Self.stringProperty(handle,"path")==$0 },
                exactReady:{ Self.externalAudioIsReady(handle,expected:$0) },
                audioSelected:{ Self.stringProperty(handle,"current-tracks/audio/selected")=="yes" }) else{return}
            let failedURL:String?,failureReason:String
            switch audioStartup.reduce(event) {
            case .exhausted(let url,let reason):
                finishAudioRecovery(handle,status:.exhausted,audioURL:url,reason:reason,into:&batch);return
            case .ready(let url,let primary):
                finishAudioRecovery(handle,status:primary ? .primaryReady:.attached,audioURL:url,into:&batch);return
            case .retry(let url,let reason):
                failedURL=url;failureReason=reason
            default: return
            }
            if let failedURL {
                if audioStartupTrace != nil,activeAudioStartupTrace() != nil {
                    logAudioStartup("verificationFailed",fields:Self.audioStartupReadinessFields(handle,expected:failedURL)
                        + " legacyReason=\(failureReason)",into:&batch)
                }
                recordAudioHostFailure(failedURL, reason: failureReason)
            }
            if let headers = recoveryHeaders {
                guard Self.setPropertyString(handle, "referrer", headers.referrer ?? "") >= 0,
                      Self.setStringArray(handle, name: "http-header-fields", values: headers.headerFields) >= 0 else {
                    finishAudioRecovery(
                        handle, status: .exhausted, audioURL: failedURL, reason: "headerErr", into: &batch)
                    return
                }
                recoveryHeaders = nil
            }
            directVideoOnlyOpenCandidate = nil // No video-only proof once an audio attach may be submitted.
            var diagnosticSubmitFailures:[String]=[]
            audioStartup.promoteVerifiedBackupAfterFailure(backupProbeLease?.verifiedBackupIfCurrent(),failedURL:failedURL)
            let queueSnapshot=audioStartup
            let queued=MPVSharedCommands.attachQueuedAudio(handle,from:queueSnapshot,failedURL:failedURL,onSubmitFailure:{candidate,rc in
                recordAudioHostFailure(candidate,reason:"err=\(rc)")
                if audioStartupTrace != nil{diagnosticSubmitFailures.append("candidateHost=\(Self.diagnosticAudioHost(candidate)) rc=\(rc)")}
            })
            audioStartup.commitBackup(remaining:queued.remaining,nextID:queued.nextID,attachedURL:queued.attachment?.url,command:queued.attachment?.id)
            for fields in diagnosticSubmitFailures{logAudioStartup("attachSubmitError",fields:fields,into:&batch)}
            if let attachment=queued.attachment {
                if !queued.keepsBackupProbe {
                    backupProbeLease?.dispose()
                    backupProbeLease = nil
                }
                let candidate=attachment.url,id=attachment.id
                recordedFailureAudioURL = nil
                if activeAudioStartupTrace() != nil{
                    audioStartupTrace?.submit(id:id,at:CACurrentMediaTime())
                    logAudioStartup("attachSubmitted",fields:"cmd=\(id) candidateHost=\(Self.diagnosticAudioHost(candidate))",into:&batch)
                }
                batch.append(.audioRecovery(MPVAudioRecoveryReport(.trying, url: candidate)))
                queue.asyncAfter(deadline: .now() + MPVAudioRecoveryTiming.attachCommandTimeout) { [weak self] in
                    guard let self,!self.isShutDown,let handle=self.mpv,
                          case .abort(_,_,let failed)=self.audioStartup.reduce(.backupTimeout(id:id)) else { return }
                    // Timeout requested abort only; the owned negative reply decides failure.
                    _ = failed
                    if let trace=self.activeAudioStartupTrace(),trace.ownsCommand(id){
                        let now=CACurrentMediaTime()
                        self.eventHandler(self.currentGeneration,[.audioStartupDiagnostic(
                            "phase=attachAbortTimeout cmd=\(id) commandMs=\(MPVAudioStartupTrace.milliseconds(from:trace.submittedAt,to:now)) \(trace.fields(at:now))",trace.seekEpoch)])
                    }
                    mpv_abort_async_command(handle, id)
                }
                return
            }
            finishAudioRecovery(
                handle, status: .exhausted, audioURL: failedURL, reason: failureReason, into: &batch)
        }

        private func publishAudioDeadline(_ deadline: DispatchTime?, now: DispatchTime, into batch: inout [MPVRuntimeEvent]) {
            guard let deadline else { return }
            let remaining = deadline.uptimeNanoseconds >= now.uptimeNanoseconds
                ? deadline.uptimeNanoseconds - now.uptimeNanoseconds : 0
            batch.append(.externalAudioWaitDeadline(CACurrentMediaTime() + Double(remaining) / 1_000_000_000))
        }
        private func applyAudioReceipt(_ effect: SharedAudioStartupState.Effect, now: DispatchTime, into batch: inout [MPVRuntimeEvent]) {
            guard case let .receipt(url,reason,dispose,deadline)=effect else { return }
            if let reason { recordAudioHostFailure(url,reason:reason) }
            if dispose { backupProbeLease?.dispose();backupProbeLease=nil }
            publishAudioDeadline(deadline,now:now,into:&batch)
        }

        fileprivate func deliverOverlappedAudioPrecheck(
            generation: Int,
            primary: String?,
            deferredPrimary: String?,
            fallback: [String],
            receipt: SharedAudioAttemptReceipt?,
            mobileLocalAudio: MobileExperimentalAudioAttachment?,
            backupProbeLease: MPVAudioStartupPrecheck.BackupProbeLease?,
            referencePermit: SharedReferenceNativeQueuePermit?
        ) {
            queue.async { [weak self] in
                guard let self, !self.isShutDown, let handle = self.mpv,
                      self.currentGeneration == generation,
                      self.audioStartup.active, self.audioStartup.awaitingPrecheck,
                      referencePermit?.permitsIssued(generation: generation) ?? true
                else {
                    mobileLocalAudio?.discard()
                    backupProbeLease?.dispose()
                    return
                }
                let submittedURLs = [primary, deferredPrimary].compactMap { $0 } + fallback
                guard submittedURLs.compactMap(URL.init(string:)).allSatisfy({ SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0) }) else {
                    mobileLocalAudio?.discard()
                    backupProbeLease?.dispose()
                    _ = self.audioStartup.deliverAudioPrecheckOutcome(
                        primary: nil, deferred: nil, fallback: [], receipt: nil, exhausted: true, now: .now())
                    self.cancelAudioRecovery(handle, discardAcceptedLocalAudio: true)
                    self.exhaustedAudioRecovery = true
                    self.playlistLoadEpoch = MPVPlaylistLoadEpochState()
                    _ = Self.runCommand(handle, ["stop"])
                    self.eventHandler(generation, [.loadCommandResult(code: -1, message: MPVLoadRequest.mediaPolicyExcludedMessage, submittedAt: CACurrentMediaTime())])
                    return
                }
                let currentSeekEpoch = self.positionCacheLock.withLock { $0.seekGeneration }
                let effectiveLocalAudio: MobileExperimentalAudioAttachment?
                if let mobileLocalAudio, mobileLocalAudio.owner.seekEpoch == currentSeekEpoch {
                    effectiveLocalAudio = mobileLocalAudio
                } else {
                    mobileLocalAudio?.discard()
                    effectiveLocalAudio = nil
                }
                self.backupProbeLease?.dispose()
                self.backupProbeLease = backupProbeLease
                self.mobileLocalAudio = effectiveLocalAudio
                self.mobileLocalTokenURL = nil
                if receipt != nil {
                    self.audioReceiptFence = .init(generation: generation, seekEpoch: currentSeekEpoch)
                }
                let now = DispatchTime.now()
                let delivery = self.audioStartup.deliverAudioPrecheckOutcome(
                    primary: primary,
                    deferred: deferredPrimary,
                    fallback: fallback,
                    receipt: receipt,
                    exhausted: false,
                    now: now)
                var batch: [MPVRuntimeEvent] = []
                switch delivery {
                case .ignore:
                    effectiveLocalAudio?.discard()
                    self.mobileLocalAudio = nil
                    backupProbeLease?.dispose()
                    if self.backupProbeLease === backupProbeLease { self.backupProbeLease = nil }
                case .storedForFileLoaded:
                    break
                case .attachNow(let chosenPrimary, _):
                    _ = self.attachDeferredAudioOnQueue(
                        handle,
                        deferredPrimary: chosenPrimary,
                        drainHandleIncarnation: self.handleIncarnation,
                        drainHandleAddress: UInt(bitPattern: handle),
                        into: &batch)
                case .attachBackupQueueNow:
                    self.checkExternalAudioRecoveryIfNeeded(handle, into: &batch)
                    if self.audioStartup.active { self.scheduleAudioRecoveryDeadlineCheck(epoch: self.audioRecoveryEpoch) }
                case .recoverOrExhausted:
                    self.finishAudioRecovery(handle, status: .exhausted, audioURL: nil, reason: "precheckExhausted", into: &batch)
                }
                if !batch.isEmpty { self.eventHandler(self.currentGeneration, batch) }
            }
        }

        func cancelOverlappedAudioPrecheck(
            generation: Int,
            referencePermit: SharedReferenceNativeQueuePermit? = nil,
            onStopped: (@Sendable (_ permitWasIssued: Bool) -> Void)? = nil
        ) {
            queue.async { [weak self] in
                guard let self, !self.isShutDown, let handle = self.mpv,
                      self.currentGeneration == generation else {
                    onStopped?(referencePermit?.wasIssued ?? false)
                    return
                }
                _ = self.audioStartup.deliverAudioPrecheckOutcome(
                    primary: nil, deferred: nil, fallback: [], receipt: nil, exhausted: true, now: .now())
                self.cancelAudioRecovery(handle, discardAcceptedLocalAudio: true)
                self.exhaustedAudioRecovery = true
                self.playlistLoadEpoch = MPVPlaylistLoadEpochState()
                _ = Self.runCommand(handle, ["stop"])
                onStopped?(referencePermit?.wasIssued ?? false)
            }
        }

        @discardableResult
        private func attachDeferredAudioOnQueue(
            _ handle: OpaquePointer,
            deferredPrimary: String,
            drainHandleIncarnation: UInt64,
            drainHandleAddress: UInt,
            into batch: inout [MPVRuntimeEvent]
        ) -> Bool {
            if let local=mobileLocalAudio,local.raw.absoluteString==deferredPrimary,local.authorization.permitsLocalStartup() {
                let (tokenURL,disposition)=local.relay.takeReadyExperimentalAudioResult(for:local.owner)
                logAudioStartup("experimentalLateTake",fields:"disposition=\(disposition.rawValue) taken=\(tokenURL != nil ? 1:0) candidateHost=\(Self.diagnosticAudioHost(deferredPrimary))",into:&batch)
                if disposition == .ready,let tokenURL,
                   case .submitLocal(let admittedToken,let id)=audioStartup.beginExperimentalRelay(owner:local.owner,
                    current:local.owner,token:tokenURL,now:.now(),enabled:true,
                    authorizesAudioToken:{url,owner in local.relay.authorizesExperimentalAudioURL(url,for:owner)}) {
                    mobileLocalTokenURL=admittedToken
                    let rc=MPVSharedCommands.runCommand(handle,["audio-add",admittedToken.absoluteString,"select"],asyncID:id)
                    if let trace=activeAudioStartupTrace() {
                        audioStartupTrace?.submit(id:id,at:CACurrentMediaTime())
                        if rc>=0 {
                            audioPendingEventTiming = .init(key:.init(attempt:.mobile(currentGeneration),seekEpoch:trace.seekEpoch,commandID:id),submittedAt:.now())
                        }
                        logAudioStartup("attachSubmitted",fields:"cmd=\(id) rc=\(rc) candidateHost=\(Self.diagnosticAudioHost(deferredPrimary)) initialPrimary=1 localToken=1",into:&batch)
                    }
                    let localEffect=audioStartup.reduceExperimentalRelay(.submit(status:rc),id:id,now:.now(),
                        current:local.owner,mediaMatches:Self.stringProperty(handle,"path")==audioStartup.mediaURL)
                    applyMobileLocalAudioEffect(localEffect,handle:handle,local:local,into:&batch)
                    guard self.handleIncarnationState.matches(
                        incarnation: drainHandleIncarnation,
                        address: drainHandleAddress),
                        self.mpv == handle
                    else { return false }
                    if rc>=0 {
                        let epoch=audioRecoveryEpoch,gen=currentGeneration
                        queue.asyncAfter(deadline:.now() + .milliseconds(450)){[weak self] in
                            guard let self,!self.isShutDown,self.audioRecoveryEpoch==epoch,self.currentGeneration==gen,
                                  self.audioStartup.experimentalRelayCommandID==id,self.audioStartup.pendingCommand==id,
                                  let handle=self.mpv,let currentLocal=self.mobileLocalAudio else{return}
                            var abortBatch:[MPVRuntimeEvent]=[]
                            let next=self.audioStartup.reduceExperimentalRelay(.timeout,id:id,now:.now(),
                                current:currentLocal.owner,mediaMatches:Self.stringProperty(handle,"path")==self.audioStartup.mediaURL)
                            self.applyMobileLocalAudioEffect(next,handle:handle,local:currentLocal,into:&abortBatch)
                            if !abortBatch.isEmpty{self.eventHandler(self.currentGeneration,abortBatch)}
                        }
                    }
                    return true
                } else {
                    local.discard();mobileLocalAudio=nil;mobileLocalTokenURL=nil
                }
            } else if let local=mobileLocalAudio,local.raw.absoluteString==deferredPrimary {
                // Startup admission may have expired independently of the signed
                // media owner. Discard the unused local token; keep raw fallback.
                local.discard();mobileLocalAudio=nil;mobileLocalTokenURL=nil
            }
            submitMobileDeferredRaw(handle,raw:deferredPrimary,id:audioStartup.nextCommand(),into:&batch)
            return true
        }

        private func scheduleAudioRecoveryDeadlineCheck(epoch: UInt64) {
            audioRecoveryTimer?.cancel()
            audioRecoveryTimer = nil
            guard audioRecoveryEpoch == epoch,let nextDeadline=audioStartup.nextCheck else { return }
            let now = DispatchTime.now()
            let fireAt = nextDeadline > now ? nextDeadline : now + .milliseconds(5)
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.audioRecoveryEpoch == epoch, !self.isShutDown, let handle = self.mpv else { return }
                self.audioRecoveryTimer = nil
                var batch: [MPVRuntimeEvent] = []
                self.checkExternalAudioRecoveryIfNeeded(handle, into: &batch)
                if !batch.isEmpty { self.eventHandler(self.currentGeneration, batch) }
                if self.audioRecoveryEpoch == epoch, self.audioStartup.active {
                    self.scheduleAudioRecoveryDeadlineCheck(epoch: epoch)
                }
            }
            audioRecoveryTimer = work
            queue.asyncAfter(deadline: fireAt, execute: work)
        }

        private func scheduleEventDrain() {
            let shouldSchedule = drainStateLock.withLock { isScheduled -> Bool in
                if isScheduled { return false }
                isScheduled = true
                return true
            }
            guard shouldSchedule else { return }
            queue.async { [weak self] in
                self?.drainEventsOnQueue()
            }
        }

        private func drainEventsOnQueue() {
            drainStateLock.withLock { $0 = false }
            guard !isShutDown, let handle = mpv else { return }
            let drainHandleIncarnation = handleIncarnation
            let drainHandleAddress = UInt(bitPattern: handle)

            var batch: [MPVRuntimeEvent] = []
            batch.reserveCapacity(16)

            while !isShutDown,
                  self.handleIncarnationState.matches(
                      incarnation: drainHandleIncarnation,
                      address: drainHandleAddress),
                  self.mpv == handle,
                  let eventPtr = mpv_wait_event(handle, 0)
            {
                let event = eventPtr.pointee
                if audioPendingEventTiming != nil,fileLoadedGeneration==currentGeneration,
                   let id=audioStartup.pendingCommand,audioStartup.awaitingInitial(id),
                   let trace=audioStartupTrace,let expected=audioStartup.expectedURL {
                    audioPendingEventTiming?.observeNative(event,key:.init(attempt:.mobile(currentGeneration),seekEpoch:trace.seekEpoch,commandID:id),
                        expected:expected,sampleRatePropertyID:MPVObservedProperty.audioSampleRate.rawValue)
                }
                switch event.event_id {
                case MPV_EVENT_NONE:
                    if !batch.isEmpty {
                        eventHandler(currentGeneration, batch)
                    }
                    return
                case MPV_EVENT_SHUTDOWN:
                    if pacing != nil { pacingBoundary(.stop, handle) }
                    if !batch.isEmpty {
                        eventHandler(currentGeneration, batch)
                    }
                    return
                case MPV_EVENT_START_FILE:
                    let entryID = event.data?
                        .assumingMemoryBound(to: mpv_event_start_file.self).pointee.playlist_entry_id ?? 0
                    if !playlistLoadEpoch.handleStartFile(playlistEntryID: entryID) {
                        // Only drop cache state if no confirmed active entry is loaded.
                        if playlistLoadEpoch.loadedGeneration == nil {
                            fileLoadedGeneration = nil
                            cacheObservationWorkItem?.cancel()
                            cacheObservationWorkItem = nil
                            positionCacheLock.withLock { $0.markFileEnded(generation: currentGeneration) }
                        }
                    }
                case MPV_EVENT_FILE_LOADED:
                    let observedPath = Self.stringProperty(handle, "path")
                    let liveState = Self.singleEntryPlayingState(handle)
                    if playlistLoadEpoch.requiresStrictEntryFence {
                        guard playlistLoadEpoch.shouldDeliverFileLoaded(
                            generation: currentGeneration,
                            observedPath: observedPath,
                            playlistCount: liveState.count,
                            playingEntryID: liveState.playingID),
                            playlistLoadEpoch.handleFileLoaded(
                                observedPath: observedPath,
                                playlistCount: liveState.count,
                                playingEntryID: liveState.playingID)
                        else {
                            // Reject stale/mismatched FILE_LOADED on physically replaced attempts
                            // before emitting `.fileLoaded` or consuming `audioStartup.reduce(.fileLoaded)`.
                            if playlistLoadEpoch.loadedGeneration == nil {
                                fileLoadedGeneration = nil
                                cacheObservationWorkItem?.cancel()
                                cacheObservationWorkItem = nil
                                positionCacheLock.withLock { $0.markFileEnded(generation: currentGeneration) }
                            }
                            continue
                        }
                        directVideoOnlyOpenCandidate = nil
                        fileLoadedGeneration = currentGeneration
                        positionCacheLock.withLock { $0.markFileLoaded(generation: currentGeneration) }
                    } else {
                        directVideoOnlyOpenCandidate = nil
                        // Baseline 1153 launch: native identity gate applies strictly to cache mapping;
                        // never suppress normal playback `.fileLoaded`, property seeding, or audio recovery.
                        if playlistLoadEpoch.handleFileLoaded(
                            observedPath: observedPath,
                            playlistCount: liveState.count,
                            playingEntryID: liveState.playingID)
                        {
                            fileLoadedGeneration = currentGeneration
                            positionCacheLock.withLock { $0.markFileLoaded(generation: currentGeneration) }
                        } else {
                            fileLoadedGeneration = nil
                            cacheObservationWorkItem?.cancel()
                            cacheObservationWorkItem = nil
                            positionCacheLock.withLock { $0.markFileEnded(generation: currentGeneration) }
                        }
                    }
                    seedCoreProperties(from: handle, into: &batch)
                    if fileLoadedGeneration == currentGeneration {
                        let host = observedPath.flatMap { URL(string: $0)?.host?.lowercased() }
                        batch.append(.openedVideoURLHost(host))
                    }
                    batch.append(.fileLoaded)
                    if audioStartup.active, fileLoadedGeneration == currentGeneration, activeAudioStartupTrace() != nil,
                       audioStartupTrace?.fileLoaded(at:CACurrentMediaTime()) == true{
                        logAudioStartup("fileLoaded",fields:Self.audioStartupReadinessFields(handle,expected:audioStartup.expectedURL),into:&batch)
                    }
                    let now=DispatchTime.now()
                    let effect=audioStartup.reduce(.fileLoaded(selected:audioStartup.needsFileLoadedSelection && Self.stringProperty(handle,"current-tracks/audio/selected")=="yes",now:now))
                    switch effect {
                    case .attachDeferred(let deferredPrimary):
                        guard attachDeferredAudioOnQueue(
                            handle,
                            deferredPrimary: deferredPrimary,
                            drainHandleIncarnation: drainHandleIncarnation,
                            drainHandleAddress: drainHandleAddress,
                            into: &batch)
                        else { break }
                    case .armDeadline(let deadline):
                        publishAudioDeadline(deadline,now:now,into:&batch)
                        checkExternalAudioRecoveryIfNeeded(handle,into:&batch)
                        if audioStartup.active{scheduleAudioRecoveryDeadlineCheck(epoch:audioRecoveryEpoch)}
                    default: break
                    }
                case MPV_EVENT_COMMAND_REPLY:
                    let id=event.reply_userdata
                    if audioStartup.owns(id) {
                        if audioStartup.experimentalRelayCommandID == id, let local = mobileLocalAudio {
                            if let trace=activeAudioStartupTrace(),trace.ownsCommand(id) {
                                let clock=CACurrentMediaTime()
                                logAudioStartup("attachReturned",fields:"cmd=\(id) rc=\(event.error) localToken=1 commandMs=\(MPVAudioStartupTrace.milliseconds(from:trace.submittedAt,to:clock))",into:&batch)
                                audioStartupTrace?.returned(id:id)
                            }
                            audioPendingEventTiming=nil
                            let effect=audioStartup.reduceExperimentalRelay(.commandReply(status:event.error),id:id,
                                now:.now(),current:local.owner,mediaMatches:Self.stringProperty(handle,"path")==audioStartup.mediaURL)
                            applyMobileLocalAudioEffect(effect,handle:handle,local:local,into:&batch)
                            guard self.handleIncarnationState.matches(
                                incarnation: drainHandleIncarnation,
                                address: drainHandleAddress),
                                self.mpv == handle
                            else { break }
                            if audioStartup.shouldInspectExperimentalRelayAfterReply(id:id,effect:effect) {
                                checkExternalAudioRecoveryIfNeeded(handle,into:&batch)
                                guard self.handleIncarnationState.matches(
                                    incarnation: drainHandleIncarnation,
                                    address: drainHandleAddress),
                                    self.mpv == handle
                                else { break }
                            }
                            continue
                        }
                        if let trace=activeAudioStartupTrace(),trace.ownsCommand(id) {
                            let clock=CACurrentMediaTime()
                            let fields = audioStartup.awaitingInitial(id) ? (audioPendingEventTiming?.fields(for:.init(
                                attempt:.mobile(currentGeneration),seekEpoch:trace.seekEpoch,commandID:id)) ?? [:]) : [:]
                            let pending = fields.sorted { $0.key < $1.key }.map { "\($0.key)=\(String(format:"%.1f",$0.value))" }.joined(separator:" ")
                            logAudioStartup("attachReturned",fields:"cmd=\(id) rc=\(event.error) abortRequested=\(audioStartup.abortWasRequested(for:id)==true) commandMs=\(MPVAudioStartupTrace.milliseconds(from:trace.submittedAt,to:clock)) \(pending)",into:&batch)
                            audioStartupTrace?.returned(id:id)
                        }
                        audioPendingEventTiming=nil
                        let now=DispatchTime.now()
                        let backup=event.error<0 && audioStartup.awaitingInitial(id) ? backupProbeLease?.verifiedBackupIfCurrent():nil
                        applyAudioReceipt(audioStartup.reduce(.commandReply(id:id,status:event.error,now:now,
                            verifiedBackup:backup,policy:.preserveTimeoutOnly)),now:now,into:&batch)
                        checkExternalAudioRecoveryIfNeeded(handle,into:&batch)
                        if audioStartup.active{scheduleAudioRecoveryDeadlineCheck(epoch:audioRecoveryEpoch)}
                    }
                case MPV_EVENT_VIDEO_RECONFIG:
                    nativeStartupTap.videoReconfigured = true
                    refreshNativeStartupTapVideoSizeLocked(handle)
                    batch.append(.videoReconfig)
                case MPV_EVENT_SEEK:
                    let activeResumeTime = MPVPlayerRenderingEngine.effectiveInitialStartTime(
                        resumeTime: activeLoadRequest?.resumeTime ?? 0,
                        benchStartSeconds: autoBenchConfig?.startSeconds
                    )
                    let seekSnapshot = positionCacheLock.withLock { state -> (matchesGeneration: Bool, seekGeneration: UInt64, requestedSeekTarget: Double?) in
                        guard state.generation == currentGeneration else {
                            return (false, state.seekGeneration, state.requestedSeekTarget)
                        }
                        let snapshot = (true, state.seekGeneration, state.requestedSeekTarget)
                        if !MPVPlayerRenderingEngine.shouldIgnoreInitialResumeSeekEvent(
                            resumeTime: activeResumeTime,
                            seekGeneration: state.seekGeneration,
                            requestedSeekTarget: state.requestedSeekTarget
                        ) {
                            state.seekStarted()
                        }
                        return snapshot
                    }
                    if seekSnapshot.matchesGeneration,
                       MPVPlayerRenderingEngine.shouldIgnoreInitialResumeSeekEvent(
                           resumeTime: activeResumeTime,
                           seekGeneration: seekSnapshot.seekGeneration,
                           requestedSeekTarget: seekSnapshot.requestedSeekTarget
                       )
                    {
                        continue
                    }
                    cancelStartupTapRecheckLocked()
                    nativeStartupTap.clear()
                    audioPendingEventTiming=nil
                    let retiringLocal: MobileExperimentalAudioAttachment?
                    if let local=mobileLocalAudio {
                        if acceptedMobileLocalAudioOwner == local.owner {
                            retiringLocal = nil
                            // Seek epoch was already advanced before submitting the mpv seek command;
                            // do not tear down or discard the active accepted local audio route here.
                        } else {
                            retiringLocal = local
                            mobileLocalAudio=nil;mobileLocalTokenURL=nil;acceptedMobileLocalAudioOwner=nil;acceptedMobileLocalAudioSeekEpoch=0
                        }
                    } else {
                        retiringLocal = nil
                    }
                    if audioStartup.active {
                        let retirementEffect = audioStartup.clearAbortIntent()
                        if retirementEffect == .rebuildInconclusive {
                            retireMobileLocalAudioToRawFallback(handle: handle, local: retiringLocal, into: &batch)
                            break
                        }
                    }
                    backupProbeLease?.dispose()
                    backupProbeLease = nil
                    retiringLocal?.discard()
                case MPV_EVENT_PLAYBACK_RESTART:
                    // An older restart can already be queued while a newer seek is still running.
                    guard Self.flagProperty(handle, "seeking") != true else { continue }
                    let position = Self.doubleProperty(handle, MPVObservedProperty.timePos.name)
                    let restartAt = CACurrentMediaTime()
                    guard let epoch = positionCacheLock.withLock({ state -> UInt64? in
                        guard state.generation == currentGeneration, state.restart() else { return nil }
                        if let position { _ = state.observe(position, generation: currentGeneration, at: restartAt) }
                        return state.seekGeneration
                    }) else { continue }
                    if referenceRetainedEligible,fileLoadedGeneration==currentGeneration,epoch==0 {
                        referenceRetainedSawRestart=true
                        if let position,let request=activeLoadRequest,position > request.resumeTime+0.05 {
                            referenceRetainedObservedAdvance=true
                        }
                    }
                    if epoch == 0 {
                        nativeStartupTap.sawPlaybackRestart = true
                        if nativeStartupTap.isActive {
                            if let paused = Self.flagProperty(handle, "pause") {
                                nativeStartupTap.isPaused = paused
                            }
                            if let coreIdle = Self.flagProperty(handle, "core-idle") {
                                nativeStartupTap.isCoreIdle = coreIdle
                            }
                            if let pausedForCache = Self.flagProperty(handle, "paused-for-cache") {
                                nativeStartupTap.isPausedForCache = pausedForCache
                            }
                            refreshNativeStartupTapVideoSizeLocked(handle)
                            if let position, position.isFinite, position >= 0 {
                                evaluateNativeStartupTapLocked(position: position, source: "nativeRestart", into: &batch)
                            }
                            if nativeStartupTap.isActive, !audioStartup.active, !exhaustedAudioRecovery, !nativeStartupTap.isPaused {
                                scheduleStartupVideoAdvanceRecheckLocked(for: currentGeneration)
                            }
                        }
                    }
                    scheduleDemuxerCacheObservation(force: true)
                    self.startAutoBenchIfNeeded(handle)
                    batch.append(.playbackRestart(epoch))
                case MPV_EVENT_END_FILE:
                    let endFile = event.data?.assumingMemoryBound(to: mpv_event_end_file.self).pointee
                    let entryID = endFile?.playlist_entry_id ?? 0
                    guard !playlistLoadEpoch.isPriorTerminalEvent(playlistEntryID: entryID) else { continue }
                    let videoReceipt = endFile.flatMap { end -> MPVDirectVideoOpenReceipt? in
                        guard end.reason == MPV_END_FILE_REASON_ERROR,
                              playlistLoadEpoch.currentGeneration == currentGeneration else { return nil }
                        return MPVDirectVideoOpenReceipt.make(candidate: directVideoOnlyOpenCandidate,
                            attempt: .mobile(currentGeneration), expectedEntryID: playlistLoadEpoch.expectedEntryID,
                            activeEntryID: playlistLoadEpoch.activeEntryID, endingEntryID: entryID,
                            errorCode: end.error, fileLoaded: fileLoadedGeneration == currentGeneration,
                            externalAttachPending: audioStartup.pendingCommand != nil)
                    }
                    if playlistLoadEpoch.expectedEntryID == entryID { directVideoOnlyOpenCandidate = nil }
                    // Cache ownership is stricter than terminal delivery. The current open may
                    // fail before START_FILE or without a readable single-entry playlist.
                    let endedCurrentEntry = playlistLoadEpoch.handleEndFile(playlistEntryID: entryID)
                    if endedCurrentEntry {
                        cancelStartupTapRecheckLocked()
                        nativeStartupTap.clear()
                        referenceRetainedOffer=nil;referenceRetainedEligible=false
                        fileLoadedGeneration = nil
                        audioStartupTrace = nil
                        cacheObservationWorkItem?.cancel()
                        cacheObservationWorkItem = nil
                        positionCacheLock.withLock { $0.markFileEnded(generation: currentGeneration) }
                    }
                    if let endFile {
                        switch endFile.reason {
                        case MPV_END_FILE_REASON_EOF:
                            batch.append(.endFileEOF)
                        case MPV_END_FILE_REASON_ERROR:
                            batch.append(.endFileError(code: endFile.error, message: Self.errorString(endFile.error), videoReceipt: videoReceipt))
                        default:
                            if endedCurrentEntry {
                                batch.append(.endFileUnexpected(reasonCode: endFile.reason.rawValue, errorCode: endFile.error))
                            }
                        }
                    }
                case MPV_EVENT_AUDIO_RECONFIG:
                    if MPVAudioReadinessObserver.shouldWake(propertyID:nil, audioReconfigured:true,
                        active:audioStartup.active && (audioStartup.deadline != nil || audioStartup.experimentalRelayCommandID != nil),
                        fileLoaded:fileLoadedGeneration == currentGeneration,attachPending:audioStartup.pendingCommand != nil) {
                        checkExternalAudioRecoveryIfNeeded(handle, into: &batch)
                    }
                case MPV_EVENT_PROPERTY_CHANGE:
                    if MPVAudioReadinessObserver.shouldWake(propertyID:event.reply_userdata,
                        active:audioStartup.active && (audioStartup.deadline != nil || audioStartup.experimentalRelayCommandID != nil),
                        fileLoaded:fileLoadedGeneration == currentGeneration,attachPending:audioStartup.pendingCommand != nil) {
                        checkExternalAudioRecoveryIfNeeded(handle, into: &batch)
                    } else if event.reply_userdata == Self.pacingSpeedID,
                       let property = event.data?.assumingMemoryBound(to: mpv_event_property.self).pointee,
                       property.format == MPV_FORMAT_DOUBLE, let data = property.data {
                        pacingBoundary(.rate(data.load(as: Double.self)), handle)
                    } else if event.reply_userdata == MPVObservedProperty.audioSampleRate.rawValue {
                        if let property = event.data?.assumingMemoryBound(to: mpv_event_property.self).pointee,
                           property.format == MPV_FORMAT_DOUBLE, let data = property.data
                        {
                            let rate = data.assumingMemoryBound(to: Double.self).pointee
                            if rate.isFinite, rate > 0 {
                                checkExternalAudioRecoveryIfNeeded(handle, into: &batch)
                            }
                        }
                    } else if event.reply_userdata == MPVObservedProperty.timePos.rawValue {
                        if let property = event.data?.assumingMemoryBound(to: mpv_event_property.self).pointee,
                           property.format == MPV_FORMAT_DOUBLE, let data = property.data
                        {
                            let seconds = data.assumingMemoryBound(to: Double.self).pointee
                            if seconds.isFinite, seconds >= 0 {
                                recordObservedPosition(seconds, into: &batch)
                            }
                        }
                    } else if event.reply_userdata == MPVObservedProperty.demuxerCacheTime.rawValue {
                        // A queued property payload can predate the latest seek.
                        // Mark dirty only; a buffer consumer requests a fresh map.
                        positionCacheLock.withLock { state in
                            if state.generation == currentGeneration { state.markCacheChanged() }
                        }
                    } else if let mapped = Self.decodePropertyEvent(event) {
                        switch mapped {
                        case .pause(let paused):
                            nativeStartupTap.isPaused = paused
                        case .pausedForCache(let buffering):
                            nativeStartupTap.isPausedForCache = buffering
                        case .coreIdle(let idle):
                            nativeStartupTap.isCoreIdle = idle
                        case .videoWidth(let width):
                            if width > 0 { nativeStartupTap.videoWidth = width }
                        case .videoHeight(let height):
                            if height > 0 { nativeStartupTap.videoHeight = height }
                        default: break
                        }
                        if pacing != nil {
                            switch mapped {
                            case .pause(let paused):
                                pacingBoundary(paused ? .pause : .resume, handle)
                            case .hwdecCurrent(let raw):
                                if Self.pacingEnabled, let pacing {
                                    PlayerMetricsLog.diagnostic(pacing.hardwareChange(raw))
                                }
                            default: break
                            }
                        }
                        batch.append(mapped)
                    }
                default:
                    break
                }
            }

            if !batch.isEmpty {
                eventHandler(currentGeneration, batch)
            }
            if !isShutDown,
               self.mpv != nil,
               !self.handleIncarnationState.matches(
                   incarnation: drainHandleIncarnation,
                   address: drainHandleAddress)
            {
                scheduleEventDrain()
            }
        }

        private static func decodePropertyEvent(_ event: mpv_event) -> MPVRuntimeEvent? {
            guard let propPtr = event.data else { return nil }
            let prop = propPtr.assumingMemoryBound(to: mpv_event_property.self).pointee
            guard let propertyID = MPVObservedProperty(rawValue: event.reply_userdata) else { return nil }

            switch propertyID {
            case .timePos: return nil // Handled under the position lock before generic decoding.
            case .duration:
                guard prop.format == MPV_FORMAT_DOUBLE, let data = prop.data else { return nil }
                return .duration(data.assumingMemoryBound(to: Double.self).pointee)
            case .pause:
                guard prop.format == MPV_FORMAT_FLAG, let data = prop.data else { return nil }
                return .pause(data.assumingMemoryBound(to: Int32.self).pointee != 0)
            case .pausedForCache:
                guard prop.format == MPV_FORMAT_FLAG, let data = prop.data else { return nil }
                return .pausedForCache(data.assumingMemoryBound(to: Int32.self).pointee != 0)
            case .eofReached:
                guard prop.format == MPV_FORMAT_FLAG, let data = prop.data else { return nil }
                return .eofReached(data.assumingMemoryBound(to: Int32.self).pointee != 0)
            case .demuxerCacheTime: return nil // Read the current demuxer state under its seek/media fence.
            case .videoWidth:
                guard prop.format == MPV_FORMAT_INT64, let data = prop.data else { return nil }
                return .videoWidth(Int(data.assumingMemoryBound(to: Int64.self).pointee))
            case .videoHeight:
                guard prop.format == MPV_FORMAT_INT64, let data = prop.data else { return nil }
                return .videoHeight(Int(data.assumingMemoryBound(to: Int64.self).pointee))
            case .hwdecCurrent:
                if prop.format == MPV_FORMAT_NONE || prop.data == nil {
                    return .hwdecCurrent(nil)
                }
                guard prop.format == MPV_FORMAT_STRING, let data = prop.data else { return nil }
                // For MPV_FORMAT_STRING, `prop.data` is `char **`.
                let cStringPtr = data.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee
                return .hwdecCurrent(cStringPtr.map { String(cString: $0) })
            case .coreIdle:
                guard prop.format == MPV_FORMAT_FLAG, let data = prop.data else { return nil }
                return .coreIdle(data.assumingMemoryBound(to: Int32.self).pointee != 0)
            case .videoSigPeak:
                guard prop.format == MPV_FORMAT_DOUBLE, let data = prop.data else { return nil }
                return .videoSigPeak(data.assumingMemoryBound(to: Double.self).pointee)
            case .audioSampleRate:
                return nil
            }
        }

        @discardableResult
        private static func setOptionString(_ mpv: OpaquePointer, _ name: String, _ value: String) -> Int32 {
            mpv_set_option_string(mpv, name, value)
        }

        @discardableResult
        private static func setPropertyString(_ mpv: OpaquePointer, _ name: String, _ value: String) -> Int32 {
            mpv_set_property_string(mpv, name, value)
        }

        @discardableResult
        private static func setFlagProperty(_ mpv: OpaquePointer, _ name: String, _ value: Bool) -> Int32 {
            var flag: Int32 = value ? 1 : 0
            return mpv_set_property(mpv, name, MPV_FORMAT_FLAG, &flag)
        }

        @discardableResult
        private static func setFlagPropertyAsync(_ mpv: OpaquePointer, _ name: String, _ value: Bool) -> Int32 {
            var flag: Int32 = value ? 1 : 0
            return mpv_set_property_async(mpv, 0, name, MPV_FORMAT_FLAG, &flag)
        }

        @discardableResult
        private static func setDoubleProperty(_ mpv: OpaquePointer, _ name: String, _ value: Double) -> Int32 {
            var number = value
            return mpv_set_property(mpv, name, MPV_FORMAT_DOUBLE, &number)
        }

        @discardableResult
        private static func setStringArray(_ mpv: OpaquePointer, name: String, values: [String]) -> Int32 {
            MPVSharedCommands.setStringArray(mpv, name:name, values:values)
        }

        @discardableResult
        private static func setStringMap(
            _ mpv: OpaquePointer,
            name: String,
            entries: [(String, String)],
            asOption: Bool = false
        ) -> Int32 {
            MPVSharedCommands.setStringMap(mpv, name: name, entries: entries, asOption: asOption)
        }

        @discardableResult
        private static func runCommand(_ mpv: OpaquePointer, _ args: [String], asyncID: UInt64? = nil) -> Int32 {
            MPVSharedCommands.runCommand(mpv, args, asyncID:asyncID)
        }

        private static func errorString(_ code: Int32) -> String {
            mpv_error_string(code).map { String(cString: $0) } ?? "libmpv error (\(code))"
        }
    }
#endif

// MARK: - MPVPlayerRenderingEngine

// Timings use monotonic CACurrentMediaTime() on event delivery; fileLoaded includes
// demuxer work, not just network. Unobservable stages emit "unknown" explicitly and
// engine markers (playbackRestart/timePos) are never reported as display presentation.
nonisolated struct MPVStartupMilestones {
    enum Milestone: String {
        case loadCommandAccepted = "loadToCommandAcceptedMs"
        case fileLoaded = "loadToFileLoadedMs"
        case audioReady = "loadToAudioReadyMs"
        case videoReconfigured = "loadToVideoReconfiguredMs"
        case unpauseRequested = "loadToUnpauseRequestedMs"
    }

    enum Outcome: String, Sendable {
        case engineMarker
        case failed
        case cancelled
        case paused
    }

    private static let attemptSequence = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    static func makeOpaqueAttemptID() -> String {
        let seq = attemptSequence.withLock { value -> UInt64 in
            value &+= 1
            return value
        }
        return "mpv-\(seq)-\(UUID().uuidString.prefix(8).lowercased())"
    }

    let loadSubmittedAt: CFTimeInterval
    let attemptID: String
    let logicalSessionID: String
    let generation: Int
    let expectsExternalAudio: Bool
    var prepareDrainMs: Double?
    var prepareInitMs: Double?
    var prepareRelayPreflightMs: Double?
    var standbyAdopted: Bool?
    var standbyTakeState: String?
    var standbyMissReason: String?
    private var milestones: [Milestone: CFTimeInterval] = [:]

    init(
        loadSubmittedAt: CFTimeInterval,
        attemptID: String = MPVStartupMilestones.makeOpaqueAttemptID(),
        logicalSessionID: String = "unknown",
        generation: Int = 0,
        expectsExternalAudio: Bool = false,
        prepareDrainMs: Double? = nil,
        prepareInitMs: Double? = nil,
        prepareRelayPreflightMs: Double? = nil,
        standbyAdopted: Bool? = nil,
        standbyTakeState: String? = nil,
        standbyMissReason: String? = nil
    ) {
        self.loadSubmittedAt = loadSubmittedAt
        self.attemptID = attemptID
        self.logicalSessionID = logicalSessionID
        self.generation = generation
        self.expectsExternalAudio = expectsExternalAudio
        self.prepareDrainMs = prepareDrainMs
        self.prepareInitMs = prepareInitMs
        self.prepareRelayPreflightMs = prepareRelayPreflightMs
        self.standbyAdopted = standbyAdopted
        self.standbyTakeState = standbyTakeState
        self.standbyMissReason = standbyMissReason
    }

    static func shouldCapture(diagnosticsEnabled: Bool, isAudioOnly: Bool, isLiveStream: Bool) -> Bool {
        diagnosticsEnabled && !isAudioOnly && !isLiveStream
    }

    mutating func record(_ milestone: Milestone, at time: CFTimeInterval) {
        guard time >= loadSubmittedAt, time.isFinite, milestones[milestone] == nil else { return }
        milestones[milestone] = time
    }

    func fields(
        outcome: Outcome = .engineMarker,
        endedAt: CFTimeInterval,
        sawPlaybackRestart: Bool,
        failureType: String? = nil,
        recoveryAction: String? = nil
    ) -> [String: String] {
        var fields: [String: String] = [
            "attemptID": attemptID,
            "logicalSession": logicalSessionID,
            "generation": String(generation),
            "outcome": outcome.rawValue,
            "networkInput": "unknown",
            "decoded": "unknown",
            "presented": "unknown",
            "loadToEndMs": milliseconds(endedAt),
        ]
        if let prepareDrainMs, prepareDrainMs.isFinite {
            fields["drainMs"] = String(format: "%.1f", max(0, prepareDrainMs))
        }
        if let prepareInitMs, prepareInitMs.isFinite {
            fields["initMs"] = String(format: "%.1f", max(0, prepareInitMs))
        }
        if let prepareRelayPreflightMs, prepareRelayPreflightMs.isFinite {
            fields["relayPreflightMs"] = String(format: "%.1f", max(0, prepareRelayPreflightMs))
        }
        if let standbyAdopted {
            fields["standbyAdopted"] = standbyAdopted ? "1" : "0"
        }
        if let standbyTakeState {
            fields["standbyTakeState"] = standbyTakeState
        }
        if let standbyMissReason {
            fields["standbyMissReason"] = standbyMissReason
        }
        if outcome == .engineMarker {
            fields["loadToEngineMarkerMs"] = milliseconds(endedAt)
            fields["engineMarker"] = sawPlaybackRestart ? "playbackRestart" : "timePos"
        }
        if let audioReadyAt = milestones[.audioReady], audioReadyAt <= endedAt {
            fields["audioReady"] = milliseconds(audioReadyAt)
        } else {
            fields["audioReady"] = expectsExternalAudio ? "unknown" : "notApplicable"
        }
        for (milestone, time) in milestones where time <= endedAt {
            fields[milestone.rawValue] = milliseconds(time)
        }
        if let fileLoadedAt = milestones[.fileLoaded], fileLoadedAt <= endedAt {
            if let audioReadyAt = milestones[.audioReady], audioReadyAt <= endedAt, audioReadyAt >= fileLoadedAt {
                fields["fileLoadedToAudioReadyMs"] = String(format: "%.1f", (audioReadyAt - fileLoadedAt) * 1_000)
            }
            if let unpauseAt = milestones[.unpauseRequested], unpauseAt <= endedAt, unpauseAt >= fileLoadedAt {
                fields["fileLoadedToUnpauseMs"] = String(format: "%.1f", (unpauseAt - fileLoadedAt) * 1_000)
            }
        }
        if let audioReadyAt = milestones[.audioReady], let unpauseAt = milestones[.unpauseRequested],
           audioReadyAt <= endedAt, unpauseAt <= endedAt, unpauseAt >= audioReadyAt {
            fields["audioReadyToUnpauseMs"] = String(format: "%.1f", (unpauseAt - audioReadyAt) * 1_000)
        }
        if outcome == .engineMarker, let unpauseAt = milestones[.unpauseRequested],
           unpauseAt <= endedAt, endedAt >= unpauseAt {
            fields["unpauseToEngineMarkerMs"] = String(format: "%.1f", (endedAt - unpauseAt) * 1_000)
        }
        if let failureType, !failureType.isEmpty {
            fields["failureType"] = failureType
        }
        if let recoveryAction, !recoveryAction.isEmpty {
            fields["recoveryAction"] = recoveryAction
        }
        return fields
    }

    private func milliseconds(_ time: CFTimeInterval) -> String {
        String(format: "%.1f", max(0, (time - loadSubmittedAt) * 1_000))
    }
}

/// One selected, authoritative mobile manifest from the existing confirmed
/// navigation. No media is fetched here; prepare consumes it even on mismatch.
nonisolated struct MPVMobileVideoStartupAuthorizationSeed:Sendable {
    let bvid:String
    let cid:Int
    let tapID:UUID?
    var foregroundGrant: SharedForegroundStartupGrant? = nil
    let video:DASHStream
    let selectedURL:URL
    let dynamicRange:BiliVideoDynamicRange
    let accountScope:String
    let scope:PlaybackCDNRouteHealthScope
    let selection:SharedDeclaredPlaybackNetworkSelection
    let authorization:MPVVideoOpenRangeHandoff.Authorization
    let isSecurityOwnerCurrent:@Sendable ()->Bool

    func matchesChain(_ key:MPVChainFailedVideoURLMemory.Key?)->Bool {
        guard let key else{return false}
        return key==MPVChainFailedVideoURLMemory.Key.make(bvid:bvid,cid:cid,videoStream:video,
            accountScope:accountScope,networkGeneration:scope.networkGeneration)
    }
    func securityPermits(_ url:URL,chain:MPVChainFailedVideoURLMemory.Key?,now:Date=Date())->Bool {
        matchesChain(chain) && isSecurityOwnerCurrent() &&
            ([video.baseURL]+(video.backupURL ?? [])).contains(url.absoluteString) &&
            BiliDeclaredMediaPolicy.acceptsRelay(url) && !SharedDeclaredPlaybackNetworkSelection.isBiliMCDNURL(url) &&
            SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(url) &&
            PlayURLMediaExpiration.isReusable(expirationDate:authorization.reusableUntil,now:now) &&
            MPVVideoOpenRangeHandoff.signedURLHasReusableExpiry(url,now:now)
    }

    func matches(bvid:String,cid:Int,tapID:UUID?,video:DASHStream?,url:URL,
                 dynamicRange:BiliVideoDynamicRange,scope:PlaybackCDNRouteHealthScope)->Bool {
        self.bvid==bvid && self.cid==cid && cid>0 && ((tapID != nil && self.tapID==tapID) || foregroundGrant?.permits(bvid:bvid,cid:cid)==true) && self.video==video &&
            selectedURL.absoluteString==url.absoluteString && self.dynamicRange==dynamicRange &&
            self.scope==scope && !accountScope.isEmpty && selection.isAutomatic && selection.excludeBiliMCDN &&
            authorization.permits(url)
    }
}
/// 1-slot clean, URL-less / account-less standby `libmpv` handle pool.
/// Pre-warms `mpv_create` + static options + `mpv_initialize` off `@MainActor`
/// on its dedicated `MPVRuntimeBridge.queue`, and discards immediately on memory
/// warning, app backgrounding, config mismatch, or idle TTL expiration.
@MainActor final class MPVStandbyHandlePool {
    static let shared = MPVStandbyHandlePool()

    #if canImport(Libmpv)
        struct Environment {
            let drainCoordinator: MPVRuntimeDrainCoordinator
            let isRunningUnitTests: Bool
            let isAppActive: @MainActor () -> Bool
            let enginePreference: @MainActor () -> PlaybackEnginePreference
            let hasActivePlayer: @MainActor () -> Bool
            let currentConfig: @MainActor () -> MPVStandbyHandlePolicy.Config
            let now: @MainActor () -> CFTimeInterval
            let makeEntryHandle: @MainActor (MPVStandbyHandlePolicy.Config) -> (hostView: MPVMetalHostView?, bridge: any MPVStandbyBridgeHandle)
            let registerSystemObservers: Bool
            var homeScrollActivity: HomeScrollActivity? = nil

            static func production() -> Environment {
                Environment(
                    drainCoordinator: .shared,
                    isRunningUnitTests: ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil,
                    isAppActive: { UIApplication.shared.applicationState == .active },
                    enginePreference: { PlayerSettings.shared.playbackEnginePreference },
                    hasActivePlayer: { ActivePlaybackCoordinator.shared.currentActivePlayer() != nil },
                    currentConfig: { MPVStandbyHandlePool.currentConfig() },
                    now: { CACurrentMediaTime() },
                    makeEntryHandle: { config in
                        let hostView = MPVMetalHostView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
                        let bridge = MPVRuntimeBridge()
                        let layerBox = RetainedMPVLayerBox(hostView.metalLayer)
                        let widValue = Int64(Int(bitPattern: Unmanaged.passUnretained(hostView.metalLayer).toOpaque()))
                        bridge.prewarmStandbyHandle(
                            layerBox: layerBox,
                            widValue: widValue,
                            forceHardwareDecode: config.forceHardwareDecode,
                            displayFPSOverride: config.displayFPSOverride)
                        return (hostView, bridge)
                    },
                    registerSystemObservers: true, homeScrollActivity: .shared)
            }
        }

        private struct Entry {
            let hostView: MPVMetalHostView?
            let bridge: any MPVStandbyBridgeHandle
            let config: MPVStandbyHandlePolicy.Config
            let createdAt: CFTimeInterval
            let expirationTask: Task<Void, Never>
        }

        fileprivate struct TakeResult {
            let standby: (hostView: MPVMetalHostView, bridge: MPVRuntimeBridge)?
            let telemetry: MPVStandbyHandlePolicy.TakeTelemetry
        }

        private let environment: Environment
        private nonisolated let drainCoordinator: MPVRuntimeDrainCoordinator
        private nonisolated let drainObserverLock = OSAllocatedUnfairLock<UUID?>(initialState: nil)
        private var entry: Entry?
        private var postCloseWarmTask: Task<Void, Never>?
        private var postCloseIdleTask: Task<Void, Never>?
        private var isPostCloseWarmPending = false
        private var pendingStandbyShutdownCount = 0
        private var needsDeferredWarmRefill = false
        private var deferredWarmRefillReason: String?
        private var lastEmptyReason: String = "neverWarmed"
        private var observers: [NSObjectProtocol] = []

        var hasStandbyEntry: Bool { entry != nil }
        var pendingDeferredWarmRefill: Bool { needsDeferredWarmRefill }
        var currentPendingStandbyShutdownCount: Int { pendingStandbyShutdownCount }
        var currentLastEmptyReason: String { lastEmptyReason }

        init(environment: Environment = .production()) {
            self.environment = environment
            self.drainCoordinator = environment.drainCoordinator
            if environment.isRunningUnitTests {
                self.lastEmptyReason = "disabled"
            }
            if environment.registerSystemObservers {
                let center = NotificationCenter.default
                observers.append(
                    center.addObserver(
                        forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
                    ) { [weak self] _ in
                        MainActor.assumeIsolated { self?.invalidate(reason: "memoryWarning") }
                    })
                observers.append(
                    center.addObserver(
                        forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
                    ) { [weak self] _ in
                        MainActor.assumeIsolated { self?.invalidate(reason: "background") }
                    })
            }
            let observerToken = drainCoordinator.addAllDrainsCompletedObserver { [weak self] in
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        self?.handleDrainsOrStandbyShutdownsCompleted(trigger: "drainCompleted")
                    }
                }
            }
            drainObserverLock.withLock { $0 = observerToken }
        }

        deinit {
            if let token = drainObserverLock.withLock({ let value = $0; $0 = nil; return value }) {
                drainCoordinator.removeAllDrainsCompletedObserver(token)
            }
        }

        static func currentConfig() -> MPVStandbyHandlePolicy.Config {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let screen = scenes.first(where: { $0.activationState == .foregroundActive })?.screen
                ?? scenes.first?.screen
                ?? UIScreen.main
            return MPVStandbyHandlePolicy.Config(
                forceHardwareDecode: PlayerSettings.shared.forceHardwareDecodeEnabled,
                displayFPSOverride: MPVDisplaySyncPolicy.displayFPSOverride(
                    maximumFramesPerSecond: screen.maximumFramesPerSecond),
                prefersConservativePlayback: PlaybackEnvironment.current.shouldPreferConservativePlayback)
        }

        private func markDeferredRefill(reason: String) {
            needsDeferredWarmRefill = true
            deferredWarmRefillReason = reason
        }

        private func clearDeferredRefill() {
            needsDeferredWarmRefill = false
            deferredWarmRefillReason = nil
            isPostCloseWarmPending = false
            postCloseWarmTask?.cancel()
            postCloseWarmTask = nil
            postCloseIdleTask?.cancel()
            postCloseIdleTask = nil
        }

        func warmIfNeeded(
            enginePreference: PlaybackEnginePreference,
            hasActivePlayer: Bool = false
        ) {
            let isAppActive = environment.isAppActive()
            let activeDrainCount = drainCoordinator.activeDrainCount

            if environment.isRunningUnitTests {
                clearDeferredRefill()
                if entry == nil { lastEmptyReason = "disabled" }
                return
            }
            guard enginePreference == .mpv else {
                clearDeferredRefill()
                if entry == nil { lastEmptyReason = "disabled" }
                return
            }
            guard isAppActive else {
                clearDeferredRefill()
                if entry == nil { lastEmptyReason = "appInactive" }
                return
            }
            guard !hasActivePlayer else {
                clearDeferredRefill()
                if entry == nil { lastEmptyReason = "activePlayer" }
                return
            }
            // Do NOT cancel pending post-close/deferred refill before checking teardown gates;
            // instead mark deferred refill so drain/shutdown completion retries cleanly.
            if activeDrainCount > 0 {
                markDeferredRefill(reason: "activeDrain")
                if entry == nil { lastEmptyReason = "activeDrain" }
                return
            }
            if pendingStandbyShutdownCount > 0 {
                markDeferredRefill(reason: "pendingShutdown")
                if entry == nil { lastEmptyReason = "pendingShutdown" }
                return
            }
            guard MPVStandbyHandlePolicy.shouldWarm(
                isAppActive: isAppActive,
                enginePreference: enginePreference,
                isRunningUnitTests: environment.isRunningUnitTests,
                hasActivePlayer: hasActivePlayer,
                activeDrainCount: activeDrainCount,
                pendingStandbyShutdownCount: pendingStandbyShutdownCount)
            else { return }

            if entry == nil, isPostCloseWarmPending, let activity = environment.homeScrollActivity, activity.isScrolling {
                if postCloseIdleTask == nil {
                    postCloseIdleTask = Task { @MainActor [weak self] in
                        await activity.waitUntilIdle()
                        guard !Task.isCancelled, let self else { return }
                        self.postCloseIdleTask = nil
                        self.warmAfterClose()
                    }
                }
                return
            }

            clearDeferredRefill()

            let config = environment.currentConfig()
            let now = environment.now()
            if let existing = entry {
                let failureReason = MPVStandbyHandlePolicy.adoptionFailureReason(
                    entryConfig: existing.config,
                    requestedConfig: config,
                    createdAt: existing.createdAt,
                    now: now,
                    didFailInit: existing.bridge.didFailStandbyInit)
                if failureReason == nil {
                    return
                }
                // Discard expired/mismatched/failed standby cleanly and mark deferred refill
                // so a fresh handle warms as soon as teardown completes (`pendingStandbyShutdownCount -> 0`).
                let discardReason = failureReason ?? "discarded"
                lastEmptyReason = discardReason
                markDeferredRefill(reason: "discard:\(discardReason)")
                discardEntry()
                return
            }

            let created = environment.makeEntryHandle(config)
            let createdAt = now
            let expirationTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(nanoseconds: UInt64(MPVStandbyHandlePolicy.maxIdleLifetimeSeconds * 1_000_000_000))
                } catch {
                    return
                }
                guard let self, self.entry?.createdAt == createdAt else { return }
                self.invalidate(reason: "idleTimeout")
            }
            entry = Entry(
                hostView: created.hostView,
                bridge: created.bridge,
                config: config,
                createdAt: createdAt,
                expirationTask: expirationTask)
        }

        private func takeCore(
            config: MPVStandbyHandlePolicy.Config
        ) -> (hostView: MPVMetalHostView?, bridge: (any MPVStandbyBridgeHandle)?, telemetry: MPVStandbyHandlePolicy.TakeTelemetry) {
            // A new playback is taking either the standby slot or ownership of a cold start;
            // consume any pending deferred refill so we never warm concurrently with startup.
            clearDeferredRefill()

            guard let existing = entry else {
                if environment.isRunningUnitTests || lastEmptyReason == "disabled" {
                    return (nil, nil, .disabled)
                }
                return (nil, nil, .init(takeState: .miss, missReason: "empty:\(lastEmptyReason)"))
            }
            entry = nil
            existing.expirationTask.cancel()
            let now = environment.now()
            if let failureReason = MPVStandbyHandlePolicy.adoptionFailureReason(
                entryConfig: existing.config,
                requestedConfig: config,
                createdAt: existing.createdAt,
                now: now,
                didFailInit: existing.bridge.didFailStandbyInit)
            {
                lastEmptyReason = failureReason
                retireUnusedStandbyBridge(existing.bridge)
                return (nil, nil, .init(takeState: .miss, missReason: failureReason))
            }
            let bridgeState = existing.bridge.standbyInitState
            if bridgeState == .failed {
                lastEmptyReason = "initFailed"
                retireUnusedStandbyBridge(existing.bridge)
                return (nil, nil, .init(takeState: .miss, missReason: "initFailed"))
            }
            lastEmptyReason = "alreadyTaken"
            let takeState: MPVStandbyHandlePolicy.TakeState = (bridgeState == .ready) ? .ready : .pending
            return (existing.hostView, existing.bridge, .init(takeState: takeState, missReason: "none"))
        }

        fileprivate func takeIfMatching(
            config: MPVStandbyHandlePolicy.Config
        ) -> TakeResult {
            let taken = takeCore(config: config)
            if let hostView = taken.hostView, let realBridge = taken.bridge as? MPVRuntimeBridge {
                return TakeResult(standby: (hostView, realBridge), telemetry: taken.telemetry)
            }
            if let nonRealBridge = taken.bridge {
                // Defensive cleanup if an unexpected handle type ever entered production takeIfMatching.
                retireUnusedStandbyBridge(nonRealBridge)
                return TakeResult(standby: nil, telemetry: .init(takeState: .miss, missReason: "empty:unexpectedHandle"))
            }
            return TakeResult(standby: nil, telemetry: taken.telemetry)
        }

        func takeResultForTesting(
            config: MPVStandbyHandlePolicy.Config
        ) -> (adoptedHandle: (any MPVStandbyBridgeHandle)?, telemetry: MPVStandbyHandlePolicy.TakeTelemetry) {
            let taken = takeCore(config: config)
            return (taken.bridge, taken.telemetry)
        }

        func schedulePostCloseWarmIfEligible(
            delayNanoseconds: UInt64 = MPVStandbyHandlePolicy.postCloseWarmDelayNanoseconds
        ) {
            let isAppActive = environment.isAppActive()
            let enginePreference = environment.enginePreference()
            guard !environment.isRunningUnitTests, isAppActive, enginePreference == .mpv else {
                if entry == nil {
                    lastEmptyReason = (environment.isRunningUnitTests || enginePreference != .mpv) ? "disabled" : "appInactive"
                }
                return
            }
            if drainCoordinator.activeDrainCount > 0 {
                markDeferredRefill(reason: "postCloseActiveDrain")
                if entry == nil { lastEmptyReason = "activeDrain" }
            } else if pendingStandbyShutdownCount > 0 {
                markDeferredRefill(reason: "postClosePendingShutdown")
                if entry == nil { lastEmptyReason = "pendingShutdown" }
            }
            isPostCloseWarmPending = true
            postCloseIdleTask?.cancel()
            postCloseIdleTask = nil
            postCloseWarmTask?.cancel()
            postCloseWarmTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(nanoseconds: delayNanoseconds)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
                self.postCloseWarmTask = nil
                self.warmAfterClose()
            }
        }

        private func warmAfterClose() {
            warmIfNeeded(
                enginePreference: environment.enginePreference(),
                hasActivePlayer: environment.hasActivePlayer())
        }

        func invalidate(reason: String = "explicit") {
            clearDeferredRefill()
            lastEmptyReason = reason
            discardEntry()
        }

        private func discardEntry() {
            guard let existing = entry else { return }
            entry = nil
            existing.expirationTask.cancel()
            retireUnusedStandbyBridge(existing.bridge)
        }

        private func retireUnusedStandbyBridge(_ bridge: any MPVStandbyBridgeHandle) {
            pendingStandbyShutdownCount += 1
            let drainBarrierToken = drainCoordinator.beginDrain()
            let coordinator = drainCoordinator
            bridge.shutdownAsync { [weak self] in
                if let self {
                    self.pendingStandbyShutdownCount = max(0, self.pendingStandbyShutdownCount - 1)
                }
                coordinator.endDrain(drainBarrierToken)
                guard let self else { return }
                if self.pendingStandbyShutdownCount == 0 && coordinator.activeDrainCount == 0 {
                    self.handleDrainsOrStandbyShutdownsCompleted(trigger: "standbyShutdownCompleted")
                }
            }
        }

        private func handleDrainsOrStandbyShutdownsCompleted(trigger _: String) {
            guard needsDeferredWarmRefill else { return }
            guard drainCoordinator.activeDrainCount == 0, pendingStandbyShutdownCount == 0 else { return }
            let enginePreference = environment.enginePreference()
            let hasActivePlayer = environment.hasActivePlayer()
            let isAppActive = environment.isAppActive()
            guard MPVStandbyHandlePolicy.shouldWarm(
                isAppActive: isAppActive,
                enginePreference: enginePreference,
                isRunningUnitTests: environment.isRunningUnitTests,
                hasActivePlayer: hasActivePlayer,
                activeDrainCount: 0,
                pendingStandbyShutdownCount: 0)
            else {
                clearDeferredRefill()
                if entry == nil {
                    if environment.isRunningUnitTests || enginePreference != .mpv {
                        lastEmptyReason = "disabled"
                    } else if !isAppActive {
                        lastEmptyReason = "appInactive"
                    } else if hasActivePlayer {
                        lastEmptyReason = "activePlayer"
                    }
                }
                return
            }
            warmIfNeeded(enginePreference: enginePreference, hasActivePlayer: hasActivePlayer)
        }
    #else
        private init() {}
        func warmIfNeeded(enginePreference _: PlaybackEnginePreference, hasActivePlayer _: Bool = false) {}
        func schedulePostCloseWarmIfEligible(delayNanoseconds _: UInt64 = MPVStandbyHandlePolicy.postCloseWarmDelayNanoseconds) {}
        func invalidate(reason _: String = "explicit") {}
    #endif
}

@MainActor final class MPVPlayerRenderingEngine: PlayerRenderingEngine {
    private static let logger = Logger(subsystem: "cc.bili", category: "MPVPlayerRenderingEngine")
    nonisolated static let audioFilterOption = "scaletempo2=max-speed=4.0"
    nonisolated static let audioBufferOption = "0.2"
    nonisolated static let wirelessAudioBufferOption = "0.2"
    nonisolated static let initialTargetColorspaceHintOption = "yes"

    nonisolated static func canRunPausedFrameRedrawSeek(
        isMPVPaused: Bool,
        hasAcceptedLocalAudio: Bool,
        hasPendingExperimentalAudioAttach: Bool
    ) -> Bool {
        isMPVPaused && !hasAcceptedLocalAudio && !hasPendingExperimentalAudioAttach
    }

    nonisolated static func endFileReasonLabel(_ rawValue: UInt32) -> String {
        switch rawValue {
        case 0: return "eof"
        case 2: return "stop"
        case 3: return "quit"
        case 4: return "error"
        case 5: return "redirect"
        default: return "unknown"
        }
    }

    nonisolated static func audioBufferOption(for portTypes: [AVAudioSession.Port]) -> String {
        let usesWirelessOutput = portTypes.contains { port in
            switch port {
            case .airPlay, .bluetoothA2DP, .bluetoothLE, .bluetoothHFP, .carAudio:
                return true
            default:
                return false
            }
        }
        return usesWirelessOutput ? wirelessAudioBufferOption : audioBufferOption
    }

    nonisolated static func resolvedAudioBufferOption() -> String {
        audioBufferOption(for: AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType))
    }

    nonisolated static func requiresAudioTimeStretchFilter(for rate: Double) -> Bool {
        rate.isFinite && abs(rate - 1.0) >= 0.001
    }

    nonisolated static func audioFilterValue(for rate: Double) -> String {
        requiresAudioTimeStretchFilter(for: rate) ? audioFilterOption : ""
    }

    private let audioSession: PlaybackAudioSession
    private(set) var hostView: MPVMetalHostView
    private weak var surfaceView: UIView?
    private weak var viewModel: PlayerStateViewModel?
    private nonisolated(unsafe) var lifecycleObservers: [NSObjectProtocol] = []
    private nonisolated(unsafe) var audioRouteObserver: NSObjectProtocol?

    #if canImport(Libmpv)
        private nonisolated(unsafe) var runtime: MPVRuntimeBridge?
    #endif
    private nonisolated(unsafe) var videoRangeRelay: MPVStableVideoRangeRelay?
    private var failedVideoChainKey: MPVChainFailedVideoURLMemory.Key?
    private var failedVideoChainContextToken = ""
    private(set) var confirmedFailedDirectVideoURLs: Set<URL> = []
    private var attemptedDirectVideoURL: URL?
    var currentStartConfirmedFailedVideoURLs: Set<URL> { confirmedFailedDirectVideoURLs }

    private var source: PlayerStreamSource?
    private var playbackGeneration = 0
    private var resumeFrameObservation: (generation:Int, token:StartupResumeMeasurement)?
    private var tapAttempt:UUID?
    private nonisolated(unsafe) var tapPresentationGate: MPVStartupTapPresentationGate?
    private nonisolated(unsafe) var tapPresentationLayer: MPVMetalLayer?
    private var tapQualification=StartupDrawableQualification()
    private var tapPositionFence=StartupTapPositionFence()
    private var tapLastNativeObservationAt: CFTimeInterval?
    private var tapLastGate="awaitingPositionCache"
    private var tapVideoReconfigured=false
    private var tapDrawableArmed=false
    private var startupMilestones: MPVStartupMilestones?
    private var pendingStandbyTakeTelemetry: MPVStandbyHandlePolicy.TakeTelemetry = .disabled
    private var firstReferenceAudioSurfaceReadyAt: CFTimeInterval?
    private var observedRouteGeneration: Int?
    private var observedVideoURLHost: String?
    private var observedAudioURLHost: String?
    private var audioReadyTelemetryGeneration: Int?
    private var audioReadyTelemetryAt: CFTimeInterval?
    private var audioSessionActivationGeneration = 0
    private var isAwaitingAudioSessionActivation = false
    private var isBlockedByAudioSessionActivation = false

    private var isStopped = true
    private var hasLoadedOrLoadingMedia = false
    private var hasFileLoaded = false
    private var isWaitingForExternalAudio = false
    private var isWaitingForInitialExternalAudioOpen = false
    private var externalAudioWaitDeadline: CFTimeInterval?
    private var activeBackupProbeLease: MPVAudioStartupPrecheck.BackupProbeLease?

    private func disposeActiveBackupProbeLease() {
        activeBackupProbeLease?.dispose()
        activeBackupProbeLease = nil
    }
    private var hasObservedPlaybackRestart = false
    private var didReportFirstFrame = false
    private var hasFailedCurrentMedia = false
    private var lastErrorMessage: String?
    private var lastPlaybackFailureReason: HLSBridgeFailureReason?

    private var wantsPlayback = false
    private var immediateUnpauseInFlight: (generation: Int, dispatchedAt: CFTimeInterval)?
    private var isMPVPaused = true
    private var isPausedForCache = false
    private var isCoreIdle = true
    private var isEOFReached = false
    private var lastPlaybackState: PlayerEnginePlaybackState = .idle

    private var cachedCurrentTime: TimeInterval?
    private var cachedRenderedVideoTime: TimeInterval?
    private var cachedDuration: TimeInterval?
    private var cachedDemuxerCacheEndTime: TimeInterval?
    private var cachedDemuxerCacheDuration: Double?
    private var cachedDemuxerSeekableRanges: [PlayerBufferedRange]?
    private var cachedVideoWidth = 0
    private var cachedVideoHeight = 0
    private var cachedHwdecCurrent: String?
    private var lastAudioRouteSignature: String?
    private var declaredAutoVideoPlan: MPVDeclaredAutoRoutePlan?
    private var referenceDASHPlan:MacDeclaredPlaybackPlan?
    private var referenceDASHCurrent:(()->Bool)?
    private var queuedReferenceNativePermit:SharedReferenceNativeQueuePermit?
    private var overlappedAudioDeliveryTask: Task<Void, Never>?
    private var referencePlaybackContext:ReferencePlaybackContext?
    private var referenceBackendRequired=false
    private(set) var referenceRetainedAudioToken:UUID?
    private var referenceSubmittedVideoPath:URL?
    var referenceNativeAttempt:MPVDirectVideoOpenReceipt.Attempt {.mobile(playbackGeneration)}
    var referenceSubmittedDeclaredVideoURL:URL? {
        guard let path=referenceSubmittedVideoPath else{return nil}
        if let relay=videoRangeRelay {return relay.pinnedDeclaredVideoURL(for:path)}
        return attemptedDirectVideoURL==path ? path:nil
    }
    private func retireReferenceRetainedAudio() {
        guard referenceBackendRequired || referenceRetainedAudioToken != nil else{return}
        referenceRetainedAudioToken=nil
        #if canImport(Libmpv)
        runtime?.retireReferenceRetainedAudio(generation:playbackGeneration)
        #endif
    }
    func reattachReferenceRetainedAudio(token:UUID,plan:MacDeclaredPlaybackPlan,ordered:[URL],
        receipt:SharedAudioAttemptReceipt,lease:MPVAudioStartupPrecheck.BackupProbeLease?,
        ownerCurrent:@escaping @Sendable ()->Bool) async ->Bool {
        #if canImport(Libmpv)
        guard !Task.isCancelled,referenceRetainedAudioToken==token,let context=referencePlaybackContext,
              context.isCurrentScope(),ownerCurrent(),let runtime,let oldSource=source,
              let manifest=plan.manualManifest,manifest.bvid==oldSource.metricsID,
              plan.scope.isCurrent(),receipt.matchesDeclaredStream(plan.variant.audioStream),
              let video=plan.variant.videoURL,let audio=plan.variant.audioURL else{lease?.dispose();return false}
        let generation=playbackGeneration,seek=currentSeekFenceGeneration
        let oldError=lastErrorMessage,oldReason=lastPlaybackFailureReason
        let oldFailed=hasFailedCurrentMedia
        referenceRetainedAudioToken=nil
        // Install the selected exact descriptor before queue readiness may
        // return. This does not create a new media request or change the video.
        source=PlayerStreamSource(metricsID:oldSource.metricsID,videoURL:video,audioURL:audio,
            videoStream:plan.variant.videoStream,audioStream:plan.variant.audioStream,alternateVideoRenditions:[],
            referer:oldSource.referer,httpHeaders:oldSource.httpHeaders,title:oldSource.title,durationHint:oldSource.durationHint,
            isLiveStream:false,isLiveHLS:false,liveHLSFormat:nil,resumeTime:oldSource.resumeTime,
            dynamicRange:plan.variant.dynamicRange,cdnPreference:plan.networkSelection.preference,
            requestedCDNPreference:plan.networkSelection.preference,playbackContentMode:oldSource.playbackContentMode,
            advertisedAudio:manifest.data.dash?.audio ?? [],prefersBackupAudioURL:manifest.backup)
        let oldReceiptContext=audioReceiptContext
        audioReceiptContext=(generation,plan.scope,liveAudioProbeContextTokenProvider?() ?? "",.init(generation:generation,seekEpoch:seek))
        hasFailedCurrentMedia=false;lastErrorMessage=nil;lastPlaybackFailureReason=nil
        isWaitingForExternalAudio=true;isWaitingForInitialExternalAudioOpen=false;externalAudioWaitDeadline=nil
        activeBackupProbeLease=lease
        syncImmediateUnpauseAllowed()
        let accepted:Bool=await withCheckedContinuation { continuation in
            runtime.reattachReferenceRetainedAudio(token:token,generation:generation,plan:plan,ordered:ordered,
                receipt:receipt,lease:lease,ownerCurrent:ownerCurrent,completion:{continuation.resume(returning:$0)})
        }
        guard isCurrentGeneration(generation),currentSeekFenceGeneration==seek,self.runtime===runtime else{return false}
        if !accepted {
            source=oldSource;audioReceiptContext=oldReceiptContext;hasFailedCurrentMedia=oldFailed
            lastErrorMessage=oldError;lastPlaybackFailureReason=oldReason;isWaitingForExternalAudio=false
            activeBackupProbeLease=nil;syncImmediateUnpauseAllowed()
        }
        return accepted
        #else
        lease?.dispose();return false
        #endif
    }
    func configureReferenceDASHPlan(_ plan:MacDeclaredPlaybackPlan?,isCurrent:(()->Bool)?=nil) {
        referenceDASHPlan=plan;referenceDASHCurrent=isCurrent
        referenceBackendRequired=true
    }
    func configureReferencePlaybackContext(_ context:ReferencePlaybackContext,ownerCurrent:@escaping @MainActor ()->Bool) {
        referencePlaybackContext=context
        configureReferenceDASHPlan(context.currentPlan,isCurrent:{context.isCurrentScope() && ownerCurrent()})
    }
    func requireReferenceBackend(){referenceBackendRequired=true}

    private var videoStartupAuthorizationSeed:MPVMobileVideoStartupAuthorizationSeed?
    private var activeForegroundStartupGrant: SharedForegroundStartupGrant?
    private var referenceAudioAdmission:(generation:Int,token:MacReadyAudioHandoffPolicy.PendingForegroundAdmission)?
    private struct PendingReferenceAudioConfirmation {
        let generation: Int
        weak var context: ReferencePlaybackContext?
        let plan: MacDeclaredPlaybackPlan
        let readyTransportAuthorized: Bool
    }
    private var pendingReferenceAudioConfirmation: PendingReferenceAudioConfirmation?
    // The common READY claim is one-shot. This revocable witness belongs to
    // the actual initial mobile native generation, not a speculative receipt.
    private var referenceReadyTransportAuthority:SharedReferenceOwnerAuthority?
    private func retireReferenceReadyTransportAuthority(){
        referenceReadyTransportAuthority?.retire();referenceReadyTransportAuthority=nil
    }
    private func retireReferenceAudioAdmission(){
        pendingReferenceAudioConfirmation = nil
        referenceAudioAdmission?.token.retire()
        referenceAudioAdmission = nil
    }
    nonisolated enum ReferenceAudioLoadMediaDisposition: Equatable {
        case confirmNow
        case deferUntilSurfaceReady
        case retire
    }
    nonisolated static func effectiveInitialStartTime(
        resumeTime: TimeInterval,
        benchStartSeconds: TimeInterval?
    ) -> TimeInterval {
        if let benchStartSeconds, benchStartSeconds.isFinite, benchStartSeconds > 0 {
            return benchStartSeconds
        }
        return resumeTime.isFinite ? resumeTime : 0
    }
    nonisolated static func shouldIgnoreInitialResumeSeekEvent(
        resumeTime: TimeInterval,
        seekGeneration: UInt64,
        requestedSeekTarget: Double?
    ) -> Bool {
        resumeTime.isFinite && resumeTime > 0.1 && seekGeneration == 0 && requestedSeekTarget == nil
    }
    nonisolated static func referenceAudioLoadMediaDisposition(
        resumeTime: TimeInterval,
        allowsResumeAudio: Bool,
        videoAllowed: Bool,
        ownerEligible: Bool,
        surfaceReady: Bool
    ) -> ReferenceAudioLoadMediaDisposition {
        guard ownerEligible, videoAllowed, (resumeTime <= 0.25 || allowsResumeAudio) else {
            return .retire
        }
        return surfaceReady ? .confirmNow : .deferUntilSurfaceReady
    }
    private func referenceAudioSurfaceIsReady()->Bool {
        guard let window=hostView.window,let surface=surfaceView,hostView.superview===surface else{return false}
        var visible=true,node:UIView?=hostView
        while let view=node {if view.isHidden || view.alpha<=0.01{visible=false;break};node=view.superview}
        let ready = MacReadyAudioHandoffPolicy.permitsOpenForegroundReservation(
            surface:MPVSurfaceResizePolicy.isValidDrawableSize(hostView.currentDrawablePixelSize) ? .ready:.invalidGeometry,
            appActive:UIApplication.shared.applicationState == .active,keyWindow:window.isKeyWindow,
            windowVisible:!window.isHidden && window.alpha>0.01 && window.windowScene?.activationState == .foregroundActive,
            viewVisible:visible,retirementObserved:referenceAudioAdmission != nil)
        if ready, firstReferenceAudioSurfaceReadyAt == nil {
            let readyAt = CACurrentMediaTime()
            firstReferenceAudioSurfaceReadyAt = readyAt
            if let observation = resumeFrameObservation, observation.generation == playbackGeneration,
               StartupTapMeasurementLedger.shared.active(observation.token.tap, attempt: observation.token.attempt)
            {
                StartupTapMeasurementLedger.shared.evidence(observation.token.tap, values: [
                    "surfaceReadyMs": StartupTapMeasurementLedger.formatTraceOffset(readyAt, since: observation.token.tap.at),
                ])
            } else if let intent = source?.startupTapIntent, let attempt = tapAttempt,
               StartupTapMeasurementLedger.shared.active(intent, attempt: attempt)
            {
                StartupTapMeasurementLedger.shared.evidence(intent, values: [
                    "surfaceReadyMs": StartupTapMeasurementLedger.formatTraceOffset(readyAt, since: intent.at),
                ])
            }
        }
        return ready
    }
    private func referenceAudioOwnerIsEligible(
        generation: Int,
        context: ReferencePlaybackContext?,
        plan: MacDeclaredPlaybackPlan,
        readyTransportAuthorized: Bool = false
    ) -> Bool {
        guard let admission = referenceAudioAdmission, admission.generation == generation else { return false }
        let current = context.map { context in
            context.isCurrentScope() && (context.receipt.referenceTransportOptimizationAuthorized || context.receipt.referenceColdStartupAuthorized || readyTransportAuthorized) &&
                context.receipt.referenceStartupOwnerID == context.receipt.id && CACurrentMediaTime() - context.receipt.confirmedAt <= 30 &&
                context.canAdoptRecoveredPlan(plan) && MacEarlyAudioRefreshOwnership.matchesPlanIdentity(context.currentPlan, plan, compatibility: plan.usesAudioCompatibilityFallback) &&
                viewModel.map { context.owns(ownerID: $0.referencePlaybackOwnerID) && ActivePlaybackCoordinator.shared.isActive($0) &&
                    $0.wantsAutoplay && !$0.isStandbyPrewarm && !$0.isPictureInPictureActive } == true
        } == true
        return current && isCurrentGeneration(generation) && UIApplication.shared.applicationState == .active
    }
    private func confirmReferenceAudioPresentation(generation:Int,context:ReferencePlaybackContext?,plan:MacDeclaredPlaybackPlan,
        readyTransportAuthorized:Bool=false)->Bool {
        guard let admission=referenceAudioAdmission,admission.generation==generation else{return false}
        let ownerEligible = referenceAudioOwnerIsEligible(
            generation: generation,
            context: context,
            plan: plan,
            readyTransportAuthorized: readyTransportAuthorized)
        return admission.token.confirmPresentation(eligible: ownerEligible && referenceAudioSurfaceIsReady())
    }
    private func confirmPendingReferenceAudioPresentationIfSurfaceReady() {
        guard let pending = pendingReferenceAudioConfirmation,
              let admission = referenceAudioAdmission,
              admission.generation == pending.generation,
              admission.token.isCurrent,
              !admission.token.permitsConsumption
        else { return }
        guard referenceAudioOwnerIsEligible(
            generation: pending.generation,
            context: pending.context,
            plan: pending.plan,
            readyTransportAuthorized: pending.readyTransportAuthorized)
        else {
            retireReferenceAudioAdmission()
            return
        }
        guard referenceAudioSurfaceIsReady() else { return }
        if !confirmReferenceAudioPresentation(
            generation: pending.generation,
            context: pending.context,
            plan: pending.plan,
            readyTransportAuthorized: pending.readyTransportAuthorized)
        {
            retireReferenceAudioAdmission()
        } else {
            pendingReferenceAudioConfirmation = nil
        }
    }
    private func authorizeOrDeferReferenceAudioPublication(
        generation: Int,
        context: ReferencePlaybackContext?,
        plan: MacDeclaredPlaybackPlan,
        readyTransportAuthorized: Bool,
        auth: SharedForegroundAudioAuthorization
    ) -> Bool {
        guard referenceAudioOwnerIsEligible(
            generation: generation,
            context: context,
            plan: plan,
            readyTransportAuthorized: readyTransportAuthorized)
        else {
            return false
        }
        if referenceAudioSurfaceIsReady() {
            guard confirmReferenceAudioPresentation(
                generation: generation,
                context: context,
                plan: plan,
                readyTransportAuthorized: readyTransportAuthorized)
            else { return false }
            pendingReferenceAudioConfirmation = nil
            return auth.permitsLocalStartup()
        }
        guard let admission = referenceAudioAdmission,
              admission.generation == generation,
              admission.token.isCurrent
        else { return false }
        pendingReferenceAudioConfirmation = PendingReferenceAudioConfirmation(
            generation: generation,
            context: context,
            plan: plan,
            readyTransportAuthorized: readyTransportAuthorized)
        return true
    }
    private func retireForegroundStartupGrant() {
        retireReferenceReadyTransportAuthority()
        retireReferenceAudioAdmission()
        videoStartupAuthorizationSeed?.foregroundGrant?.retire()
        videoStartupAuthorizationSeed = nil
        activeForegroundStartupGrant?.retire()
        activeForegroundStartupGrant = nil
    }
    func configureVideoStartupAuthorization(_ seed:MPVMobileVideoStartupAuthorizationSeed?){
        retireForegroundStartupGrant()
        videoStartupAuthorizationSeed=seed
    }
    private var redirectTrapCleanAlternativeProvider: (() -> PlayVariant?)?
    func configureRedirectTrapCleanAlternative(_ provider: @escaping () -> PlayVariant?) {
        redirectTrapCleanAlternativeProvider = provider
    }
    private var liveFailedAudioProbeHostsProvider: (() -> Set<String>)?
    private var liveAudioProbeContextTokenProvider: (() -> String)?

    private var audioReceiptContext:(generation:Int,scope:PlaybackCDNRouteHealthScope,token:String,seekFence:SharedAudioReceiptEpochFence)?
    private var oneFreshAudioRecheck: (previous:DASHStream,scope:PlaybackCDNRouteHealthScope,context:String,excluded:Set<URL>)?
    func configureOneFreshAudioRecheck(previous:DASHStream?,scope:PlaybackCDNRouteHealthScope,excluded:Set<URL>=[]) {
        oneFreshAudioRecheck=previous.map{($0,scope,liveAudioProbeContextTokenProvider?() ?? "",excluded)}
    }

    func configureLiveAudioProbeScope(
        failedHostsProvider: @escaping () -> Set<String>,
        contextTokenProvider: @escaping () -> String
    ) {
        self.liveFailedAudioProbeHostsProvider = failedHostsProvider
        self.liveAudioProbeContextTokenProvider = contextTokenProvider
    }
    private var stallSummaryTracker = MPVStallSummaryTracker()
    private var anomalyTelemetryWindow = MPVBoundedTelemetryWindow()
    private var anomalyTelemetryTask: Task<Void, Never>?
    private struct PresentationWindowState: Sendable {
        var tracker = MPVPresentationWindowTracker()
        var ownerContext: MPVPresentationWindowOwnerContext?

        mutating func begin(
            trigger: MPVPresentationWindowTracker.WindowTrigger,
            fence: MPVPresentationFence,
            ownerContext: MPVPresentationWindowOwnerContext,
            at now: Double,
            activity: MPVPresentationActivityState
        ) {
            self.ownerContext = ownerContext
            tracker.beginWindow(trigger: trigger, fence: fence, at: now, activity: activity)
        }

        mutating func finish(
            at now: Double
        ) -> (summary: MPVPresentationWindowSummary, ownerContext: MPVPresentationWindowOwnerContext?)? {
            let context = ownerContext
            ownerContext = nil
            guard let summary = tracker.finish(at: now) else { return nil }
            return (summary, context)
        }

        mutating func cancel() {
            ownerContext = nil
            tracker.cancel()
        }
    }

    private let presentationWindowLock = OSAllocatedUnfairLock<PresentationWindowState>(
        initialState: PresentationWindowState())
    private var presentationWindowTask: Task<Void, Never>?
    private var presentationWindowToken: UInt64 = 0
    private var activePresentationWindowToken: UInt64?
    private var pendingPresentationWindowTrigger: MPVPresentationWindowTracker.WindowTrigger?
    private var currentSeekFenceGeneration: UInt64 = 0

    private var currentRate: Double = 1.0
    private var targetVolume: Float = 1.0
    private var targetMuted = false
    private var isTemporaryAudioSuppressed = false
    private var isStandbyPrewarmMode = false
    private var videoGravity: AVLayerVideoGravity = .resizeAspect
    private var isBackgroundPlaybackEnabled = false
    private(set) var isVideoSurfaceSuspendedForBackgroundPlayback = false
    private var lastReconfiguredDrawableSize: CGSize = .zero
    private var usesAlternateResizeCrop = false
    private var pendingSurfaceResizeReconfig = false

    private var liveScrubGeneration = 0
    private var isLiveScrubInFlight = false
    private var pendingLiveScrubTarget: TimeInterval?

    #if DEBUG
        var debugSimulatedClosedVideoRangeRelay = false
    #endif

    // MARK: - PlayerRenderingEngine Properties

    var hasMedia: Bool { !isStopped && hasLoadedOrLoadingMedia }
    var hasClosedLocalVideoRangeRelayWithoutFailure: Bool {
        guard !isStopped, !hasFailedCurrentMedia, lastPlaybackFailureReason == nil else { return false }
        #if DEBUG
            if debugSimulatedClosedVideoRangeRelay { return true }
        #endif
        return videoRangeRelay?.isClosed == true
    }
    var needsMediaRecovery: Bool {
        guard !isStopped else { return false }
        #if DEBUG
            if debugSimulatedClosedVideoRangeRelay { return true }
        #endif
        return hasFailedCurrentMedia || videoRangeRelay?.isClosed == true
    }
    var canRetainPausedMediaAcrossAppBackground: Bool { true }
    var playbackErrorMessage: String? { lastErrorMessage }
    var lastFailureReason: HLSBridgeFailureReason? { lastPlaybackFailureReason }
    var supportsPictureInPicture: Bool { false }
    var canHandOffToSystemPictureInPicture: Bool { false }
    var isPictureInPictureActive: Bool { false }
    var usesNativePlaybackControls: Bool { false }
    var prefersLocalHLSWarmup: Bool { false }
    var danmakuSyncPlayer: AVPlayer? { nil }
    var volume: Float { targetVolume }
    var isMuted: Bool { targetMuted }
    var isExternalPlaybackActive: Bool { false }

    var onPlaybackStateChange: (@MainActor (PlayerEnginePlaybackState) -> Void)?
    var onPlaybackIntentChange: (@MainActor (Bool) -> Void)?
    var onLoadingProgressChange: (@MainActor (Double) -> Void)?
    var onFirstFrame: (@MainActor (TimeInterval) -> Void)?
    var onExternalPlaybackActiveChange: (@MainActor (Bool) -> Void)?
    var onAcceptedLocalAudioSeekRetired: (@MainActor (TimeInterval, Bool) -> Bool)?

    #if DEBUG
        var debugPlayerIdentity: ObjectIdentifier? { ObjectIdentifier(self) }
        var debugPlayerItemIdentity: ObjectIdentifier? { nil }
        func debugBeginRecoveryTrace(type _: String, at _: Double, fields _: [String: String]) {}
        func debugRecoveryEvent(_: String, fields _: [String: String]) {}

        private(set) var lastEmittedPresentationWindowSummary: MPVPresentationWindowSummary?
        private(set) var lastEmittedPresentationWindowOwner: MPVPresentationWindowOwnerContext?
        var debugPresentationWindowSummarySink: (@MainActor (MPVPresentationWindowSummary) -> Void)?
        var debugPresentationWindowEmissionSink: (@MainActor (MPVPresentationWindowSummary, MPVPresentationWindowOwnerContext?) -> Void)?
        var debugAcceptsPositionEventForTests = false

        func debugConfigurePresentationPlaybackState(
            source: PlayerStreamSource? = nil,
            isStopped: Bool = false,
            hasFileLoaded: Bool = true,
            wantsPlayback: Bool = true,
            isMPVPaused: Bool = false,
            isPausedForCache: Bool = false,
            isCoreIdle: Bool = false,
            isEOFReached: Bool = false,
            didReportFirstFrame: Bool = true
        ) {
            if let source { self.source = source }
            self.isStopped = isStopped
            self.hasLoadedOrLoadingMedia = !isStopped
            self.hasFileLoaded = hasFileLoaded
            self.wantsPlayback = wantsPlayback
            self.isMPVPaused = isMPVPaused
            self.isPausedForCache = isPausedForCache
            self.isCoreIdle = isCoreIdle
            self.isEOFReached = isEOFReached
            self.didReportFirstFrame = didReportFirstFrame
        }

        func debugTriggerStartMPVPlaybackNow() {
            startMPVPlaybackNow()
        }

        func debugTriggerRuntimeEvents(_ events: [MPVRuntimeEventForDebug], generation: Int? = nil) {
            let resolvedGeneration = generation ?? playbackGeneration
            handleRuntimeEventBatch(
                generation: resolvedGeneration,
                events: events.map(\.runtimeEvent))
        }

        enum MPVRuntimeEventForDebug {
            case fileLoaded
            case playbackRestart(UInt64)
            case endFileEOF
            case endFileUnexpected(reasonCode: UInt32, errorCode: Int32)
            case pause(Bool)
            case pausedForCache(Bool)
            case eofReached(Bool)
            case coreIdle(Bool)
            case timePos(TimeInterval, UInt64)
            case acceptedLocalAudioSeekRetired(target: TimeInterval, rawURL: String, isRefreshPausedFrame: Bool)

            fileprivate var runtimeEvent: MPVRuntimeEvent {
                switch self {
                case .fileLoaded: .fileLoaded
                case let .playbackRestart(epoch): .playbackRestart(epoch)
                case .endFileEOF: .endFileEOF
                case let .endFileUnexpected(reasonCode, errorCode): .endFileUnexpected(reasonCode: reasonCode, errorCode: errorCode)
                case let .pause(paused): .pause(paused)
                case let .pausedForCache(buffering): .pausedForCache(buffering)
                case let .eofReached(reached): .eofReached(reached)
                case let .coreIdle(idle): .coreIdle(idle)
                case let .timePos(seconds, epoch): .timePos(seconds, epoch)
                case let .acceptedLocalAudioSeekRetired(target, rawURL, isRefreshPausedFrame):
                    .acceptedLocalAudioSeekRetired(target: target, rawURL: rawURL, isRefreshPausedFrame: isRefreshPausedFrame)
                }
            }
        }

        func debugSimulateAppBackgroundVideoSuspend() {
            handleAppDidEnterBackground()
        }

        func debugSimulateAppForegroundBecomeActive() {
            handleAppDidBecomeActive()
        }

        #if canImport(Libmpv)
            func debugPrepareExternalAudioWait(wantsPlayback: Bool, hasFileLoaded: Bool = true) {
                isStopped = false
                hasLoadedOrLoadingMedia = true
                self.hasFileLoaded = hasFileLoaded
                hasFailedCurrentMedia = false
                isWaitingForExternalAudio = true
                isMPVPaused = true
                isPausedForCache = false
                isCoreIdle = false
                self.wantsPlayback = wantsPlayback
                isAwaitingAudioSessionActivation = false
                lastPlaybackState = wantsPlayback ? .buffering : .paused
            }
        #endif
    #endif

    var isCurrentVideoSurfaceHealthyForDisplay: Bool {
        guard !isStopped, !isVideoSurfaceSuspendedForBackgroundPlayback else { return false }
        if let surfaceView {
            return hostView.superview === surfaceView
        }
        return true
    }

    var startupWaitState: PlayerStartupWaitState {
        guard !isStopped, !hasFailedCurrentMedia else { return .none }
        if !hasFileLoaded {
            return PlayerStartupWaitState(reason: .preFileLoad, deadlineAt: nil)
        }
        if isWaitingForExternalAudio {
            if isWaitingForInitialExternalAudioOpen {
                return PlayerStartupWaitState(reason: .initialExternalAudioOpen, deadlineAt: nil)
            }
            return PlayerStartupWaitState(reason: .externalAudio, deadlineAt: externalAudioWaitDeadline)
        }
        if isPausedForCache {
            return PlayerStartupWaitState(reason: .pausedForCache, deadlineAt: nil)
        }
        return .none
    }

    func cancelPendingStartupRecovery() {
        overlappedAudioDeliveryTask?.cancel(); overlappedAudioDeliveryTask = nil
        guard !isStopped else { return }
        cancelPresentationWindow()
        playbackGeneration &+= 1
        wantsPlayback = false
        hasFailedCurrentMedia = true
        isWaitingForExternalAudio = false
        isWaitingForInitialExternalAudioOpen = false
        externalAudioWaitDeadline = nil
        disposeActiveBackupProbeLease()
        isMPVPaused = true
        invalidateAudioSessionActivation()
        emitAndClearStartupMilestones(
            outcome: .cancelled,
            at: CACurrentMediaTime(),
            sawPlaybackRestart: hasObservedPlaybackRestart,
            failureType: "vmCancelled",
            recoveryAction: "none")
        #if canImport(Libmpv)
            runtime?.cancelPendingAudioRecovery()
        #endif
        deactivateAudioSessionIfPossible(immediate: true)
    }

    var presentationSize: CGSize {
        if cachedVideoWidth > 0, cachedVideoHeight > 0 {
            return CGSize(width: cachedVideoWidth, height: cachedVideoHeight)
        }
        if let width = source?.videoStream?.width, let height = source?.videoStream?.height,
           width > 0, height > 0
        {
            return CGSize(width: width, height: height)
        }
        return .zero
    }

    var diagnostics: PlayerEngineDiagnostics {
        Self.makeDiagnostics(
            source: source,
            hwdecCurrent: cachedHwdecCurrent,
            forceHardwareDecode: PlayerSettings.shared.forceHardwareDecodeEnabled,
            cellularState: CellularBiliTrafficCompatibility.currentState,
            environmentSummary: PlaybackEnvironment.current.diagnosticSummary,
            observedVideoURLHost: observedRouteGeneration == playbackGeneration
                ? (videoRangeRelay != nil ? videoRangeRelay?.currentVerifiedTransferHost : observedVideoURLHost) : nil,
            observedAudioURLHost: observedRouteGeneration == playbackGeneration ? observedAudioURLHost : nil)
    }

    // MARK: - Lifecycle

    init(
        audioSession: PlaybackAudioSession = .shared,
        declaredAutoVideoPlan: MPVDeclaredAutoRoutePlan? = nil
    ) {
        self.audioSession = audioSession
        self.declaredAutoVideoPlan = declaredAutoVideoPlan
        #if canImport(Libmpv)
            let standbyTake = MPVStandbyHandlePool.shared.takeIfMatching(config: MPVStandbyHandlePool.currentConfig())
            self.pendingStandbyTakeTelemetry = standbyTake.telemetry
            if let standby = standbyTake.standby {
                self.hostView = standby.hostView
                self.runtime = standby.bridge
                self.hostView.onDrawableSizeChanged = { [weak self] size in
                    self?.handleMetalDrawableSizeChanged(size)
                }
                self.hostView.onWindowChanged = { [weak self] in
                    self?.confirmPendingReferenceAudioPresentationIfSurfaceReady()
                }
                standby.bridge.bindEventHandler { [weak self] generation, events in
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated {
                            self?.handleRuntimeEventBatch(generation: generation, events: events)
                        }
                    }
                }
                installAudioRouteObserverIfNeeded()
                registerAppLifecycleObserversIfNeeded()
                return
            }
        #endif
        // Non-1x1 initial frame ensures MoltenVK has a valid initial geometry if prepared before attachSurface.
        self.hostView = MPVMetalHostView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        self.hostView.onDrawableSizeChanged = { [weak self] size in
            self?.handleMetalDrawableSizeChanged(size)
        }
        self.hostView.onWindowChanged = { [weak self] in
            self?.confirmPendingReferenceAudioPresentationIfSurfaceReady()
        }
        registerAppLifecycleObserversIfNeeded()
    }

    func configureDeclaredAutoVideoPlan(_ plan: MPVDeclaredAutoRoutePlan?) {
        declaredAutoVideoPlan = plan
    }

    func configureFailedVideoAttemptChain(
        key: MPVChainFailedVideoURLMemory.Key?,
        seededFailedURLs: Set<URL>
    ) {
        guard let key else {
            failedVideoChainKey = nil
            failedVideoChainContextToken = ""
            confirmedFailedDirectVideoURLs.removeAll(keepingCapacity: false)
            return
        }
        let token = liveAudioProbeContextTokenProvider?() ?? ""
        if failedVideoChainKey == key && failedVideoChainContextToken == token {
            confirmedFailedDirectVideoURLs.formUnion(seededFailedURLs)
        } else {
            failedVideoChainKey = key
            failedVideoChainContextToken = token
            confirmedFailedDirectVideoURLs = seededFailedURLs
        }
    }

    deinit {
        tapPresentationGate?.invalidate()
        tapPresentationGate = nil
        tapPresentationLayer?.setPresentationHandler(slot: .startupTap, owner: ObjectIdentifier(self), handler: nil)
        tapPresentationLayer = nil
        anomalyTelemetryTask?.cancel()
        anomalyTelemetryTask = nil
        presentationWindowTask?.cancel()
        presentationWindowTask = nil
        removeAppLifecycleObservers()
        if let audioRouteObserver {
            NotificationCenter.default.removeObserver(audioRouteObserver)
        }
        videoRangeRelay?.stop()
        videoRangeRelay = nil
        #if canImport(Libmpv)
            if let activeRuntime = runtime {
                runtime = nil
                let barrierToken = MPVRuntimeDrainCoordinator.shared.beginDrain()
                activeRuntime.shutdownAsync {
                    MPVRuntimeDrainCoordinator.shared.endDrain(barrierToken)
                }
            }
        #endif
    }

    // MARK: - Pure Static Helpers (Unit-Testable)

    nonisolated static func shouldEnableExtendedDynamicRange(
        sigPeak: Double,
        isAudioOnly: Bool = false
    ) -> Bool {
        !isAudioOnly && sigPeak.isFinite && sigPeak > 1.0
    }

    nonisolated static func mediaHTTPHeaderConfiguration(
        referer: String,
        httpHeaders: [String: String]
    ) -> MPVHTTPHeaderConfiguration {
        MPVSharedHTTPPolicy.mediaHeaderConfiguration(referer: referer, httpHeaders: httpHeaders)
    }

    nonisolated static func buildHTTPHeaderConfiguration(
        referer: String,
        httpHeaders: [String: String]
    ) -> MPVHTTPHeaderConfiguration {
        MPVSharedHTTPPolicy.buildHeaderConfiguration(referer: referer, httpHeaders: httpHeaders)
    }

    nonisolated static func videoAspectConfiguration(
        for gravity: AVLayerVideoGravity
    ) -> MPVVideoAspectConfiguration {
        switch gravity {
        case .resizeAspectFill:
            MPVVideoAspectConfiguration(keepAspect: true, panscan: 1.0)
        case .resize:
            MPVVideoAspectConfiguration(keepAspect: false, panscan: 0.0)
        default:
            MPVVideoAspectConfiguration(keepAspect: true, panscan: 0.0)
        }
    }

    nonisolated static func hostFrame(
        fitting bounds: CGRect, videoWidth: Int, videoHeight: Int, gravity: AVLayerVideoGravity
    ) -> CGRect {
        guard gravity == .resizeAspect, bounds.width > 1, bounds.height > 1,
              videoWidth > 2, videoHeight > 2
        else { return bounds }
        let aspectRatio = CGFloat(videoWidth) / CGFloat(videoHeight)
        guard aspectRatio.isFinite, aspectRatio > 0.1 else { return bounds }
        let fitted = AVMakeRect(
            aspectRatio: CGSize(width: aspectRatio, height: 1),
            insideRect: CGRect(origin: .zero, size: bounds.size))
        guard fitted.width > 1, fitted.height > 1 else { return bounds }
        return fitted
    }

    nonisolated static func surfaceResizeNeedsLegacyCrop(
        nativeResizeEvents: Bool, canRenderOnPlaybackFrame: Bool
    ) -> Bool {
        MPVSurfaceResizePolicy.needsLegacyCrop(
            nativeResizeEvents: nativeResizeEvents, canRenderOnPlaybackFrame: canRenderOnPlaybackFrame)
    }

    // Only enable in builds separately linked to the patched MoltenVK backend.
    // Default and paused/idle/buffering paths retain the proven legacy fallback.
    nonisolated private static var hasMoltenVKNativeResizeEvents: Bool {
        #if CILICILI_MOLTENVK_NATIVE_RESIZE
            true
        #else
            false
        #endif
    }

    nonisolated static func surfaceResizeCropOption(
        videoWidth: Int,
        videoHeight: Int,
        useAlternateCrop: Bool
    ) -> String {
        MPVSurfaceResizePolicy.cropOption(
            videoWidth: videoWidth, videoHeight: videoHeight, useAlternateCrop: useAlternateCrop)
    }

    static func resolveDecodePath(
        hwdecCurrent: String?,
        isAudioOnly: Bool,
        forceHardwareDecode: Bool
    ) -> PlayerEngineDiagnostics.DecodePath {
        if isAudioOnly { return .mpvSoftware }
        if let normalized = hwdecCurrent?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !normalized.isEmpty
        {
            if normalized == "no" || normalized == "none" {
                return .mpvSoftware
            }
            return .mpvVideoToolbox
        }
        return forceHardwareDecode ? .mpvVideoToolbox : .mpvSoftware
    }

    static func makeDiagnostics(
        source: PlayerStreamSource?,
        hwdecCurrent: String?,
        forceHardwareDecode: Bool,
        cellularState: CellularBiliTrafficCompatibility.RuntimeState = .inactive,
        environmentSummary: String? = nil,
        observedVideoURLHost: String? = nil,
        observedAudioURLHost: String? = nil
    ) -> PlayerEngineDiagnostics {
        let isAudioOnly = source?.playbackContentMode == .audioOnly
        let decodePath = resolveDecodePath(
            hwdecCurrent: hwdecCurrent,
            isAudioOnly: isAudioOnly,
            forceHardwareDecode: forceHardwareDecode)
        let isHardwareCompatible: Bool? = isAudioOnly
            ? source?.audioStream?.isHardwareDecodingCompatibleAudio
            : source?.videoStream?.isHardwareDecodingCompatibleVideo

        return PlayerEngineDiagnostics(
            engineName: "MPV",
            playbackContentMode: source?.playbackContentMode ?? .video,
            decodePath: decodePath,
            playbackPipeline: .mpvDirect,
            codec: isAudioOnly ? source?.audioStream?.codecLabel : source?.videoStream?.codecLabel,
            videoCodecIdentifier: isAudioOnly ? nil : source?.videoStream?.codecs,
            audioCodecIdentifier: source?.audioStream?.codecs,
            videoCodecid: isAudioOnly ? nil : source?.videoStream?.codecid,
            audioCodecid: source?.audioStream?.codecid,
            resolution: isAudioOnly ? nil : source?.videoStream?.resolutionLabel,
            frameRate: isAudioOnly ? nil : source?.videoStream?.displayFrameRate,
            bandwidth: isAudioOnly ? source?.audioStream?.bandwidth : source?.videoStream?.bandwidth,
            dynamicRange: isAudioOnly ? .sdr : (source?.dynamicRange ?? .sdr),
            isDASH: source?.audioURL != nil,
            usesLocalHLSBridge: false,
            localPlaylistURL: nil,
            sourceVideoHost: isAudioOnly ? nil : source?.videoURL?.host,
            sourceAudioHost: source?.audioURL?.host,
            observedVideoURLHost: isAudioOnly ? nil : observedVideoURLHost,
            observedAudioURLHost: observedAudioURLHost,
            cellularBiliTrafficCompatibility: cellularState,
            hlsVideoVariantCount: 0,
            hlsVideoVariantQualities: [],
            hlsVideoVariantDetails: [],
            preferredForwardBufferDuration: 20,
            maxBufferDuration: nil,
            asynchronousDecompressionEnabled: false,
            hardwareDecodeRequested: !isAudioOnly && forceHardwareDecode,
            isHardwareDecodeCompatible: isHardwareCompatible,
            environmentSummary: environmentSummary)
    }

    // MARK: - Surface Management

    func attachSurface(_ surface: UIView) {
        surfaceView = surface
        if hostView.superview !== surface {
            if hostView.superview != nil{retireReferenceAudioAdmission();retireReferenceReadyTransportAuthority()}
            hostView.removeFromSuperview()
            if surface.bounds.width > 1, surface.bounds.height > 1 {
                UIView.performWithoutAnimation {
                    hostView.frame = Self.hostFrame(
                        fitting: surface.bounds, videoWidth: cachedVideoWidth,
                        videoHeight: cachedVideoHeight, gravity: videoGravity)
                }
            }
            hostView.autoresizingMask = []
            surface.addSubview(hostView)
        }
        surface.bringSubviewToFront(hostView)
        hostView.isHidden = false
        syncStartupTapPresentationHandlerIfNeeded()
        refreshSurfaceLayout()
        updatePresentationActivity()
    }

    func detachSurface(_ surface: UIView) {
        if hostView.superview === surface {
            retireReferenceReadyTransportAuthority()
            retireReferenceAudioAdmission()
            hostView.removeFromSuperview()
        }
        if surfaceView === surface {
            surfaceView = nil
            updatePresentationActivity()
            if !canActivatePlaybackAudio {
                invalidateAudioSessionActivation()
            }
        }
    }

    func refreshSurfaceLayout() {
        var hasValidSuperviewBounds = false
        UIView.performWithoutAnimation {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if let superview = hostView.superview,
               superview.bounds.width > 1, superview.bounds.height > 1
            {
                hasValidSuperviewBounds = true
                let targetFrame = Self.hostFrame(
                    fitting: superview.bounds, videoWidth: cachedVideoWidth,
                    videoHeight: cachedVideoHeight, gravity: videoGravity)
                if hostView.frame != targetFrame {
                    hostView.frame = targetFrame
                }
            }
            hostView.layer.removeAllAnimations()
            hostView.layoutIfNeeded()
            hostView.syncMetalLayerGeometry()
            CATransaction.commit()
        }
        if hasValidSuperviewBounds, !hostView.defersDrawableSizeReconfiguration {
            handleMetalDrawableSizeChanged(hostView.currentDrawablePixelSize)
        }
        if referenceAudioAdmission?.token.permitsConsumption == true {
            if !referenceAudioSurfaceIsReady() { retireReferenceAudioAdmission() }
        } else {
            confirmPendingReferenceAudioPresentationIfSurfaceReady()
        }
    }

    func recoverSurface() {
        guard !isStopped else { return }
        if let surfaceView, hostView.superview !== surfaceView {
            attachSurface(surfaceView)
        } else {
            refreshSurfaceLayout()
        }
        #if canImport(Libmpv)
            if !isVideoSurfaceSuspendedForBackgroundPlayback, source?.playbackContentMode != .audioOnly {
                runtime?.setVideoTrackMode("auto")
            }
        #endif
    }

    func recoverSurfaceForSeekResume() {
        recoverSurface()
    }

    @discardableResult func refreshVideoOutputForPlaybackRecovery() -> Bool {
        recoverSurface()
        return hasMedia && !isVideoSurfaceSuspendedForBackgroundPlayback
    }

    @discardableResult func rebuildPlayerItemForPlaybackRecovery(at time: TimeInterval) -> TimeInterval? {
        guard hasMedia else { return nil }
        recoverSurface()
        return seek(toTime: time)
    }

    @discardableResult func warmPausedPlaybackForRecovery() -> Bool {
        false
    }

    func setViewModel(_ viewModel: PlayerStateViewModel?) {
        self.viewModel = viewModel
    }

    func setVideoGravity(_ gravity: AVLayerVideoGravity) {
        guard videoGravity != gravity else { return }
        videoGravity = gravity
        let aspect = Self.videoAspectConfiguration(for: gravity)
        #if canImport(Libmpv)
            runtime?.setAspect(aspect)
        #else
            _ = aspect
        #endif
        refreshSurfaceLayout()
    }

    func setContentOverlay(_: AnyView?) {}
    func setDanmakuControls(isEnabled _: Bool, onToggle _: (() -> Void)?, onShowSettings _: (() -> Void)?) {}
    func setQualityControls(_: PlayerQualityControls?) {}
    func attachNativePlaybackController(_: AVPlayerViewController) {}
    func detachNativePlaybackController(_: AVPlayerViewController) {}

    // MARK: - Media Preparation

    func prepare(source: PlayerStreamSource) async throws {
        overlappedAudioDeliveryTask?.cancel(); overlappedAudioDeliveryTask = nil
        let context=referencePlaybackContext
        let earlyReservation=context?.receipt.earlyDASHReservation
        defer{earlyReservation?.retireBeforeNativeTransfer()}
        queuedReferenceNativePermit?.retire();queuedReferenceNativePermit=nil
        let videoStartupSeed=videoStartupAuthorizationSeed
        videoStartupAuthorizationSeed=nil
        activeForegroundStartupGrant?.retire()
        activeForegroundStartupGrant=videoStartupSeed?.foregroundGrant
        let tapPrepareStartedAt=CACurrentMediaTime()
        let isAudioOnly = source.playbackContentMode == .audioOnly
        let primaryURL: URL
        let audioFiles: [String]

        if isAudioOnly {
            guard let resolvedAudioURL = source.audioURL ?? source.videoURL else {
                throw PlayerEngineError.missingAudioURL
            }
            primaryURL = resolvedAudioURL
            audioFiles = []
        } else {
            guard let resolvedVideoURL = source.videoURL else {
                throw PlayerEngineError.missingVideoURL
            }
            primaryURL = resolvedVideoURL
            audioFiles = source.audioURL.map { [$0.absoluteString] } ?? []
        }

        // Reject a stale/externally constructed selected URL before probes or loadfile.
        guard SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(primaryURL),
              source.audioURL.map({ SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0) }) != false else {
            lastPlaybackFailureReason=nil
            throw PlayerEngineError.unsupportedMedia
        }
        // Capture scope once so prepare, fallback ordering, and retry share the exact same epoch.
        let audioRecoveryScope = PlaybackCDNRouteHealthScope.current()
        if let context,let owner=viewModel?.referencePlaybackOwnerID {context.beginNativePreparation(ownerID:owner)}
        var capturedReferencePlan=context?.currentPlan ?? referenceDASHPlan
        let capturedReferenceCurrent=referenceDASHCurrent
        // Never silently re-enter the old mobile planner for a reference
        // engine. The actual stable provider lends the current plan again on
        // explicit presentation transitions and same-owner recovery.
        referenceDASHPlan=nil
        if referenceBackendRequired,capturedReferencePlan==nil {
            throw PlayerEngineError.unsupportedMedia
        }
        let referenceProgressive=capturedReferencePlan.map(SharedReferenceDASHPreparation.isSingleProgressive) ?? false
        if let reference=capturedReferencePlan {
            guard capturedReferenceCurrent?()==true,reference.scope==audioRecoveryScope,
                  reference.networkSelection == .current(),reference.manualManifest?.bvid==source.metricsID,
                  reference.manualManifest.map({PlayURLMediaExpiration.isReusable(expirationDate:$0.expiresAt)})==true,
                  reference.variant.videoStream==source.videoStream,reference.variant.audioStream==source.audioStream,
                  reference.variant.videoURL==source.videoURL,reference.variant.audioURL==source.audioURL,
                  (reference.expectsExternalAudio || referenceProgressive),!isAudioOnly,!source.isLiveStream,(context != nil || source.resumeTime<=0.25),
                  SharedDeclaredPlaybackNetworkSelection.supportsMacSelection(reference.networkSelection.preference),
                  source.usesAutomaticCDNSelection==reference.networkSelection.isAutomatic
            else{throw CancellationError()}
        }
        // Only run automatic remote precheck for eligible HTTPS bilivideo DASH audio, or
        // automatic-MPV third-party HTTPS audio (e.g. edge.mountaintoys.cn) when the actual
        // MPVDeclaredAudioCandidatePlanner yields compliant server-declared bilivideo candidates
        // (positive bandwidth & same declared response). Shared `DASHAudioRecovery.tracks`,
        // manual/AVPlayer HLS, and local/offline file:// keep their exact original behavior.
        let audioURLAcceptsDirect = source.audioURL.map(DASHAudioRecovery.accepts) == true
        let isRemoteHTTPSDASHVideoAudio = !isAudioOnly
            && !source.isLiveStream
            && source.audioURL.map { !$0.isFileURL && (DASHAudioRecovery.accepts($0) || $0.scheme?.lowercased() == "https") } == true
        let preliminaryAutoAudioPrecheck = source.usesAutomaticCDNSelection && isRemoteHTTPSDASHVideoAudio
        let capturedAudioProbeContextToken = liveAudioProbeContextTokenProvider?() ?? ""
        let confirmedFailedAudioHosts = preliminaryAutoAudioPrecheck
            ? (liveFailedAudioProbeHostsProvider?() ?? []).union(
                MPVExternalAudioHostAvoidance.shared.confirmedTransportFailedHosts(scope: audioRecoveryScope))
            : []
        let softDemotedAudioHosts = preliminaryAutoAudioPrecheck
            ? MPVExternalAudioHostAvoidance.shared.softAvoidedHosts(scope: audioRecoveryScope)
            : []
        let freshAudioRecheck=oneFreshAudioRecheck
        oneFreshAudioRecheck=nil
        // Explicit backup-audio policy outranks this new soft regional order.
        // Keep the old native queue ordering when region is disabled, rather
        // than making an unrelated change to the existing backup path.
        let audioRegionalPreference:PlaybackCDNRegionalPreference =
            source.prefersBackupAudioURL ? .automatic : (declaredAutoVideoPlan?.regionalPreference ?? .current())
        var rawAudioCandidatePlan: MPVDeclaredAudioCandidatePlanner.Plan? = capturedReferencePlan.map {
            .init(runnableURLs:$0.audioCandidates,knownFailedURLs:$0.knownFailedAudioCandidates,
                  compatibilityFallbackStreamIDs:$0.audioCompatibilityFallbackStreamIDs)
        } ?? (preliminaryAutoAudioPrecheck
            ? MPVDeclaredAudioCandidatePlanner.plan(
                selectedStream: source.audioStream,
                selectedURL: source.audioURL,
                advertised: source.advertisedAudio,
                isAutomaticSelection: true,
                scope: audioRecoveryScope,
                knownFailedHosts: confirmedFailedAudioHosts,
                softDemotedHosts: softDemotedAudioHosts,
                preferredHealthyVideoHost: primaryURL.host,
                prefersBackupAudioURL: source.prefersBackupAudioURL,
                regionalPreference: audioRegionalPreference)
            : nil)
        var previousExactAudioFailures=Set<URL>()
        if capturedReferencePlan==nil,let retry=freshAudioRecheck,let current=source.audioStream,let plan=rawAudioCandidatePlan,
            retry.scope==audioRecoveryScope, retry.context==capturedAudioProbeContextToken,
            audioRecoveryScope.isCurrent() {
            let rechecked=plan.recheckingOneFreshExactURL(previous:retry.previous,current:current)
            previousExactAudioFailures=MPVAudioCompatibilityPolicy.sameSpec(retry.previous,current) ? retry.excluded.intersection(rechecked.runnableURLs+rechecked.knownFailedURLs) : []
            let prior=previousExactAudioFailures.intersection(rechecked.runnableURLs)
            rawAudioCandidatePlan = .init(runnableURLs:rechecked.runnableURLs.filter{!prior.contains($0)},
                knownFailedURLs:rechecked.knownFailedURLs+Array(prior))
        }
        let hasPlannerAudioCandidates = rawAudioCandidatePlan?.hasDeclaredCandidates ?? false
        let shouldRunAutoAudioPrecheck = preliminaryAutoAudioPrecheck && (audioURLAcceptsDirect || hasPlannerAudioCandidates)
        let audioCandidatePlan: MPVDeclaredAudioCandidatePlanner.Plan? = shouldRunAutoAudioPrecheck ? rawAudioCandidatePlan : nil
        let audioProbePrefixBytes = capturedReferencePlan?.audioProbePrefixBytes ?? MPVAudioStartupPrecheck.initializationProbeLimit(
            selectedStream:source.audioStream,advertised:source.advertisedAudio,
            runnableURLs:audioCandidatePlan?.runnableURLs ?? [])
        let manualRecoveryTracks: [DASHAudioRecovery.Track] = (!shouldRunAutoAudioPrecheck && !isAudioOnly && !source.isLiveStream)
            ? source.audioRecoveryTracks
            : []
        let expectsExternalAudio = shouldRunAutoAudioPrecheck
            ? !(audioCandidatePlan?.runnableURLs.isEmpty ?? true)
            : !manualRecoveryTracks.isEmpty
        finishAndEmitPresentationWindow(at: CACurrentMediaTime())
        clearTapDrawableMeasurement()
        referenceRetainedAudioToken=nil;referenceSubmittedVideoPath=nil
        firstReferenceAudioSurfaceReadyAt = nil
        retireReferenceReadyTransportAuthority()
        retireReferenceAudioAdmission()
        playbackGeneration &+= 1
        let generation = playbackGeneration
        #if !targetEnvironment(simulator)
        resumeFrameObservation = nil
        if let token=source.resumeMeasurement, StartupTapMeasurementLedger.shared.claimResumePreparation(token) {
            resumeFrameObservation = (generation, token)
            _ = StartupTapMeasurementLedger.shared.markResumeStartPositionCohort(
                token.tap, attempt: token.attempt, targetSeconds: token.target)
            StartupTapMeasurementLedger.shared.stage(token.tap, attempt:token.attempt,name:"prepareMs",at:tapPrepareStartedAt)
        }
        if let intent=source.startupTapIntent, MPVStartupTapPositionSignal.allowsTapMeasurement(
            resumeTime:source.resumeTime,isAudioOnly:isAudioOnly,isLive:source.isLiveStream,isFile:primaryURL.isFileURL) {
            StartupTapMeasurementLedger.shared.evidence(intent,values:["cohort":"coldStartPosition"])
            tapAttempt=StartupTapMeasurementLedger.shared.beginAttempt(intent,bvid:source.metricsID)
            if let id=tapAttempt{
                StartupTapMeasurementLedger.shared.stage(intent,attempt:id,name:"prepareMs",at:tapPrepareStartedAt)
                installStartupTapPresentationGate(for:id)
            }
        }
        #endif
        let earlyClaim:SharedReferenceEarlyDASHReservation.Claim?
        if let earlyReservation,earlyReservation.needsInitialAdmission {
            guard let plan=capturedReferencePlan,let context,let ownerPlayer=viewModel,
                  confirmedFailedDirectVideoURLs.isEmpty,
                  context.owns(ownerID:ownerPlayer.referencePlaybackOwnerID),
                  ActivePlaybackCoordinator.shared.isActive(ownerPlayer),!ownerPlayer.isStandbyPrewarm,!ownerPlayer.isPictureInPictureActive,
                  let adopted=earlyReservation.take(plan:plan,generation:generation,
                      ownerCurrent:capturedReferenceCurrent?()==true && context.isCurrentScope()) else{
                earlyReservation.retire();throw CancellationError()
            }
            // A deliberate pause retires optional startup handoffs; resume > 0
            // keeps the already-running single-open audio & video handoff via
            // pre-acceptance loopback seek Leg-2 support.
            if !ownerPlayer.wantsAutoplay {
                adopted.audioPresentation?.retire();adopted.relay?.discardVideoStartupHandoff()
            }
            earlyClaim=adopted
        }else{earlyClaim=nil}
        var referenceRound=earlyClaim?.round ?? capturedReferencePlan.map {
            SharedReferenceDASHPreparation(plan:$0,mediaID:context?.receipt.id ?? source.startupTapIntent?.id ?? UUID(),
                attempt:tapAttempt ?? UUID(),nativeAttempt:.mobile(generation))
        }
        // READY takes only the existing initial media producer after the
        // definitive zero history decision. No early or duplicate producer.
        let readySeekEpoch=currentSeekFenceGeneration
        let readyNativeOwner:SharedReferenceOwnerAuthority?
        let readyProducerID:UUID?
        if generation==1,readySeekEpoch==0,source.resumeTime==0,!isAudioOnly,!source.isLiveStream,
           source.usesAutomaticCDNSelection,confirmedFailedDirectVideoURLs.isEmpty,
           let context,let plan=capturedReferencePlan,let round=referenceRound,let ownerPlayer=viewModel,
           context.receipt.referenceReadyStartupAuthorized,context.planGeneration==0,
           context.owns(ownerID:ownerPlayer.referencePlaybackOwnerID),ActivePlaybackCoordinator.shared.isActive(ownerPlayer),
           ownerPlayer.wantsAutoplay,!ownerPlayer.isStandbyPrewarm,!ownerPlayer.isPictureInPictureActive,
           UIApplication.shared.applicationState == .active,
           MPVVideoOpenRangeHandoff.permitsPath(scope:plan.scope,selection:plan.networkSelection),
           let proof=plan.confirmedReadyStartupProof,
           proof.claimPreparation(ownerID:context.receipt.id,plan:plan,attempt:round.nativeAttempt,producerID:round.producerID) {
            let token=SharedReferenceOwnerAuthority(id:UUID())
            referenceReadyTransportAuthority=token;readyNativeOwner=token;readyProducerID=round.producerID
        }else{readyNativeOwner=nil;readyProducerID=nil}
        var readyNativeEnqueued=false
        defer{
            if !readyNativeEnqueued,let token=readyNativeOwner {
                token.retire()
                if referenceReadyTransportAuthority===token {referenceReadyTransportAuthority=nil}
            }
        }
        @MainActor func permitsReadyTransport(_ plan:MacDeclaredPlaybackPlan)->Bool {
            guard let token=readyNativeOwner,token.isLive,referenceReadyTransportAuthority===token,
                  generation==playbackGeneration,currentSeekFenceGeneration==readySeekEpoch,
                  let context,context.receipt.referenceReadyStartupAuthorized,context.planGeneration==0,
                  let round=referenceRound,round.producerID==readyProducerID,
                  let ownerPlayer=viewModel,context.owns(ownerID:ownerPlayer.referencePlaybackOwnerID),
                  ActivePlaybackCoordinator.shared.isActive(ownerPlayer),ownerPlayer.wantsAutoplay,
                  !ownerPlayer.isStandbyPrewarm,!ownerPlayer.isPictureInPictureActive,
                  UIApplication.shared.applicationState == .active,
                  MPVVideoOpenRangeHandoff.permitsPath(scope:plan.scope,selection:plan.networkSelection),
                  let proof=plan.confirmedReadyStartupProof,
                  proof.permitsPreparation(ownerID:context.receipt.id,plan:plan,attempt:round.nativeAttempt,producerID:round.producerID)
            else{return false}
            return true
        }
        // The READY witness authorizes only the startup offer/claim. It is
        // deliberately NOT the ongoing signed route/security owner: accepted
        // media must continue after the READY TTL or optional offer retirement.
        @MainActor func readyTransportStartupAdmission(_ plan:MacDeclaredPlaybackPlan,
            context:ReferencePlaybackContext)->(@Sendable ()->Bool)? {
            guard let token=readyNativeOwner,let producer=readyProducerID,
                  let proof=plan.confirmedReadyStartupProof else{return nil}
            let security=context.securityOwner,ownerID=context.receipt.id
            let attempt=MPVDirectVideoOpenReceipt.Attempt.mobile(generation)
            return {security() && token.isLive && proof.permitsPreparation(
                ownerID:ownerID,plan:plan,attempt:attempt,producerID:producer)}
        }
        cancelAnomalyTelemetryWindow()
        stallSummaryTracker.reset()
        videoRangeRelay?.stop()
        videoRangeRelay = nil
        let prepareRepresentationID = MPVChainFailedVideoURLMemory.representationID(for: source.videoStream)
        let shouldPreserveChainFailedVideoURLs: Bool = {
            guard source.usesAutomaticCDNSelection,
                  !isAudioOnly,
                  !source.isLiveStream,
                  let activeKey = failedVideoChainKey
            else { return false }
            return activeKey.bvid == source.metricsID
                && activeKey.representationID == prepareRepresentationID
                && activeKey.networkGeneration == audioRecoveryScope.networkGeneration
                && failedVideoChainContextToken == capturedAudioProbeContextToken
        }()
        if !shouldPreserveChainFailedVideoURLs {
            confirmedFailedDirectVideoURLs.removeAll(keepingCapacity: false)
            failedVideoChainKey = nil
            failedVideoChainContextToken = ""
        }
        attemptedDirectVideoURL = nil
        registerAppLifecycleObserversIfNeeded()

        resetPlaybackState(isStopped: false, expectsExternalAudio: expectsExternalAudio)
        hostView.isHidden = false
        startupMilestones = nil
        if UIApplication.shared.applicationState == .background {
            isVideoSurfaceSuspendedForBackgroundPlayback = true
        }

        self.source = source
        // Pre-arm EDR on the main actor before the first HDR frame presents so MoltenVK has the right headroom.
        hostView.metalLayer.wantsExtendedDynamicRangeContent = !isAudioOnly && source.dynamicRange != .sdr
        cachedCurrentTime = source.resumeTime > 0.1 ? source.resumeTime : 0
        cachedRenderedVideoTime = nil
        cachedDuration = source.durationHint
        cachedDemuxerCacheEndTime = nil
        cachedDemuxerCacheDuration = nil
        cachedDemuxerSeekableRanges = nil
        if !isAudioOnly,
           let width = source.videoStream?.width, let height = source.videoStream?.height,
           width > 0, height > 0
        {
            cachedVideoWidth = width
            cachedVideoHeight = height
            if hostView.superview != nil {
                refreshSurfaceLayout()
            }
        } else {
            cachedVideoWidth = 0
            cachedVideoHeight = 0
        }
        cachedHwdecCurrent = nil

        audioSession.prewarmIfNeeded { [weak self] in
            guard let self, self.isCurrentGeneration(generation), !self.hasFailedCurrentMedia,
                  let owner = self.viewModel else { return false }
            guard owner.wantsAutoplay,
                  !self.isVideoSurfaceSuspendedForBackgroundPlayback,
                  source.playbackContentMode == .audioOnly || UIApplication.shared.applicationState == .active
            else { return false }
            let hasContext = self.surfaceView != nil || owner.wantsAutoplay || source.playbackContentMode == .audioOnly
            return self.audioSessionEligibility(
                allowsStartupFirstFrameSuppression: !owner.isStandbyPrewarm && !self.isStandbyPrewarmMode,
                hasPlaybackContext: hasContext
            ).canPrewarm
        }
        onLoadingProgressChange?(0.18)
        publishPlaybackState(.preparing)

        // Resolve one immutable declared-only route plan for MPV `.automatic` video mode.
        let resolvedAutoPlan: MPVDeclaredAutoRoutePlan? = {
            guard source.usesAutomaticCDNSelection, !isAudioOnly, let videoStream = source.videoStream else {
                return nil
            }
            if let injected = declaredAutoVideoPlan, injected.orderedURLs.contains(primaryURL) {
                return injected.anchored(at: primaryURL)
            }
            let basePlan = MPVDeclaredAutoRoutePlan.resolve(
                primary: URL(string: videoStream.baseURL),
                backups: videoStream.backupPlayURLs,
                requestedPreference: .automatic,
                hint: .none,
                scope: .current(),
                regionalPreference: .current())
            return basePlan.orderedURLs.contains(primaryURL) ? basePlan.anchored(at: primaryURL) : basePlan
        }()

        #if canImport(Libmpv)
            // Start relay preflight + listener bind AND bounded audio precheck concurrently with drain barrier & MPV init.
            var startedRelay: MPVStableVideoRangeRelay?
            var relayStartTask: Task<SharedRelayStartupExecution.Result, Never>?
            var audioPrecheckTask: Task<MPVAudioStartupPrecheck.Outcome, Never>?
            var referenceAudioTask:Task<MacAudioPrecheckResult,Never>?
            var referenceAudioResult:MacAudioPrecheckResult?
            var referenceSelection:SharedRelayStartupExecution.PreparedSelection?
            var referencePrepared:SharedReferenceDASHPreparation.PreparedRound?
            var referenceVideoReady:SharedReferenceDASHPreparation.VideoReadyRound?
            var referenceEffectiveSource=source
            var openAudioReservation: MPVStableVideoRangeRelay.OpenAudioReservation?
            var openAudioOwnerAuth: SharedForegroundAudioAuthorization?
            let audioRouteAudit = MPVAudioStartupPrecheck.RouteAudit()
            var precheckLease: MPVAudioStartupPrecheck.BackupProbeLease?
            var leaseCommitted = false
            var relayCommitted = false
            var overlapDeliveryCommitted = false
            defer {
                if !leaseCommitted {
                    precheckLease?.dispose()
                    precheckLease = nil
                }
                if !relayCommitted && !overlapDeliveryCommitted {
                    referenceRound?.retire()
                    referenceAudioResult?.openAudioProof?.discard()
                    relayStartTask?.cancel()
                    audioPrecheckTask?.cancel()
                    _ = openAudioReservation?.freeze(deferredWinner: nil)
                    if let startedRelay {
                        startedRelay.stop()
                        if self.videoRangeRelay === startedRelay {
                            self.videoRangeRelay = nil
                        }
                    }
                }
            }

            func preparationOwnerDisposition()->SharedRelayStartupExecution.PreparationOwnerDisposition {
                SharedRelayStartupExecution.preparationOwnerDisposition(
                    generationCurrent:isCurrentGeneration(generation),cancelled:Task.isCancelled,
                    scopeCurrent:audioRecoveryScope.isCurrent() && (capturedReferenceCurrent?() ?? (referenceRound==nil)),capturedContextToken:capturedAudioProbeContextToken,
                    currentContextToken:liveAudioProbeContextTokenProvider?() ?? "")
            }
            func retireUnsubmittedAudioPreparation(){
                referenceRound?.retire();referenceAudioResult?.openAudioProof?.discard()
                audioPrecheckTask?.cancel()
                precheckLease?.dispose();precheckLease=nil
                _=openAudioReservation?.freeze(deferredWinner:nil)
            }
            func failRetiredPreparationOwner(_ underlying:String="startupSignedOwnerRetired") throws -> Never {
                retireUnsubmittedAudioPreparation()
                let reason=HLSBridgeFailureReason(layer:.local,category:.cancelled,statusCode:nil,urlHost:nil,
                    rangeDescription:nil,underlyingDescription:underlying)
                hasLoadedOrLoadingMedia=false
                lastPlaybackFailureReason=reason;hasFailedCurrentMedia=true;lastErrorMessage=reason.playbackMessage
                isWaitingForExternalAudio=false;isWaitingForInitialExternalAudioOpen=false;externalAudioWaitDeadline=nil
                throw CancellationError()
            }
            func ensureOwnerCurrent() throws -> Bool {
                switch preparationOwnerDisposition() {
                case .current: return true
                case .superseded: return false
                case .staleScope: try failRetiredPreparationOwner()
                }
            }
            let relayRouteSummary = resolvedAutoPlan.map {
                MPVStableVideoRangeRelayScope.RouteSummary(
                    preferredHostMissing: $0.preferredHostMissing,
                    declaredCount: $0.declaredCount,
                    eligibleCount: $0.eligibleCount,
                    mode: $0.mode.rawValue,
                    hintAgeSeconds: $0.hintAgeSeconds,
                    scopeSummary: $0.scopeSummary)
            }
            var admittedVideoSeed:MPVMobileVideoStartupAuthorizationSeed?
            var constructorDeclaredDirectFallback:URL?
            func validateAdmittedVideoSource(_ url:URL?) throws {
                guard let seed=admittedVideoSeed else{return}
                guard let url,seed.securityPermits(url,chain:failedVideoChainKey) else{
                    // Do not turn an obsolete signed/account owner into raw direct
                    // playback or a transport/codec penalty.
                    let reason=HLSBridgeFailureReason(layer:.local,category:.cancelled,statusCode:nil,urlHost:nil,
                        rangeDescription:nil,underlyingDescription:"startupSignedOwnerRetired")
                    hasLoadedOrLoadingMedia=false
                    lastPlaybackFailureReason=reason
                    hasFailedCurrentMedia=true;lastErrorMessage=reason.playbackMessage
                    throw CancellationError()
                }
            }
            // If the exact authoritative chain still matches but its signed
            // owner expired before relay creation, never start it as raw media.
            if MPVVideoOpenRangeHandoff.enabled,let seed=videoStartupSeed,seed.matchesChain(failedVideoChainKey),
               source.videoStream==seed.video,source.dynamicRange==seed.dynamicRange,
               primaryURL.absoluteString==seed.selectedURL.absoluteString,
               !isAudioOnly,!source.isLiveStream,source.resumeTime<=0.25,source.usesAutomaticCDNSelection {
                admittedVideoSeed=seed
                try validateAdmittedVideoSource(primaryURL)
                admittedVideoSeed=nil
            }
            let authorizedVideoSeed:MPVMobileVideoStartupAuthorizationSeed? = {
                @MainActor func reject(_ reason:String)->MPVMobileVideoStartupAuthorizationSeed? {
                    if source.usesAutomaticCDNSelection, !isAudioOnly, !source.isLiveStream {
                        PlayerMetricsLog.record(.manifestStage,metricsID:source.metricsID,
                            message:"videoHandoffGate stage=prepare reason=\(reason) thermal=\(PlaybackEnvironment.current.thermalPressure.rawValue) resume=\(String(format:"%.2f",source.resumeTime))")
                    }
                    return nil
                }
                guard MPVVideoOpenRangeHandoff.enabled else{return reject("disabled")}
                guard let seed=videoStartupSeed else{return reject("noSeed")}
                guard let actualKey=failedVideoChainKey,seed.matchesChain(actualKey) else{return reject("chainMismatch")}
                guard seed.securityPermits(primaryURL,chain:actualKey) else{return reject("securityDenied")}
                let measuredTap = source.startupTapIntent.flatMap { tap -> UUID? in
                    !tap.measurementOnly && tapAttempt != nil && StartupTapMeasurementLedger.shared.matches(tap,bvid:actualKey.bvid,cid:actualKey.cid) ? tap.id : nil
                }
                guard measuredTap != nil || seed.foregroundGrant?.permits(bvid:actualKey.bvid,cid:actualKey.cid)==true
                else{return reject(seed.foregroundGrant == nil ? "tapMismatch" : "foregroundOwnerMismatch")}
                guard !isAudioOnly,!source.isLiveStream,source.resumeTime<=0.25,source.usesAutomaticCDNSelection,
                      !primaryURL.isFileURL,!primaryURL.isPCDNOrMCDNURL,confirmedFailedDirectVideoURLs.isEmpty
                else{return reject("mediaOrRouteIneligible")}
                guard let viewModel,!viewModel.isStandbyPrewarm,!viewModel.isPictureInPictureActive,
                      viewModel.wantsAutoplay,ActivePlaybackCoordinator.shared.isActive(viewModel),
                      UIApplication.shared.applicationState == .active else{return reject("playerInactive")}
                guard MPVVideoOpenRangeHandoff.permitsPath(scope:audioRecoveryScope,selection:seed.selection) else{return reject("pathDisallowed")}
                guard source.videoURL?.absoluteString==primaryURL.absoluteString,
                      seed.matches(bvid:source.metricsID,cid:actualKey.cid,tapID:measuredTap,video:source.videoStream,url:primaryURL,
                          dynamicRange:source.dynamicRange,scope:audioRecoveryScope) else{return reject("seedMismatch")}
                return seed
            }()
            if let claimed=earlyClaim {
                guard preparationOwnerDisposition() == .current,let audio=claimed.round.audioTask,
                      claimed.round===referenceRound else{try failRetiredPreparationOwner("referenceEarlyReservationRetired")}
                referenceAudioTask=audio
                startedRelay=claimed.relay;self.videoRangeRelay=claimed.relay
                relayStartTask=claimed.round.videoTask;constructorDeclaredDirectFallback=claimed.initialDirectURL
                openAudioReservation=claimed.openAudioReservation;openAudioOwnerAuth=claimed.audioAuthorization
                if let presentation=claimed.audioPresentation{referenceAudioAdmission=(generation,presentation)}
            }else{
            let relayScopeResult: Result<MPVStableVideoRangeRelayScope, MPVStableVideoRangeRelayScope.Rejection>
            if referenceProgressive {
                // No relay or audio probe for an integrated single DURL.
                relayScopeResult = .failure(.disabled)
            }else if let plan=capturedReferencePlan {
                relayScopeResult=SharedReferenceDASHPreparation.resolveScope(plan:plan,preferred:primaryURL,
                    sessionID:"\(source.metricsID)-\(generation)",excluded:confirmedFailedDirectVideoURLs)
            }else{
                relayScopeResult = MPVStableVideoRangeRelayPolicy.stored()
                ? MPVStableVideoRangeRelayScope.resolve(
                    source: source,
                    selectedVideoURL: primaryURL,
                    sessionID: "\(source.metricsID)-\(generation)",
                    accountScope:authorizedVideoSeed?.accountScope ?? videoStartupSeed?.accountScope,
                    approvedDeclaredOrder: resolvedAutoPlan?.orderedURLs,
                    routeSummary: relayRouteSummary,
                    excludedFailedURLs: source.usesAutomaticCDNSelection ? confirmedFailedDirectVideoURLs : [])
                : .failure(.disabled)
            }
            switch relayScopeResult {
            case .success(let relayScope):
                // The immediate signed anchor Range already opens the shared connection.
                // A detached HEAD here competes with that request instead of prewarming it.
                if relayScope.approvedURLs.first != primaryURL {
                    PlayerMetricsLog.record(.manifestStage, metricsID: source.metricsID,
                        message: "relayScope state=declaredAnchorRestored selected=\(MPVStableVideoRangeRelay.strictCDNHostLabel(for: primaryURL.host)) auto=\(source.usesAutomaticCDNSelection ? 1 : 0)")
                }
                let videoAuthorization:MPVVideoOpenRangeHandoff.Authorization?
                if let plan=capturedReferencePlan,let context {
                    let foregroundProof=(context.receipt.referenceTransportOptimizationAuthorized ||
                            (source.resumeTime<=0.25 && context.receipt.referenceColdStartupAuthorized) ||
                            permitsReadyTransport(plan)) &&
                        context.receipt.referenceStartupOwnerID==context.receipt.id &&
                        CACurrentMediaTime()-context.receipt.confirmedAt<=30 &&
                        viewModel.map{ActivePlaybackCoordinator.shared.isActive($0) && $0.wantsAutoplay &&
                            !$0.isStandbyPrewarm && !$0.isPictureInPictureActive}==true &&
                        UIApplication.shared.applicationState == .active
                    videoAuthorization=SharedReferenceDASHPreparation.videoAuthorization(plan:plan,relayScope:relayScope,
                        preferred:relayScope.approvedURLs.first ?? primaryURL,foregroundProof:foregroundProof,
                        securityOwner:context.securityOwner,startupAdmission:readyTransportStartupAdmission(plan,context:context))
                }else {
                    videoAuthorization=authorizedVideoSeed.flatMap{seed -> MPVVideoOpenRangeHandoff.Authorization? in
                        guard relayScope.approvedURLs.first?.absoluteString==seed.selectedURL.absoluteString,
                              relayScope.accountScope==seed.accountScope else{return nil}
                        return seed.authorization
                    }
                }
                let createdRelay:MPVStableVideoRangeRelay?
                if referenceRound != nil {
                    createdRelay=MPVStableVideoRangeRelayPolicy.stored() ? (try? SharedReferenceDASHPreparation.makeRelay(scope:relayScope,metricsID:source.metricsID,authorization:videoAuthorization)) : nil
                }else{
                    createdRelay=try? MPVStableVideoRangeRelay(scope:relayScope,httpHeaders:source.httpHeaders,metricsID:source.metricsID,
                        experimentalVideoAuthorization:videoAuthorization)
                }
                if let relay=createdRelay                {
                    if videoAuthorization != nil {admittedVideoSeed=authorizedVideoSeed}
                    startedRelay = relay
                    self.videoRangeRelay = relay
                    if referenceRound==nil {
                        relayStartTask = SharedRelayStartupExecution.launch(
                            start: { try await relay.start() }, stop: { relay.stop() })
                    }
                } else {
                    // The initializer failed locally, not at an upstream route.
                    // The already validated relay scope is still declaration
                    // authority; never fall back to a pre-restoration rewrite.
                    let directAdmission:SharedRelayStartupExecution.VideoRouteAdmission<Void>=SharedRelayStartupExecution.resolveVideo(
                        localURL:nil,pinnedAnchor:nil,approvedURLs:relayScope.approvedURLs,evidence:[:],
                        excludedURLs:confirmedFailedDirectVideoURLs,isAutomaticSelection:relayScope.isAutomaticSelection,
                        excludeBiliMCDN:SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN(),
                        ownerCurrent:preparationOwnerDisposition() == .current,
                        cleanAlternate:{nil})
                    guard case .direct(let declared)=directAdmission else {
                        let reason=HLSBridgeFailureReason(layer:.local,category:.cancelled,statusCode:nil,urlHost:nil,
                            rangeDescription:nil,underlyingDescription:"startupDeclaredOwnerUnavailable")
                        lastPlaybackFailureReason=reason;hasFailedCurrentMedia=true;lastErrorMessage=reason.playbackMessage
                        throw CancellationError()
                    }
                    // Ordinary raw fallback still checks exact signed owner on
                    // final submission if an active authorization was selected.
                    if videoAuthorization != nil{admittedVideoSeed=authorizedVideoSeed}
                    try validateAdmittedVideoSource(declared)
                    constructorDeclaredDirectFallback=declared
                    let routeFields = resolvedAutoPlan.map { " \($0.routeLogFields)" } ?? " origin=\(MPVStableVideoRangeRelay.strictCDNHostLabel(for: primaryURL.host))"
                    PlayerMetricsLog.record(
                        .manifestStage, metricsID: source.metricsID,
                        message: "relayStart state=directFallback reason=initFailed primary=\(MPVStableVideoRangeRelay.strictCDNHostLabel(for: primaryURL.host)) selected=\(MPVStableVideoRangeRelay.strictCDNHostLabel(for: declared.host)) auto=\(source.usesAutomaticCDNSelection ? 1 : 0) backup=none\(routeFields)")
                }
            case .failure(let reason):
                if referenceProgressive,let referenceRound {
                    guard case .submit(let selected)=referenceRound.prepareProgressive(video:primaryURL,
                        ownerCurrent:preparationOwnerDisposition() == .current) else{try failRetiredPreparationOwner()}
                    referenceSelection=selected
                }else if referenceRound != nil {
                    let message="视频线路未通过中继身份校验"
                    hasFailedCurrentMedia=true;lastErrorMessage=message
                    lastPlaybackFailureReason=HLSBridgeFailureReason(layer:.remoteRange,category:.openFailureUnknownTrack,
                        statusCode:nil,urlHost:nil,rangeDescription:nil,underlyingDescription:reason.rawValue)
                    publishPlaybackState(.failed(message));throw PlayerEngineError.unsupportedMedia
                }
                if !referenceProgressive {
                let routeFields = resolvedAutoPlan.map { " \($0.routeLogFields)" } ?? " origin=\(MPVStableVideoRangeRelay.strictCDNHostLabel(for: primaryURL.host))"
                let fallbackMode = (resolvedAutoPlan?.mode == .directDeclared) ? "directDeclared" : "directFallback"
                PlayerMetricsLog.record(
                    .manifestStage, metricsID: source.metricsID,
                    message: "relayStart state=\(fallbackMode) reason=\(reason.rawValue) effective=\(source.cdnPreference.rawValue) primary=\(MPVStableVideoRangeRelay.strictCDNHostLabel(for: primaryURL.host)) selected=none auto=\(source.usesAutomaticCDNSelection ? 1 : 0) backup=none\(routeFields)")
                }
            }

            if shouldRunAutoAudioPrecheck, let plan = audioCandidatePlan, plan.hasDeclaredCandidates {
                let probeHeaders = DASHAudioRecovery.mediaHeaders(source.httpHeaders)
                let capturedScope = audioRecoveryScope
                let firstByteEvidence=audioProbePrefixBytes>1 ? MPVAudioStartupPrecheck.FirstByteEvidence():nil
                let sameTrackBackupURLs = MPVAudioStartupPrecheck.sameTrackPrefixCandidates(
                    selectedStream: source.audioStream, prefixBytes: audioProbePrefixBytes)
                var openAudioPair: (relay: MPVStableVideoRangeRelay, reservation: MPVStableVideoRangeRelay.OpenAudioReservation)?
                let audioOpenSeed: MPVMobileVideoStartupAuthorizationSeed? = {
                    if let seed = authorizedVideoSeed { return seed }
                    guard let seed = videoStartupSeed, seed.foregroundGrant == nil,
                          seed.bvid == source.metricsID, seed.cid > 0, !seed.accountScope.isEmpty,
                          seed.scope == audioRecoveryScope, seed.isSecurityOwnerCurrent(),
                          PlayURLMediaExpiration.isReusable(expirationDate: seed.authorization.reusableUntil),
                          MPVVideoOpenRangeHandoff.permitsPath(scope: audioRecoveryScope, selection: seed.selection)
                    else { return nil }
                    return seed
                }()
                if let referenceRound,let referencePlan=capturedReferencePlan,let context,let relay=startedRelay {
                    let foregroundProof=MacReadyAudioHandoffPolicy.permitsReferenceOpenPreflight(
                        confirmed:(context.receipt.referenceTransportOptimizationAuthorized ||
                                (source.resumeTime<=0.25 && context.receipt.referenceColdStartupAuthorized) ||
                                permitsReadyTransport(referencePlan)) &&
                            context.receipt.referenceStartupOwnerID==context.receipt.id && CACurrentMediaTime()-context.receipt.confirmedAt<=30,
                        ownerCurrent:context.isCurrentScope() && viewModel.map{context.owns(ownerID:$0.referencePlaybackOwnerID) &&
                            ActivePlaybackCoordinator.shared.isActive($0) && !$0.isStandbyPrewarm && !$0.isPictureInPictureActive}==true,
                        appActive:UIApplication.shared.applicationState == .active,wantsPlayback:viewModel?.wantsAutoplay==true)
                    let owners=SharedReferenceDASHPreparation.openAudioOwners(plan:referencePlan,scope:relay.scope,
                        attempt:.mobile(generation),foregroundProof:foregroundProof,chainClean:confirmedFailedDirectVideoURLs.isEmpty)
                    let securityOwner=context.securityOwner
                    let readyStartupAdmission=readyTransportStartupAdmission(referencePlan,context:context)
                    let foreground=MacReadyAudioHandoffPolicy.PendingForegroundAdmission(requiresPresentationReady:true,
                        retirementNotification:UIApplication.willResignActiveNotification)
                    if !owners.isEmpty,let reserved=relay.reserveOpenAudioInitializations(owners:owners,
                        isCurrentOwner:securityOwner,isCurrentAdmission:{
                            foreground.isCurrent && securityOwner() && readyStartupAdmission?() != false &&
                            referencePlan.scope.isCurrent() && referencePlan.networkSelection == .current() &&
                            MPVVideoOpenRangeHandoff.permitsPath(scope:referencePlan.scope,selection:referencePlan.networkSelection) &&
                            !PlaybackEnvironment.current.isLowPowerModeEnabled && !PlaybackEnvironment.current.isThermallyConstrained
                        },enabled:true) {
                        referenceAudioAdmission=(generation,foreground)
                        openAudioReservation=reserved
                        openAudioOwnerAuth = .init(securityOwner:securityOwner,startupAdmission:{
                            foreground.permitsConsumption && securityOwner() && readyStartupAdmission?() != false &&
                                referencePlan.scope.isCurrent() &&
                                referencePlan.networkSelection == .current() &&
                                referencePlan.manualManifest.map{PlayURLMediaExpiration.isReusable(expirationDate:$0.expiresAt)}==true &&
                                MPVVideoOpenRangeHandoff.permitsPath(scope:referencePlan.scope,selection:referencePlan.networkSelection)
                        })
                        openAudioPair=(relay,reserved)
                        referenceRound.log("openAudioReserved",round:referenceRound.roundNumber,extra:["reservedCount":owners.count])
                    }
                }else if MPVAudioStartupPrecheck.experimentalSingleOpenAudioEnabled,
                   let relay = startedRelay, let seed = audioOpenSeed,
                   relay.scope.accountScope == seed.accountScope,
                   audioProbePrefixBytes > 1, let audioStream = source.audioStream,
                   audioStream.codecs?.lowercased().hasPrefix("mp4a.") == true,
                   audioStream.id != nil, (audioStream.bandwidth ?? 0) > 0,
                   let initRange = audioStream.segmentBase?.initializationByteRange,
                   initRange.start == 0, initRange.endInclusive > 0, initRange.endInclusive < Int64(audioProbePrefixBytes)
                {
                    let declaredAudioStrings = Set([audioStream.baseURL] + (audioStream.backupURL ?? []))
                    let sourceContextScope = PlaybackSourceContextScope(
                        accountScope: seed.accountScope,
                        networkGeneration: seed.scope.networkGeneration)
                    let repID = MPVStableVideoRangeRelay.experimentalAudioRepresentationID(audioStream)
                    let openOwners: [MPVAudioRelayBindingExperiment.Owner] = Array(plan.runnableURLs.prefix(MPVAudioStartupPrecheck.maxConcurrency)).reduce(into: []) { acc, candidate in
                        guard !candidate.isPCDNOrMCDNURL,
                              BiliDeclaredMediaPolicy.acceptsRelay(candidate),
                              declaredAudioStrings.contains(candidate.absoluteString),
                              MPVVideoOpenRangeHandoff.signedURLHasReusableExpiry(candidate),
                              !acc.contains(where: { $0.relayScope.approvedURLs.first?.absoluteString == candidate.absoluteString })
                        else { return }
                        let audioScope = MPVStableVideoRangeRelayScope(
                            sessionID: relay.scope.sessionID,
                            accountScope: relay.scope.accountScope,
                            representationID: repID,
                            approvedURLs: [candidate],
                            isAutomaticSelection: true,
                            routeSummary: relay.scope.routeSummary)
                        acc.append(MPVAudioRelayBindingExperiment.Owner(
                            attempt: .mobile(generation),
                            seekEpoch: 0,
                            mediaBVID: seed.bvid,
                            cid: seed.cid,
                            sourceScope: sourceContextScope,
                            relayScope: audioScope,
                            selectedAudio: audioStream,
                            reusableUntil: seed.authorization.reusableUntil))
                    }
                    let ownerAuth: @Sendable () -> Bool = { seed.isSecurityOwnerCurrent() }
                    if !openOwners.isEmpty,
                       let reserved = relay.reserveOpenAudioInitializations(
                        owners: openOwners,
                        isCurrentOwner: ownerAuth,
                        isCurrentAdmission: {
                            ownerAuth() && (seed.foregroundGrant?.permits(bvid:seed.bvid,cid:seed.cid) ?? true)
                                && capturedScope.isCurrent() && MPVVideoOpenRangeHandoff.permitsPath(scope: capturedScope, selection: seed.selection)
                        },
                        enabled: true)
                    {
                        openAudioReservation = reserved
                        openAudioOwnerAuth = .init(securityOwner:ownerAuth,
                            startupAdmission:{ seed.foregroundGrant?.permits(bvid:seed.bvid,cid:seed.cid) ?? true })
                        openAudioPair = (relay, reserved)
                    }
                }
                if let referenceRound {
                    referenceAudioTask=referenceRound.beginAudio(openAudio:openAudioPair,overlapsVideoLoad:true)
                    guard referenceAudioTask != nil else{try failRetiredPreparationOwner()}
                }else{
                let roundBudget=MPVAudioStartupPrecheck.InitialRoundBudget(hasOpenReservation:openAudioPair != nil,
                    isInitialRound:true,allowsAggressiveBudget:false)
                let diagnosticProbePlan=SharedAudioTerminalEvidence.ProbePlan(owner:.mobile(generation),
                    admitted:Set(plan.runnableURLs),networkEpoch:capturedScope.networkGeneration)
                let primaryAudioHedgeDelayNs: UInt64 = {
                    guard plan.runnableURLs.count >= 2 else { return 0 }
                    let primaryHealth = PlaybackCDNRouteHealthStore.shared.summary(
                        host: plan.runnableURLs[0].host,
                        scope: capturedScope)
                    return MPVAudioStartupPrecheck.HedgeSchedulePolicy.hedgeDelayNanoseconds(
                        primaryURL: plan.runnableURLs[0],
                        secondaryURL: plan.runnableURLs[1],
                        primaryHealth: primaryHealth)
                }()
                audioPrecheckTask = Task.detached(priority: .userInitiated) {
                    var outcome=await MPVAudioStartupPrecheck.run(
                        runnableURLs: plan.runnableURLs,
                        knownFailedURLs: plan.knownFailedURLs,
                        initialRoundBudget: openAudioPair != nil ? roundBudget:nil,
                        firstByteEvidence: firstByteEvidence,
                        sameTrackBackupURLs: sameTrackBackupURLs,
                        scopeValidator: { capturedScope.isCurrent() },
                        preferDeferredPrimaryForOpenAudio: openAudioPair != nil,
                        primaryHedgeDelayNanoseconds: primaryAudioHedgeDelayNs,
                        probe: { candidateURL in
                            let index=plan.runnableURLs.firstIndex(of:candidateURL) ?? -1
                            let rawDeclared=[source.audioStream?.baseURL].compactMap{$0}+(source.audioStream?.backupURL ?? [])
                            if let openAudio=openAudioPair,
                               let observation=await openAudio.relay.runOpenAudioCandidate(openAudio.reservation,
                                    source:candidateURL,requiredBytes:audioProbePrefixBytes,deadlineAt:roundBudget.deadlineAt) {
                                audioRouteAudit.finish(candidateURL,disposition:observation.disposition,
                                    prefix:audioProbePrefixBytes,openInitialization:observation)
                                return observation.disposition
                            }
                            let trace=SharedAudioProbeTransportTrace(requested:candidateURL,rawDeclared:rawDeclared){[traceMetricsID=source.metricsID] fields in
                                var fields=fields
                                fields.merge(diagnosticProbePlan.fields(for:candidateURL)){_,new in new}
                                let message=fields.sorted(by:{$0.key<$1.key}).map{"\($0.key)=\($0.value)"}.joined(separator:" ")
                                Task(priority:.utility){@MainActor in
                                    SharedRelayMetrics.record(.manifestStage,metricsID:traceMetricsID,
                                        message:"audioProbeTransportV1 gen=\(generation) audioRound=1 candidateIndex=\(index) \(message)")
                                }
                            }
                            let delegate=SharedMediaProbeRedirectFence(transportTrace:trace,captureRejectedURL:candidateURL)
                            var req = MPVAudioStartupPrecheck.request(url: candidateURL, headers: probeHeaders, prefixBytes:audioProbePrefixBytes)
                            let retain=firstByteEvidence?.retentionCallback(for:sameTrackBackupURLs)
                            if retain != nil {req.httpShouldHandleCookies=false}
                            if openAudioPair != nil,!roundBudget.permitsOrdinaryProbe() {
                                let disposition:MPVAudioStartupPrecheck.ProbeDisposition = .unconfirmed
                                audioRouteAudit.finish(candidateURL,disposition:disposition,prefix:audioProbePrefixBytes)
                                return disposition
                            }
                            do {
                                let sample = try await PlaybackBoundedPrefixProbe.read(req,limit:audioProbePrefixBytes,requireExactPrefix:audioProbePrefixBytes>1,
                                    onVerifiedFirstByte:{firstByteEvidence?.record(candidateURL);trace.markStrictPrefixFirstByte()},onVerifiedPayload:retain,taskDelegate:delegate)
                                let denied=delegate.rejectedRedirectStatus(for:candidateURL)
                                trace.result(status:sample.response.statusCode,bytes:sample.count,error:nil,
                                    strictExactPrefixComplete:denied==nil && audioProbePrefixBytes>1 &&
                                        sample.count==audioProbePrefixBytes && sample.response.url?.absoluteString==candidateURL.absoluteString,
                                    confirmedRedirectDenied:denied != nil)
                                let disposition=denied.map{
                                    MPVAudioStartupPrecheck.ProbeDisposition.httpFailure(host:candidateURL.host?.lowercased() ?? "unknown",statusCode:$0)
                                } ?? MPVAudioStartupPrecheck.classify(
                                    response: sample.response,
                                    count: sample.count,
                                    requestedURL: candidateURL,
                                    requiredPrefixBytes: audioProbePrefixBytes)
                                audioRouteAudit.finish(candidateURL,disposition:disposition,
                                    response:sample.response,bytes:sample.count,prefix:audioProbePrefixBytes)
                                return disposition
                            } catch {
                                let denied=delegate.rejectedRedirectStatus(for:candidateURL)
                                trace.result(status:nil,bytes:nil,error:error,confirmedRedirectDenied:denied != nil)
                                let disposition=MPVAudioStartupPrecheck.classify(error:error,host:candidateURL.host,confirmedRedirectStatus:denied)
                                audioRouteAudit.finish(candidateURL,disposition:disposition,
                                    prefix:audioProbePrefixBytes,error:error)
                                return disposition
                            }
                        },
                        onTransportFailure: { host, reason in
                            guard !Task.isCancelled,
                                  capturedScope.isCurrent(),
                                  !capturedScope.isUnknown,
                                  NetworkPathSnapshot.shared.networkUnavailable != true
                            else { return }
                            MPVExternalAudioHostAvoidance.shared.markAvoided(
                                host: host,
                                scope: capturedScope,
                                reason: reason,
                                isConfirmedTransportFailure: true)
                        })
                    if !Task.isCancelled,capturedScope.isCurrent(),diagnosticProbePlan.admitted.count==plan.runnableURLs.count{outcome.diagnosticProbePlan=diagnosticProbePlan}
                    return outcome
                }
                }

            }

            // Mac ordinary audio probe runs for manual declared CDN as well;
            // only the actual automatic foreground proof can reserve single-open.
            if !referenceProgressive,let referenceRound,referenceAudioTask==nil {
                referenceAudioTask=referenceRound.beginAudio()
                guard referenceAudioTask != nil else{try failRetiredPreparationOwner()}
            }
            if let referenceRound,let relay=startedRelay {
                guard let task=referenceRound.beginVideo(relay) else{try failRetiredPreparationOwner()}
                relayStartTask=task
            }
            }
            var prepareDrainMs: Double?
            if MPVRuntimeDrainCoordinator.shared.activeDrainCount > 0 {
                let drainStart = CACurrentMediaTime()
                await MPVRuntimeDrainCoordinator.shared.waitForAllDrains()
                prepareDrainMs = (CACurrentMediaTime() - drainStart) * 1_000
                guard !Task.isCancelled, isCurrentGeneration(generation) else { return }
            }
            let forceHardwareDecode = capturedReferencePlan?.requiresHardwareDecode ?? PlayerSettings.shared.forceHardwareDecodeEnabled
            let bridge = ensureRuntimeBridge()
            let metalLayer = hostView.metalLayer
            let layerBox = RetainedMPVLayerBox(metalLayer)
            let widValue = Int64(Int(bitPattern: Unmanaged.passUnretained(metalLayer).toOpaque()))

            let initialStandbyTelemetry = pendingStandbyTakeTelemetry
            pendingStandbyTakeTelemetry = .init(takeState: .miss, missReason: "sameEngineReload")
            let initStart = CACurrentMediaTime()
            let prepareInitMs: Double
            let initOutcome: MPVRuntimeBridge.InitializeOutcome
            do {
                let screen = hostView.window?.windowScene?.screen ?? UIScreen.main
                let displayFPSOverride = MPVDisplaySyncPolicy.displayFPSOverride(
                    maximumFramesPerSecond: screen.maximumFramesPerSecond)
                if let syncOutcome = bridge.tryAdoptReadyStandbySynchronously(
                    widValue: widValue,
                    forceHardwareDecode: forceHardwareDecode,
                    displayFPSOverride: displayFPSOverride,
                    generation: generation)
                {
                    initOutcome = syncOutcome
                } else {
                    initOutcome = try await bridge.initializeIfNeeded(
                        layerBox: layerBox,
                        widValue: widValue,
                        forceHardwareDecode: forceHardwareDecode,
                        displayFPSOverride: displayFPSOverride,
                        generation: generation)
                }
                prepareInitMs = (CACurrentMediaTime() - initStart) * 1_000
            } catch {
                guard !(error is CancellationError), !Task.isCancelled, isCurrentGeneration(generation) else { return }
                hasFailedCurrentMedia = true
                lastErrorMessage = error.localizedDescription
                lastPlaybackFailureReason = HLSBridgeFailureReason(
                    layer: .local,
                    category: .decoderFailed,
                    statusCode: nil,
                    urlHost: primaryURL.host,
                    rangeDescription: nil,
                    underlyingDescription: error.localizedDescription)
                publishPlaybackState(.failed(error.localizedDescription))
                throw error
            }

            guard !Task.isCancelled, isCurrentGeneration(generation) else { return }

            let standbyAdopted = (initOutcome == .adoptedStandby)
            let standbyTakeState = initialStandbyTelemetry.takeState
            let standbyMissReason: String = {
                switch initOutcome {
                case .adoptedStandby:
                    return "none"
                case .standbyFallbackSurfaceChanged:
                    return "surfaceChanged"
                case .standbyFallbackInitFailed:
                    return "initFailed"
                case .reusedExistingSessionHandle:
                    return initialStandbyTelemetry.missReason == "none" ? "sameEngineReload" : initialStandbyTelemetry.missReason
                case .coldCreated:
                    return initialStandbyTelemetry.missReason
                }
            }()

            var resolvedPrimaryURLString = (constructorDeclaredDirectFallback ?? primaryURL).absoluteString
            var prepareRelayPreflightMs: Double?
            var relayDirectSkipLabel: String?
            var preloadedAudioOutcome: MPVAudioStartupPrecheck.Outcome?
            var didEarlyShortCircuitAudio = false
            var admittedLocalVideo:(url:URL,anchor:URL)?
            func revalidateLocalVideoBeforeAudioAdmission() throws -> Bool {
                guard let local=admittedLocalVideo,let oldRelay=startedRelay else{return true}
                let sameRelay=self.videoRangeRelay === oldRelay
                if SharedRelayStartupExecution.localVideoAnchorStillCurrent(admitted:local.anchor,
                    current:oldRelay.pinnedDeclaredVideoURL(for:local.url),sameRelay:sameRelay){return true}
                // Never touch a new relay attached by a replacement owner.
                guard sameRelay || self.videoRangeRelay==nil else{return false}
                let admission:SharedRelayStartupExecution.VideoRouteAdmission<Void>=SharedRelayStartupExecution.resolveVideo(
                    localURL:local.url,pinnedAnchor:nil,approvedURLs:oldRelay.scope.approvedURLs,
                    evidence:oldRelay.startCandidateEvidenceSnapshot(),excludedURLs:confirmedFailedDirectVideoURLs,
                    isAutomaticSelection:oldRelay.scope.isAutomaticSelection,
                    excludeBiliMCDN:SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN(),
                    ownerCurrent:preparationOwnerDisposition() == .current,cleanAlternate:{nil})
                guard case .direct(let declared)=admission else{try failRetiredPreparationOwner("startupLocalRelayRetired")}
                // A relay-bound initialization cannot authorize raw direct.
                // The exact ordinary audio URLs and their independent backup
                // probe lease still belong to this same precheck.
                _=openAudioReservation?.freeze(deferredWinner:nil)
                openAudioReservation=nil;openAudioOwnerAuth=nil
                oldRelay.stop()
                if self.videoRangeRelay === oldRelay{self.videoRangeRelay=nil}
                admittedLocalVideo=nil
                resolvedPrimaryURLString=declared.absoluteString;attemptedDirectVideoURL=declared
                try validateAdmittedVideoSource(declared)
                return true
            }

            if Self.shouldExecuteReferenceDASHRound(
                hasReferenceRound: referenceRound != nil,
                isReferenceProgressive: referenceProgressive
            ), let initial=referenceRound,let context,let ownerPlayer=viewModel,
               let fence=ownerPlayer.referenceOwnerFence(for:self,tracksPlaybackIntent:false) {
                let initialColdProof=source.resumeTime<=0.25 && context.receipt.referenceColdStartupAuthorized
                let ownerCurrent:@MainActor @Sendable(MacDeclaredPlaybackPlan)->Bool={[weak self,weak ownerPlayer,weak context] plan in
                    guard let self,let ownerPlayer,let context,self.referencePlaybackContext===context,
                          self.isCurrentGeneration(generation),!Task.isCancelled,
                          ownerPlayer.referenceOwnerFenceIsCurrent(fence,for:self),context.isCurrentScope(),
                          MacEarlyAudioRefreshOwnership.matchesPlanIdentity(context.currentPlan,plan,compatibility:plan.usesAudioCompatibilityFallback)
                    else{return false}
                    return true
                }
                do{
                    let executionOutcome=try await initial.executeAllowingAudioOverlap(recovery:context.recoveryOwner,
                        initialDirectURL:startedRelay==nil ? constructorDeclaredDirectFallback:nil,
                        initialExcludedVideo:confirmedFailedDirectVideoURLs,relaySessionID:earlyClaim?.relaySessionID ?? "\(source.metricsID)-\(generation)",metricsID:source.metricsID,
                        deadline:earlyClaim?.deadline ?? (tapPrepareStartedAt+Double(MPVStableVideoRangeRelayPolicy.preflightTimeoutNanoseconds)/1_000_000_000),
                        ownerCurrent:ownerCurrent,foregroundProof:{
                            initialColdProof && context.isCurrentScope() && CACurrentMediaTime()-context.receipt.confirmedAt<=30 &&
                                UIApplication.shared.applicationState == .active && ownerPlayer.wantsAutoplay && !ownerPlayer.isPictureInPictureActive
                        },securityOwner:context.securityOwner,nativeOwner:{relay in
                            .init(mediaOwnerID:initial.mediaID.uuidString,attempt:.mobile(generation),relayScope:relay.scope,
                                seekEpoch:self.currentSeekFenceGeneration,resumeTime:referenceEffectiveSource.resumeTime,paused:!ownerPlayer.wantsAutoplay)
                        },onPlanCommit:{old,next in
                            guard ownerCurrent(old),let updated=context.commitRecoveredPlan(next,expected:old,
                                ownerID:ownerPlayer.referencePlaybackOwnerID,base:referenceEffectiveSource,apply:{candidate in
                                    ownerPlayer.commitReferenceRecoveredSource(expected:referenceEffectiveSource,replacement:candidate,
                                        fence:fence,engine:self)
                                }) else{return false}
                            referenceEffectiveSource=updated;self.source=updated;capturedReferencePlan=next
                            openAudioReservation=nil;openAudioOwnerAuth=nil;admittedVideoSeed=nil
                            return true
                        },onRound:{round in
                            if earlyClaim != nil{earlyReservation?.replaceOwnedRound(round)}
                            referenceRound=round
                        },onRelay:{relay in
                            startedRelay=relay;self.videoRangeRelay=relay
                        },onVideoFailures:{failed in
                            self.confirmedFailedDirectVideoURLs.formUnion(failed)
                        })
                    switch executionOutcome {
                    case .prepared(let prepared):
                        guard ownerCurrent(prepared.owner.plan),!Task.isCancelled else{prepared.owner.retire();return}
                        referencePrepared=prepared;referenceRound=prepared.owner
                        referenceAudioTask=prepared.owner.audioTask;referenceAudioResult=prepared.audio
                        referenceSelection=prepared.selection
                        startedRelay=prepared.relay;self.videoRangeRelay=prepared.relay
                        if let anchor=prepared.anchor{admittedLocalVideo=(prepared.selection.video,anchor);attemptedDirectVideoURL=nil}
                        else{admittedLocalVideo=nil;attemptedDirectVideoURL=prepared.selection.video}
                        resolvedPrimaryURLString=prepared.selection.video.absoluteString
                        prepareRelayPreflightMs=prepared.videoElapsedMs
                    case .videoReadyAwaitingAudio(let videoReady):
                        guard ownerCurrent(videoReady.owner.plan),!Task.isCancelled else{videoReady.owner.retire();return}
                        referenceVideoReady=videoReady;referenceRound=videoReady.owner
                        referenceAudioTask=videoReady.audioTask
                        startedRelay=videoReady.relay;self.videoRangeRelay=videoReady.relay
                        if let anchor=videoReady.anchor{admittedLocalVideo=(videoReady.video,anchor);attemptedDirectVideoURL=nil}
                        else{admittedLocalVideo=nil;attemptedDirectVideoURL=videoReady.video}
                        resolvedPrimaryURLString=videoReady.video.absoluteString
                        prepareRelayPreflightMs=videoReady.videoElapsedMs
                    }
                }catch let failure as SharedReferenceDASHPreparation.Failure {
                    guard isCurrentGeneration(generation),!Task.isCancelled else{return}
                    switch failure {
                    case .audioTerminal(let reason,_,let receipt):
                        try failAudioPreparation(reason,outcome:nil,receipt:receipt)
                    case .videoTerminal(let reason,_,let transient,let status):
                        let message=transient ? "当前线路暂不可用，请重试":"当前已声明视频线路不可用"
                        hasFailedCurrentMedia=true;lastErrorMessage=message
                        lastPlaybackFailureReason=HLSBridgeFailureReason(layer:.remoteRange,category:.openFailureUnknownTrack,
                            statusCode:status,urlHost:nil,rangeDescription:nil,underlyingDescription:reason)
                        publishPlaybackState(.failed(message));throw PlayerEngineError.unsupportedMedia
                    case .ownerRetired:try failRetiredPreparationOwner("referenceOwnerRetired")
                    case .noVideoDeclaration:throw PlayerEngineError.unsupportedMedia
                    }
                }
            }else if Self.shouldExecuteReferenceDASHRound(
                hasReferenceRound: referenceRound != nil,
                isReferenceProgressive: referenceProgressive
            ){
                try failRetiredPreparationOwner("referencePresentationOwnerMissing")
            }
            if referenceRound==nil,let relay = startedRelay, let relayTask = relayStartTask {
                let relayOutcome: (url: URL?, elapsedMs: Double)?
                let joined = await SharedRelayStartupExecution.collect(video:relayTask,audio:audioPrecheckTask,
                    boundary:.videoAdmissionFirst,stopOwnedVideo:{relay.stop()},onEarlyAudio:{outcome in
                        SharedRelayStartupExecution.shouldResolveEarlyAudio(videoJoinStarted:false,
                            evidence:outcome.noUsableAudioThisAttempt ? .currentAttemptTerminal:.notTerminal)
                            ? .retireOwnedVideo : .wait
                    })
                switch joined {
                case .video(let result,let audio):
                    relayOutcome=(result.url,result.elapsedMs)
                    preloadedAudioOutcome=audio
                    // If the video decision retires this attempt before the
                    // later audio join, dispose any already returned lease.
                    precheckLease=audio?.backupProbeLease
                case .earlyAudio(let audio):
                    relayOutcome=nil
                    preloadedAudioOutcome=audio
                    didEarlyShortCircuitAudio=true
                case .cancelled:
                    return
                }
                if didEarlyShortCircuitAudio {
                    if self.videoRangeRelay === relay { self.videoRangeRelay = nil }
                } else if let relayOutcome {
                    prepareRelayPreflightMs = relayOutcome.elapsedMs
                    guard !Task.isCancelled, isCurrentGeneration(generation) else { return }
                    // A locally retired optimization may continue through ordinary
                    // current signed routes. An obsolete account/media cannot.
                    try validateAdmittedVideoSource(relayOutcome.url.flatMap{relay.pinnedDeclaredVideoURL(for:$0)} ?? primaryURL)
                    let preflightEvidence = relay.startCandidateEvidenceSnapshot()
                    let preflightScopeCurrent = preparationOwnerDisposition() == .current
                    if relay.scope.isAutomaticSelection && preflightScopeCurrent && !audioRecoveryScope.isUnknown,
                       NetworkPathSnapshot.shared.networkUnavailable != true {
                        for entry in preflightEvidence.values where entry.disposition == .confirmedUnplayable && entry.reason == "disallowedRedirect" {
                            MPVVideoRedirectHostAvoidance.shared.markAvoided(host: entry.url.host, scope: audioRecoveryScope, ttl: 180)
                        }
                    }
                    let evidence=preflightEvidence
                    let failedURLs=Set(evidence.values.filter{$0.disposition == .confirmedUnplayable}.map(\.url))
                    if relayOutcome.url==nil,relay.scope.isAutomaticSelection,preflightScopeCurrent {
                        confirmedFailedDirectVideoURLs.formUnion(failedURLs)
                        if !audioRecoveryScope.isUnknown,NetworkPathSnapshot.shared.networkUnavailable != true {
                            for entry in evidence.values where entry.disposition == .confirmedUnplayable && entry.reason == "disallowedRedirect" {
                                PlaybackCDNRouteHealthStore.shared.record(url:entry.url,scope:audioRecoveryScope,succeeded:false,
                                    isStartup:true,slowStartup:false,startupMilliseconds:entry.elapsedMilliseconds,
                                    nativeVideoLegToFirstObservedBodyMilliseconds:nil)
                            }
                        }
                    }
                    let pinnedVideoAnchor=relayOutcome.url.flatMap{relay.pinnedDeclaredVideoURL(for:$0)}
                    let admission:SharedRelayStartupExecution.VideoRouteAdmission<PlayVariant> = SharedRelayStartupExecution.resolveVideo(
                        localURL:relayOutcome.url,pinnedAnchor:pinnedVideoAnchor,
                        approvedURLs:relay.scope.approvedURLs,evidence:evidence,excludedURLs:confirmedFailedDirectVideoURLs,
                        isAutomaticSelection:relay.scope.isAutomaticSelection,
                        excludeBiliMCDN:SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN(),
                        ownerCurrent:preflightScopeCurrent && !Task.isCancelled && isCurrentGeneration(generation),
                        cleanAlternate:{
                            guard let variant=redirectTrapCleanAlternativeProvider?(),let candidate=variant.videoURL else{return nil}
                            return .init(payload:variant,url:candidate)
                        })
                    // A video-terminal/alternate result may arrive before
                    // audio. Retire only the owned current audio round before
                    // publishing the failure (which may start a replacement
                    // owner synchronously). The later defer is idempotent.
                    switch admission {
                    case .ready(let local):
                        guard let pinnedVideoAnchor else{try failRetiredPreparationOwner()}
                        admittedLocalVideo=(local,pinnedVideoAnchor)
                        resolvedPrimaryURLString=local.absoluteString
                        attemptedDirectVideoURL=nil
                    case .direct(let candidate):
                        // The raw direct route does not own the failed listener,
                        // but an existing audio initialization reservation may
                        // still use its bounded producer. Preserve the prior
                        // valid pair-wait ONLY for that exact bound audio.
                        if openAudioReservation != nil,preloadedAudioOutcome==nil,let ownedAudio=audioPrecheckTask {
                            let outcome=await withTaskCancellationHandler{await ownedAudio.value}onCancel:{ownedAudio.cancel()}
                            preloadedAudioOutcome=outcome;precheckLease=outcome.backupProbeLease
                            guard try ensureOwnerCurrent() else { return }
                        }
                        relay.stop()
                        if self.videoRangeRelay === relay {self.videoRangeRelay=nil}
                        try validateAdmittedVideoSource(candidate)
                        resolvedPrimaryURLString=candidate.absoluteString
                        attemptedDirectVideoURL=candidate
                        if candidate != primaryURL {
                            relayDirectSkipLabel="\(MPVDeclaredAutoRoutePlan.hostOnlyLabel(primaryURL.host))->\(MPVDeclaredAutoRoutePlan.hostOnlyLabel(candidate.host))"
                        }
                    case .sameQualityAlternate(_,let proof,let skippedDirect):
                        retireUnsubmittedAudioPreparation()
                        relay.stop()
                        if self.videoRangeRelay === relay {self.videoRangeRelay=nil}
                        let message=proof == .redirectTrap ? "当前首选线路重定向不符合播放策略，尝试同清晰度其他编码" :
                            "当前已声明视频线路不可用，尝试同清晰度其他编码"
                        hasFailedCurrentMedia=true;lastErrorMessage=message
                        lastPlaybackFailureReason=HLSBridgeFailureReason(layer:.remoteRange,category:.openFailureUnknownTrack,
                            statusCode:evidence[relay.scope.approvedURLs.first ?? primaryURL]?.statusCode,urlHost:nil,
                            rangeDescription:nil,underlyingDescription:proof.recoveryReason)
                        PlayerMetricsLog.record(.manifestStage,metricsID:source.metricsID,title:source.title,
                            message:"relayDirectSkipTrap reason=\(proof.rawValue) mcdn=\(skippedDirect == nil ? "none" : "unverified") decision=sameQualityCleanAlternate failedCount=\(failedURLs.count)")
                        publishPlaybackState(.failed(message));throw PlayerEngineError.unsupportedMedia
                    case .terminal(let terminal):
                        retireUnsubmittedAudioPreparation()
                        relay.stop()
                        if self.videoRangeRelay === relay {self.videoRangeRelay=nil}
                        let rejectedPrimary=terminal.primary ?? primaryURL
                        let failureInfo=terminal.rejection
                        let failureCategory:HLSBridgeRemoteFailureCategory=failureInfo?.statusCode.map{
                            HLSBridgeRemoteFailure.httpStatus($0,url:rejectedPrimary,range:nil).reason.category
                        } ?? .network
                        let message=terminal.hasCurrentTransient ? "当前线路暂不可用，请重试" :
                            (terminal.hasCurrentConfirmedCoverage ? "当前播放节点不可用（\(terminal.reason)），已跳过盲重连" :
                                "没有通过当前线路校验的可用地址（\(terminal.reason)）")
                        hasFailedCurrentMedia=true;lastErrorMessage=message
                        lastPlaybackFailureReason=HLSBridgeFailureReason(layer:.remoteRange,category:failureCategory,
                            statusCode:failureInfo?.statusCode,urlHost:rejectedPrimary.host,rangeDescription:nil,
                            underlyingDescription:terminal.reason)
                        PlayerMetricsLog.record(.manifestStage,metricsID:source.metricsID,title:source.title,
                            message:"relayDirectSkip=\(MPVDeclaredAutoRoutePlan.hostOnlyLabel(rejectedPrimary.host))->none failedCount=\(terminal.confirmedFailures.count) reason=\(terminal.reason)"
                                + (failureInfo?.statusCode.map{" status=\($0)"} ?? ""))
                        publishPlaybackState(.failed(message));throw PlayerEngineError.unsupportedMedia
                    case .stale:
                        retireUnsubmittedAudioPreparation()
                        relay.stop()
                        if self.videoRangeRelay === relay {self.videoRangeRelay=nil}
                        guard !Task.isCancelled,isCurrentGeneration(generation) else{return}
                        try failRetiredPreparationOwner()
                    }
                }
            } else if referenceRound==nil {
                attemptedDirectVideoURL = constructorDeclaredDirectFallback ?? primaryURL
            }

            guard !Task.isCancelled, isCurrentGeneration(generation) else { return }

            let headers = Self.mediaHTTPHeaderConfiguration(
                referer: source.referer,
                httpHeaders: source.httpHeaders)
            let effectiveAudio = resolvedMPVAudioState()
            let resolvedAudioFiles: [String]
            let fallbackAudioURLStrings: [String]?
            var deferredInitialPrimary: String?
            var audioAttemptReceipt:SharedAudioAttemptReceipt?
            var mobileLocalAudio: MobileExperimentalAudioAttachment?
            func failAudioPreparation(_ recoveryReason:SharedRelayStartupExecution.AudioRecoveryReason,
                outcome:MPVAudioStartupPrecheck.Outcome?,receipt:SharedAudioAttemptReceipt?) throws -> Never {
                isWaitingForExternalAudio = false
                isWaitingForInitialExternalAudioOpen = false
                externalAudioWaitDeadline = nil
                hasFailedCurrentMedia = true
                isMPVPaused = true
                wantsPlayback = false
                if NetworkPathSnapshot.shared.networkUnavailable == true {
                    // Never fall through silently with empty audio while offline;
                    // throw a typed offline failure so handlePlaybackError freezes & auto-reconnects.
                    let offlineMessage = "当前网络不可用，请检查网络后重试"
                    lastErrorMessage = offlineMessage
                    lastPlaybackFailureReason = HLSBridgeFailureReason(
                        layer: .local,
                        category: .network,
                        statusCode: nil,
                        urlHost: outcome?.lastFailedAudioHost,
                        rangeDescription: nil,
                        underlyingDescription: "offlineAudioUnavailable")
                    publishPlaybackState(.failed(offlineMessage))
                    throw NSError(
                        domain: "cc.bili.mpv.audio",
                        code: NSURLErrorNotConnectedToInternet,
                        userInfo: [NSLocalizedDescriptionKey: offlineMessage])
                }
                lastErrorMessage = DASHAudioRecovery.exhausted
                lastPlaybackFailureReason = HLSBridgeFailureReason(
                    layer: .local,
                    category: .externalAudioExhausted,
                    statusCode: outcome?.lastFailedStatusCode,
                    urlHost: outcome?.lastFailedAudioHost,
                    rangeDescription: nil,
                    underlyingDescription: recoveryReason == .transientUnavailable ? "externalAudioPrecheckTransientUnavailable" :
                        (recoveryReason == .confirmedExhausted ? "externalAudioPrecheckConfirmedExhausted" : "externalAudioPrecheckNoAdmissibleCandidate"),
                    audioAttemptReceipt:receipt)
                publishPlaybackState(.failed(DASHAudioRecovery.exhausted))
                throw NSError(
                    domain: "cc.bili.mpv.audio",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: DASHAudioRecovery.exhausted])
            }
            if referenceProgressive {
                guard preparationOwnerDisposition() == .current,let selected=referenceSelection else{try failRetiredPreparationOwner()}
                resolvedPrimaryURLString=selected.video.absoluteString
                resolvedAudioFiles=[];fallbackAudioURLStrings=nil;deferredInitialPrimary=nil
            }else if let videoReady=referenceVideoReady {
                guard preparationOwnerDisposition() == .current else{try failRetiredPreparationOwner()}
                resolvedPrimaryURLString=videoReady.video.absoluteString
                resolvedAudioFiles=[];fallbackAudioURLStrings=nil;deferredInitialPrimary=nil
            }else if let prepared=referencePrepared {
                let selected=prepared.selection
                let outcome=prepared.audio.outcome
                audioAttemptReceipt=prepared.receipt;precheckLease=outcome.backupProbeLease
                resolvedPrimaryURLString=selected.video.absoluteString
                resolvedAudioFiles=selected.audioFiles.map(\.absoluteString)
                fallbackAudioURLStrings=selected.fallbackAudio?.map(\.absoluteString)
                deferredInitialPrimary=selected.deferredInitialPrimary?.absoluteString
                if let reservation=prepared.audio.openAudioReservation,let proof=prepared.audio.openAudioProof,
                   let winner=selected.deferredInitialPrimary,let relay=prepared.relay,self.videoRangeRelay===relay,
                   let auth=openAudioOwnerAuth,!prepared.receipt.exactFailedURLs.contains(winner),
                   MacReadyAudioHandoffPolicy.permitsVideoForAudioRelay(videoURL:selected.video,relay:relay,in:prepared.owner.plan.videoCandidates),
                   authorizeOrDeferReferenceAudioPublication(generation:generation,context:context,plan:prepared.owner.plan,
                       readyTransportAuthorized:permitsReadyTransport(prepared.owner.plan),auth:auth),
                   relay.publishOpenAudioInitialization(reservation,proof:proof,winner:winner,receipt:prepared.receipt) {
                    mobileLocalAudio=MobileExperimentalAudioAttachment(relay:relay,owner:proof.owner,raw:winner,authorization:auth)
                }else {
                    prepared.audio.openAudioProof?.discard()
                    retireReferenceAudioAdmission()
                    if prepared.anchor == nil, let relay=prepared.relay, self.videoRangeRelay === relay {
                        relay.stop(); self.videoRangeRelay = nil; startedRelay = nil
                    }
                }
                openAudioReservation=nil
                PlayerMetricsLog.record(.manifestStage,metricsID:source.metricsID,title:source.title,
                    message:"referencePreparationAdmission=submit gen=\(generation) audioRound=\(prepared.owner.roundNumber) readyClaim=\(permitsReadyTransport(prepared.owner.plan) ? 1:0) localAudio=\(mobileLocalAudio != nil ? 1:0)")
            }else if audioPrecheckTask != nil {
                let outcome: MPVAudioStartupPrecheck.Outcome
                if let preloadedAudioOutcome {
                    outcome = preloadedAudioOutcome
                } else if let audioPrecheckTask {
                    outcome = await withTaskCancellationHandler {
                        await audioPrecheckTask.value
                    } onCancel: {
                        audioPrecheckTask.cancel()
                    }
                }else{throw CancellationError()}
                precheckLease = outcome.backupProbeLease
                guard try ensureOwnerCurrent() else { return }
                guard try revalidateLocalVideoBeforeAudioAdmission() else{return}
                PlayerMetricsLog.record(
                    .manifestStage, metricsID: source.metricsID, title: source.title,
                    message: "audioPrecheck prefixBytes=\(audioProbePrefixBytes) selection=\(outcome.allConfirmedUnavailable ? "exhausted" : (outcome.deferredInitialPrimary != nil ? "deferredInitialPrimary" : (outcome.audioFiles.isEmpty ? "deferred" : (outcome.lastFailureReason=="initializerUnconfirmedLegacySync" ? "legacySync":"sync")))) elapsedMs=\(String(format: "%.1f", outcome.elapsedMs)) skippedDead=\(outcome.skippedDeadCount) probed=\(outcome.probedCount) winner=\((outcome.deferredInitialPrimary ?? outcome.audioFiles.first).map { MPVDeclaredAutoRoutePlan.hostOnlyLabel($0) } ?? "none") fallbackCount=\(outcome.fallbackAudio?.count ?? 0) exhausted=\(outcome.allConfirmedUnavailable ? 1 : 0) scopeCurrent=1 earlyShortCircuit=\(didEarlyShortCircuitAudio ? 1 : 0)" + (openAudioReservation != nil ? audioCandidatePlan.map { " openRoutes=\(audioRouteAudit.snapshot(runnable:$0.runnableURLs,knownFailed:$0.knownFailedURLs))" } ?? "" : ""))
                if let plan=audioCandidatePlan {
                    let prior=previousExactAudioFailures.intersection(plan.knownFailedURLs)
                    audioAttemptReceipt = .init(admitted:plan.runnableURLs,scopedExcluded:plan.knownFailedURLs,
                        confirmed:outcome.confirmedFailedURLs.union(prior),redirects:outcome.confirmedRedirectFailures,
                        unconfirmed:outcome.unconfirmedProbeURLs,diagnosticProbePlan:outcome.diagnosticProbePlan)
                }
                guard let selectedVideo=URL(string:resolvedPrimaryURLString) else{throw PlayerEngineError.unsupportedMedia}
                let preparation=SharedRelayStartupExecution.admitPreparation(video:selectedVideo,
                    ownerCurrent:preparationOwnerDisposition() == .current,audio:.prechecked(outcome,receipt:audioAttemptReceipt))
                PlayerMetricsLog.record(.manifestStage,metricsID:source.metricsID,title:source.title,
                    message:"preparationAdmission=\(preparation.diagnosticLabel) gen=\(generation)")
                if case .stale=preparation {
                    guard !Task.isCancelled,isCurrentGeneration(generation) else{return}
                    try failRetiredPreparationOwner()
                }
                guard try ensureOwnerCurrent() else { return }
                if audioCandidatePlan != nil,!audioRecoveryScope.isUnknown,NetworkPathSnapshot.shared.networkUnavailable != true {
                    for redirected in outcome.confirmedRedirectFailures {
                        MPVExternalAudioHostAvoidance.shared.markAvoided(host:redirected.host,scope:audioRecoveryScope,reason:"redirectDenied302",isConfirmedTransportFailure:false,ttl:180)
                    }
                }
                if case .recoverAudio(let recoveryReason)=preparation {
                    if let plan=audioCandidatePlan {
                        PlayerMetricsLog.record(.manifestStage,metricsID:source.metricsID,title:source.title,
                            message:"audioPrecheckExhausted gen=\(generation) transientCount=\(outcome.transientUnavailableURLs.count) audioID=\(source.audioStream?.id ?? -1) audioBandwidth=\(source.audioStream?.bandwidth ?? -1) routes=\(audioRouteAudit.snapshot(runnable:plan.runnableURLs,knownFailed:plan.knownFailedURLs))")
                    }
                    try failAudioPreparation(recoveryReason,outcome:outcome,receipt:audioAttemptReceipt)
                }
                guard case .submit(let selected)=preparation else{return}
                resolvedPrimaryURLString=selected.video.absoluteString
                resolvedAudioFiles = selected.audioFiles.map(\.absoluteString)
                fallbackAudioURLStrings = selected.fallbackAudio?.map(\.absoluteString)
                deferredInitialPrimary = selected.deferredInitialPrimary?.absoluteString
                if let reservation = openAudioReservation {
                    var published = false
                    let rawWinnerURL = deferredInitialPrimary.flatMap(URL.init(string:))
                    let winningProof = reservation.freeze(deferredWinner: deferredInitialPrimary)
                    if let proof = winningProof, let winnerURL = rawWinnerURL,
                       let relay = startedRelay, self.videoRangeRelay === relay,
                       let receipt = audioAttemptReceipt, !receipt.exactFailedURLs.contains(winnerURL)
                    {
                        published = relay.publishOpenAudioInitialization(
                            reservation, proof: proof, winner: winnerURL, receipt: receipt)
                        if published {
                            let auth = openAudioOwnerAuth ?? .init(securityOwner:{ false },startupAdmission:{ false })
                            mobileLocalAudio = MobileExperimentalAudioAttachment(
                                relay: relay, owner: proof.owner, raw: winnerURL, authorization: auth)
                        }
                    } else {
                        winningProof?.discard()
                    }
                    let winningIndex = winningProof.flatMap { reservation.candidateIndex(for: $0.source) } ?? -1
                    PlayerMetricsLog.record(
                        .manifestStage, metricsID: source.metricsID, title: source.title,
                        message: "audioSingleOpenInitializerV1 gen=\(generation) winnerProof=\(winningProof != nil ? 1 : 0) published=\(published ? 1 : 0) candidateIndex=\(winningIndex) reservedCount=\(reservation.slots.count) initializerBytes=\(winningProof?.receivedInitializationBytes ?? 0)")
                    openAudioReservation = nil
                }
            } else {
                if admittedLocalVideo != nil {
                    guard try ensureOwnerCurrent() else { return }
                    guard try revalidateLocalVideoBeforeAudioAdmission() else{return}
                }
                // Manual CDN, local/offline file://, or non-eligible audio URL:
                // preserve exact original `audioFiles` and non-nil `fallbackAudio` sentinel so
                // `EngineRuntime` verifies the exact track instead of hanging on `isWaitingForExternalAudio`.
                let fallback:[URL]?
                if !manualRecoveryTracks.isEmpty {
                    let primaryAudioSet=Set(audioFiles)
                    var fallbackSeen=Set<String>()
                    fallback=manualRecoveryTracks.flatMap(\.urls).filter {
                        !primaryAudioSet.contains($0.absoluteString) && fallbackSeen.insert($0.absoluteString).inserted
                    }
                } else {fallback=nil}
                guard let selectedVideo=URL(string:resolvedPrimaryURLString) else{throw PlayerEngineError.unsupportedMedia}
                let preparation=SharedRelayStartupExecution.admitPreparation(video:selectedVideo,
                    ownerCurrent:!Task.isCancelled && isCurrentGeneration(generation),
                    audio:.direct(files:isAudioOnly ? [] : source.audioURL.map{[$0]} ?? [],fallback:fallback,
                        expectsExternalAudio:source.audioStream != nil && !isAudioOnly && !source.isLiveStream && !primaryURL.isFileURL))
                if case .recoverAudio(let recoveryReason)=preparation {
                    PlayerMetricsLog.record(.manifestStage,metricsID:source.metricsID,title:source.title,
                        message:"preparationAdmission=\(preparation.diagnosticLabel) gen=\(generation)")
                    try failAudioPreparation(recoveryReason,outcome:nil,receipt:nil)
                }
                guard case .submit(let selected)=preparation else{return}
                resolvedPrimaryURLString=selected.video.absoluteString
                resolvedAudioFiles=selected.audioFiles.map(\.absoluteString)
                fallbackAudioURLStrings=selected.fallbackAudio?.map(\.absoluteString)
            }
            // Final URL admission: a policy change while awaiting precheck must not start blocked routes.
            let submittedURLs=[resolvedPrimaryURLString]+resolvedAudioFiles+(fallbackAudioURLStrings ?? [])+[deferredInitialPrimary].compactMap{$0}
            guard submittedURLs.compactMap(URL.init(string:)).allSatisfy({ SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0) }) else {
                throw PlayerEngineError.unsupportedMedia
            }
            // Exact 1-to-1 invariant with EngineRuntime.loadMedia (`audioRecoveryURL = (request.fallbackAudio == nil && deferred == nil) ? nil : ...`).
            let awaitingOverlappedAudio = (referenceVideoReady != nil)
            let hasExternalAudioToVerify = awaitingOverlappedAudio || (fallbackAudioURLStrings != nil || deferredInitialPrimary != nil)
            isWaitingForExternalAudio = hasExternalAudioToVerify
            isWaitingForInitialExternalAudioOpen = awaitingOverlappedAudio || (deferredInitialPrimary != nil)
            audioReceiptContext = (audioAttemptReceipt != nil || awaitingOverlappedAudio) ? (generation,audioRecoveryScope,capturedAudioProbeContextToken,
                .init(generation:generation,seekEpoch:currentSeekFenceGeneration)) : nil
            let committedReferenceResume: Double
            if let context, !context.receipt.initialHistorySourceCommitted {
                committedReferenceResume = context.receipt.commitInitialResumeTarget()
            } else {
                committedReferenceResume = source.resumeTime
            }
            let actualReferenceResumeTime = viewModel?.validatedReferenceHistoryResumeTime(committedReferenceResume) ?? committedReferenceResume
            if actualReferenceResumeTime != source.resumeTime {
                let wasColdPosition = source.resumeTime <= 0.25
                self.source = source.withResumeTime(actualReferenceResumeTime, preservingInitialDiagnostic: true)
                viewModel?.syncCommittedReferenceResumeTime(actualReferenceResumeTime)
                #if !targetEnvironment(simulator)
                if wasColdPosition, actualReferenceResumeTime > 0.25,
                   let intent = source.startupTapIntent, let attempt = tapAttempt {
                    if let token = StartupTapMeasurementLedger.shared.markResumeStartPositionCohort(
                        intent, attempt: attempt, targetSeconds: actualReferenceResumeTime)
                    {
                        resumeFrameObservation = (generation, token)
                    }
                    tapAttempt = nil
                    tapPresentationGate?.invalidate()
                    tapPresentationGate = nil
                }
                #endif
            }
            let request = MPVLoadRequest(
                primaryURL: resolvedPrimaryURLString,
                directVideoOpenCandidate: attemptedDirectVideoURL.flatMap { candidate in
                    guard source.usesAutomaticCDNSelection, !source.isLiveStream, !isAudioOnly,
                          candidate.absoluteString == resolvedPrimaryURLString,
                          SameRepresentationRouteCandidateSelector.declaresExactVideoURL(candidate, stream: referenceEffectiveSource.videoStream)
                    else { return nil }
                    return candidate
                },
                audioFiles: resolvedAudioFiles,
                fallbackAudio: fallbackAudioURLStrings,
                deferredInitialPrimary: deferredInitialPrimary,
                awaitingOverlappedAudio: awaitingOverlappedAudio,
                mobileLocalAudio: mobileLocalAudio,
                backupProbeLease: precheckLease,
                outerAudioBudgetSeconds: source.dynamicRange.isHDR ? 17.0 : 6.7,
                audioRecoveryScope: audioRecoveryScope,
                audioAttemptReceipt:audioAttemptReceipt,
                referenceRetainedAudioPlan: {
                    guard let context,let plan=capturedReferencePlan,referencePrepared != nil,
                          MacRetainedAudioCompatibilityPolicy.allowsRecoveryRound(refreshAttempts:context.recoveryOwner.refreshAttempts,
                            compatibilityAttempts:context.recoveryOwner.compatibilityHistory.attempts,automatic:plan.networkSelection.isAutomatic,
                            usesCompatibility:plan.usesAudioCompatibilityFallback),
                          source.resumeTime<=0.25,!isAudioOnly,!source.isLiveStream else{return nil}
                    return plan
                }(),
                recoveryHeaders: Self.buildHTTPHeaderConfiguration(referer: "https://www.bilibili.com/",
                    httpHeaders: DASHAudioRecovery.mediaHeaders(referenceEffectiveSource.httpHeaders)),
                headers: headers,
                resumeTime: actualReferenceResumeTime,
                resumeAuthorization: viewModel?.takeReferenceNativeInitialAuthorization(),
                onResumeTargetRejected: { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self, self.isCurrentGeneration(generation) else { return }
                        self.viewModel?.rejectReferenceNativeInitialTarget(actualReferenceResumeTime)
                        self.cachedCurrentTime = 0
                    }
                },
                isVideoEnabled: !isAudioOnly && !isVideoSurfaceSuspendedForBackgroundPlayback,
                forceHardwareDecode: forceHardwareDecode,
                playbackRate: currentRate,
                volumePercent: effectiveAudio.volumePercent,
                isMuted: effectiveAudio.isMuted,
                aspect: Self.videoAspectConfiguration(for: videoGravity),
                generation: generation)

            let currentDrawableSize = hostView.currentDrawablePixelSize
            if MPVSurfaceResizePolicy.isValidDrawableSize(currentDrawableSize) {
                lastReconfiguredDrawableSize = currentDrawableSize
                pendingSurfaceResizeReconfig = false
            }

            if MPVStartupMilestones.shouldCapture(
                diagnosticsEnabled: UserDefaults.standard.bool(forKey: LibraryStore.playerPerformanceOverlayEnabledKey),
                isAudioOnly: isAudioOnly, isLiveStream: source.isLiveStream)
            {
                startupMilestones = MPVStartupMilestones(
                    loadSubmittedAt: CACurrentMediaTime(),
                    attemptID: MPVStartupMilestones.makeOpaqueAttemptID(),
                    logicalSessionID: source.metricsID,
                    generation: generation,
                    expectsExternalAudio: hasExternalAudioToVerify,
                    prepareDrainMs: prepareDrainMs,
                    prepareInitMs: prepareInitMs,
                    prepareRelayPreflightMs: prepareRelayPreflightMs,
                    standbyAdopted: standbyAdopted,
                    standbyTakeState: standbyTakeState.rawValue,
                    standbyMissReason: standbyMissReason)
            }
            guard !Task.isCancelled, isCurrentGeneration(generation) else { return }
            // Native request is already built. A listener that died again
            // cannot be changed underneath it or submitted as dead localhost.
            if let local=admittedLocalVideo,let relay=startedRelay,
               !SharedRelayStartupExecution.localVideoAnchorStillCurrent(admitted:local.anchor,
                 current:relay.pinnedDeclaredVideoURL(for:local.url),sameRelay:self.videoRangeRelay===relay){
                guard self.videoRangeRelay===relay || self.videoRangeRelay==nil else{return}
                try failRetiredPreparationOwner("startupLocalRelayRetired")
            }
            // Audio precheck awaited; validate the actual selected signed video
            // again (including an ordinary fallback anchor), not the loopback URL.
            if admittedVideoSeed != nil {
                let finalURL=URL(string:resolvedPrimaryURLString)
                let declared=finalURL.flatMap{url in startedRelay?.pinnedDeclaredVideoURL(for:url) ?? url}
                try validateAdmittedVideoSource(declared)
            }
            var nativeReferencePermit:SharedReferenceNativeQueuePermit?
            if let videoReady=referenceVideoReady {
                guard let context,let owner=viewModel?.referencePlaybackOwnerID,
                      let selectedURL=URL(string:resolvedPrimaryURLString),videoReady.video==selectedURL,
                      let expiry=videoReady.owner.plan.manualManifest?.expiresAt else{try failRetiredPreparationOwner("referenceNativeGrantMissing")}
                let plan=videoReady.owner.plan,security=context.securityOwner
                let local=admittedLocalVideo
                let relay=startedRelay
                guard let permit=context.issueNativeQueuePermit(ownerID:owner,generation:generation,plan:plan,validate:{
                    guard security(),plan.scope.isCurrent(),plan.networkSelection == .current(),
                          PlayURLMediaExpiration.isReusable(expirationDate:expiry) else{return false}
                    if let local,selectedURL==local.url {
                        return relay?.pinnedDeclaredVideoURL(for:selectedURL)==local.anchor
                    }
                    return plan.videoCandidates.contains(selectedURL) && plan.networkSelection.permitsDeclaredMediaURL(selectedURL)
                }) else{try failRetiredPreparationOwner("referenceNativeGrantRetired")}
                guard videoReady.owner.takeVideoOnlyForAudioOverlap(video:selectedURL,ownerCurrent:preparationOwnerDisposition() == .current &&
                    MacEarlyAudioRefreshOwnership.matchesPlanIdentity(context.currentPlan,videoReady.owner.plan,compatibility:videoReady.owner.plan.usesAudioCompatibilityFallback),
                    actualRelay:self.videoRangeRelay) else{
                    permit.retire();try failRetiredPreparationOwner("referenceNativeGrantRetired")
                }
                nativeReferencePermit=permit;queuedReferenceNativePermit=permit
            }else if let referenceRound {
                guard let selection=referenceSelection else{try failRetiredPreparationOwner("referenceNativeGrantMissing")}
                if referenceAudioResult?.openAudioReservation != nil {
                    let submitted=selection.audioFiles+(selection.fallbackAudio ?? [])+[selection.deferredInitialPrimary].compactMap{$0}
                    guard let receipt=audioAttemptReceipt,let plan=capturedReferencePlan,let expiry=plan.manualManifest?.expiresAt,
                          MacReadyAudioHandoffPolicy.permitsOpenRawCandidates(submitted:submitted,receipt:receipt,
                            stream:plan.variant.audioStream,selection:plan.networkSelection,manifestExpiry:expiry)
                    else{try failRetiredPreparationOwner("referenceRawAudioOwnerRetired")}
                }
                guard let context,let owner=viewModel?.referencePlaybackOwnerID,
                      let selectedURL=URL(string:resolvedPrimaryURLString),selection.video==selectedURL,
                      let expiry=referenceRound.plan.manualManifest?.expiresAt else{try failRetiredPreparationOwner("referenceNativeGrantMissing")}
                let plan=referenceRound.plan,security=context.securityOwner
                let local=admittedLocalVideo
                let relay=startedRelay
                guard let permit=context.issueNativeQueuePermit(ownerID:owner,generation:generation,plan:plan,validate:{
                    guard security(),plan.scope.isCurrent(),plan.networkSelection == .current(),
                          PlayURLMediaExpiration.isReusable(expirationDate:expiry) else{return false}
                    if let local,selectedURL==local.url {
                        return relay?.pinnedDeclaredVideoURL(for:selectedURL)==local.anchor
                    }
                    return plan.videoCandidates.contains(selectedURL) && plan.networkSelection.permitsDeclaredMediaURL(selectedURL)
                }) else{try failRetiredPreparationOwner("referenceNativeGrantRetired")}
                guard referenceRound.take(selection:selection,ownerCurrent:preparationOwnerDisposition() == .current &&
                    MacEarlyAudioRefreshOwnership.matchesPlanIdentity(context.currentPlan,referenceRound.plan,compatibility:referenceRound.plan.usesAudioCompatibilityFallback),actualRelay:self.videoRangeRelay) else{
                    permit.retire();try failRetiredPreparationOwner("referenceNativeGrantRetired")
                }
                nativeReferencePermit=permit;queuedReferenceNativePermit=permit
            }
            if earlyClaim != nil {
                guard let referenceRound,earlyReservation?.markNativeTransferred(referenceRound)==true else{try failRetiredPreparationOwner("referenceEarlyNativeTransferRetired")}
            }
            if startedRelay != nil, self.videoRangeRelay === startedRelay {
                relayCommitted = true
            }
            leaseCommitted = true
            activeBackupProbeLease = precheckLease
            recordTapStage("loadSubmittedMs")
            let startupTapSignal: MPVStartupTapPositionSignal?
            let nativeTapContext: MPVNativeStartupTapContext?
            if let intent=source.startupTapIntent, let attempt=tapAttempt,
               StartupTapMeasurementLedger.shared.active(intent,attempt:attempt) {
                let expiresAt = intent.at + 30
                startupTapSignal = MPVStartupTapPositionSignal(attempt:attempt,expiresAt:expiresAt)
                if let gate = tapPresentationGate, gate.attempt == attempt, !gate.isInvalidated {
                    nativeTapContext = MPVNativeStartupTapContext(
                        intent: intent,
                        attempt: attempt,
                        generation: generation,
                        seek: currentSeekFenceGeneration,
                        expiresAt: expiresAt,
                        gate: gate)
                } else {
                    nativeTapContext = nil
                }
            } else {
                startupTapSignal = nil
                nativeTapContext = nil
            }
            let directStartupAllowed = admittedVideoSeed?.foregroundGrant?.permits(bvid:source.metricsID,cid:admittedVideoSeed?.cid ?? 0) == true
                && viewModel.map { ActivePlaybackCoordinator.shared.isActive($0) && !$0.isStandbyPrewarm } == true
            let authorizedTapSignal = startupTapSignal != nil && source.startupTapIntent?.measurementOnly == false
            // A real reference receipt, not a synthetic measurement, owns
            // parked media through actual native enqueue. No old mobile seed
            // is required. Restore raw fallback if this startup capability
            // was retired independently of the current signed media owner.
            let authorizedReferenceSignal:Bool = {
                guard let referenceRound,let context,let relay=startedRelay,self.videoRangeRelay===relay,
                      context.isCurrentScope(),context.securityOwner(),
                      (context.receipt.referenceTransportOptimizationAuthorized ||
                          context.receipt.referenceColdStartupAuthorized ||
                          permitsReadyTransport(referenceRound.plan)),
                      context.receipt.referenceStartupOwnerID==context.receipt.id,
                      CACurrentMediaTime()-context.receipt.confirmedAt<=30,
                      context.receipt.canAdoptRecoveredPlan(referenceRound.plan),
                      MacEarlyAudioRefreshOwnership.matchesPlanIdentity(context.currentPlan,referenceRound.plan,
                        compatibility:referenceRound.plan.usesAudioCompatibilityFallback),
                      let local=URL(string:resolvedPrimaryURLString),let pin=relay.pinnedDeclaredVideoURL(for:local),
                      referenceRound.plan.videoCandidates.contains(pin),viewModel.map({context.owns(ownerID:$0.referencePlaybackOwnerID)
                          && ActivePlaybackCoordinator.shared.isActive($0) && !$0.isStandbyPrewarm})==true
                else{return false}
                return true
            }()
            let authorizedReadyTransport=referenceRound.map{permitsReadyTransport($0.plan)}==true && actualReferenceResumeTime==0
            let authorizedResumeAwareReference=authorizedReferenceSignal && context?.receipt.referenceTransportOptimizationAuthorized==true
            if (!authorizedTapSignal && !directStartupAllowed && !authorizedReferenceSignal)
                || (readyNativeOwner != nil && !authorizedReadyTransport && !authorizedResumeAwareReference)
                || (actualReferenceResumeTime > 0.25 && !authorizedResumeAwareReference) || !request.isVideoEnabled ||
                viewModel?.wantsAutoplay != true || viewModel?.isPictureInPictureActive != false ||
                UIApplication.shared.applicationState != .active {
                activeForegroundStartupGrant?.retire()
                retireReferenceReadyTransportAuthority()
                startedRelay?.discardVideoStartupHandoff()
            } else if readyNativeOwner != nil && !authorizedReadyTransport {
                retireReferenceReadyTransportAuthority()
            }
            // Preserve the old cold-only reference health gate; READY and resume
            // opens never become cold-start body health evidence.
            let authorizedColdReferenceSignal=authorizedReferenceSignal && context?.receipt.referenceColdStartupAuthorized==true
            if authorizedTapSignal || authorizedColdReferenceSignal,actualReferenceResumeTime<=0.25,request.isVideoEnabled,viewModel?.wantsAutoplay==true,
               UIApplication.shared.applicationState == .active,
               let relay=startedRelay,self.videoRangeRelay===relay,let localURL=URL(string:resolvedPrimaryURLString) {
                relay.admitNativeBodyHealthSample(sessionID:"\(source.metricsID)-\(generation)",planScope:audioRecoveryScope,
                    playbackURL:localURL,usedRescue:false)
            }
            syncImmediateUnpauseAllowed()
            if let referenceRound,referenceAudioAdmission != nil {
                let videoURL = URL(string:resolvedPrimaryURLString)
                let videoAllowed: Bool = {
                    guard let relay = startedRelay, let videoURL else { return false }
                    return MacReadyAudioHandoffPolicy.permitsVideoForAudioRelay(
                        videoURL: videoURL, relay: relay, in: referenceRound.plan.videoCandidates)
                }()
                let allowsResumeAudio = context?.receipt.referenceTransportOptimizationAuthorized == true
                let ownerEligible = referenceAudioOwnerIsEligible(
                    generation: generation,
                    context: context,
                    plan: referenceRound.plan,
                    readyTransportAuthorized: authorizedReadyTransport)
                let disposition = Self.referenceAudioLoadMediaDisposition(
                    resumeTime: actualReferenceResumeTime,
                    allowsResumeAudio: allowsResumeAudio,
                    videoAllowed: videoAllowed,
                    ownerEligible: ownerEligible,
                    surfaceReady: referenceAudioSurfaceIsReady())
                switch disposition {
                case .confirmNow:
                    if !confirmReferenceAudioPresentation(
                        generation: generation,
                        context: context,
                        plan: referenceRound.plan,
                        readyTransportAuthorized: authorizedReadyTransport)
                    {
                        retireReferenceAudioAdmission()
                    } else {
                        pendingReferenceAudioConfirmation = nil
                    }
                case .deferUntilSurfaceReady:
                    // Ultra-fast video preflight beat initial UIKit push layout while
                    // foreground, owner, and video relay checks are all valid. Keep
                    // `referenceAudioAdmission` alive in `.awaitingPresentation` so
                    // in-flight `openAudio` is not killed early; surface readiness or
                    // audio delivery will confirm before native consumption.
                    pendingReferenceAudioConfirmation = PendingReferenceAudioConfirmation(
                        generation: generation,
                        context: context,
                        plan: referenceRound.plan,
                        readyTransportAuthorized: authorizedReadyTransport)
                case .retire:
                    retireReferenceAudioAdmission()
                }
            }
            if referenceRound != nil {
                referenceSubmittedVideoPath=URL(string:resolvedPrimaryURLString)
            }
            bridge.loadMedia(request,startupTapSignal:startupTapSignal,nativeTapContext:nativeTapContext,referencePermit:nativeReferencePermit)
            if let videoReady = referenceVideoReady {
                overlapDeliveryCommitted = true
                let capturedOpenAudioAuth = openAudioOwnerAuth
                let capturedPermit = nativeReferencePermit
                let capturedSource = referenceEffectiveSource
                let capturedContext = context
                let capturedReadyTransport = authorizedReadyTransport
                let capturedResumeTime = actualReferenceResumeTime
                openAudioReservation = nil
                overlappedAudioDeliveryTask = Task { @MainActor [weak self, weak capturedContext] in
                    guard let self else {
                        videoReady.owner.retire()
                        return
                    }
                    let isOwnerStillCurrent: () -> Bool = {
                        guard !Task.isCancelled, self.isCurrentGeneration(generation),
                              let ctx = capturedContext, self.referencePlaybackContext === ctx,
                              ctx.isCurrentScope(),
                              MacEarlyAudioRefreshOwnership.matchesPlanIdentity(
                                  ctx.currentPlan, videoReady.owner.plan,
                                  compatibility: videoReady.owner.plan.usesAudioCompatibilityFallback)
                        else { return false }
                        return true
                    }
                    guard let checked = await videoReady.owner.awaitOwnedAudio(ownerCurrent: isOwnerStillCurrent) else {
                        videoReady.owner.retire()
                        if videoReady.anchor == nil, let relay = videoReady.relay, self.videoRangeRelay === relay {
                            relay.stop(); self.videoRangeRelay = nil
                        }
                        return
                    }
                    guard isOwnerStillCurrent() else {
                        checked.outcome.backupProbeLease?.dispose()
                        checked.openAudioProof?.discard()
                        videoReady.owner.retire()
                        if videoReady.anchor == nil, let relay = videoReady.relay, self.videoRangeRelay === relay {
                            relay.stop(); self.videoRangeRelay = nil
                        }
                        return
                    }
                    let plan = videoReady.owner.plan
                    let receipt = SharedReferenceDASHPreparation.audioReceipt(plan, checked)
                    if plan.scope.isCurrent(), !plan.scope.isUnknown,
                       NetworkPathSnapshot.shared.networkUnavailable != true {
                        for (host, why) in checked.transportFailures {
                            MPVExternalAudioHostAvoidance.shared.markAvoided(host: host, scope: plan.scope, reason: why, isConfirmedTransportFailure: true)
                        }
                        for redirected in receipt.confirmedRedirectFailures {
                            MPVExternalAudioHostAvoidance.shared.markAvoided(host: redirected.host, scope: plan.scope, reason: "redirectDenied302", isConfirmedTransportFailure: false, ttl: 180)
                        }
                    }
                    let retireOverlappedStartup: (String) -> Void = { underlying in
                        videoReady.owner.retire()
                        if let relay = videoReady.relay, self.videoRangeRelay === relay {
                            relay.stop(); self.videoRangeRelay = nil
                        }
                        bridge.cancelOverlappedAudioPrecheck(generation: generation)
                        guard self.isCurrentGeneration(generation) else { return }
                        if let permit = self.queuedReferenceNativePermit, permit.id == capturedPermit?.id {
                            permit.retire()
                            self.queuedReferenceNativePermit = nil
                        }
                        self.referenceSubmittedVideoPath = nil
                        self.disposeActiveBackupProbeLease()
                        self.isWaitingForExternalAudio = false
                        self.isWaitingForInitialExternalAudioOpen = false
                        self.externalAudioWaitDeadline = nil
                        self.hasLoadedOrLoadingMedia = false
                        self.wantsPlayback = false
                        self.isMPVPaused = true
                        self.hasFailedCurrentMedia = true
                        let reason = HLSBridgeFailureReason(
                            layer: .local,
                            category: .cancelled,
                            statusCode: nil,
                            urlHost: nil,
                            rangeDescription: nil,
                            underlyingDescription: underlying)
                        self.lastPlaybackFailureReason = reason
                        self.lastErrorMessage = reason.playbackMessage
                        self.publishPlaybackState(.failed(reason.playbackMessage))
                        self.onPlaybackIntentChange?(false)
                    }
                    let admission = videoReady.owner.prepare(video: videoReady.video, receipt: receipt, ownerCurrent: true)
                    switch admission {
                    case .submit(let selected):
                        let submitted = selected.audioFiles + (selected.fallbackAudio ?? []) + [selected.deferredInitialPrimary].compactMap { $0 }
                        if checked.openAudioReservation != nil {
                            guard let expiry = plan.manualManifest?.expiresAt,
                                  MacReadyAudioHandoffPolicy.permitsOpenRawCandidates(
                                      submitted: submitted, receipt: receipt, stream: plan.variant.audioStream,
                                      selection: plan.networkSelection, manifestExpiry: expiry)
                            else {
                                checked.outcome.backupProbeLease?.dispose()
                                checked.openAudioProof?.discard()
                                retireOverlappedStartup("referenceRawAudioOwnerRetired")
                                return
                            }
                        }
                        guard videoReady.owner.take(selection: selected, ownerCurrent: isOwnerStillCurrent(), actualRelay: self.videoRangeRelay) else {
                            checked.outcome.backupProbeLease?.dispose()
                            checked.openAudioProof?.discard()
                            retireOverlappedStartup("referenceNativeGrantRetired")
                            return
                        }
                        var deliveredLocalAudio: MobileExperimentalAudioAttachment?
                        if let reservation = checked.openAudioReservation, let proof = checked.openAudioProof,
                           let winner = selected.deferredInitialPrimary, let relay = videoReady.relay, self.videoRangeRelay === relay,
                           let auth = capturedOpenAudioAuth, !receipt.exactFailedURLs.contains(winner),
                           (capturedResumeTime <= 0.25 || capturedContext?.receipt.referenceTransportOptimizationAuthorized == true),
                           MacReadyAudioHandoffPolicy.permitsVideoForAudioRelay(videoURL: videoReady.video, relay: relay, in: plan.videoCandidates),
                           self.authorizeOrDeferReferenceAudioPublication(generation: generation, context: capturedContext, plan: plan, readyTransportAuthorized: capturedReadyTransport, auth: auth),
                           relay.publishOpenAudioInitialization(reservation, proof: proof, winner: winner, receipt: receipt)
                        {
                            deliveredLocalAudio = MobileExperimentalAudioAttachment(relay: relay, owner: proof.owner, raw: winner, authorization: auth)
                        } else {
                            checked.openAudioProof?.discard()
                            self.retireReferenceAudioAdmission()
                            if videoReady.anchor == nil, let relay = videoReady.relay, self.videoRangeRelay === relay {
                                relay.stop(); self.videoRangeRelay = nil
                            }
                        }
                        self.activeBackupProbeLease = checked.outcome.backupProbeLease
                        PlayerMetricsLog.record(.manifestStage, metricsID: capturedSource.metricsID, title: capturedSource.title,
                            message: "referencePreparationAdmission=overlapSubmit gen=\(generation) audioRound=\(videoReady.owner.roundNumber) localAudio=\(deliveredLocalAudio != nil ? 1 : 0)")
                        bridge.deliverOverlappedAudioPrecheck(
                            generation: generation,
                            primary: selected.audioFiles.first?.absoluteString,
                            deferredPrimary: selected.deferredInitialPrimary?.absoluteString,
                            fallback: selected.fallbackAudio?.map(\.absoluteString) ?? [],
                            receipt: receipt,
                            mobileLocalAudio: deliveredLocalAudio,
                            backupProbeLease: checked.outcome.backupProbeLease,
                            referencePermit: capturedPermit)
                    case .recoverAudio(let reason):
                        checked.outcome.backupProbeLease?.dispose()
                        checked.openAudioProof?.discard()
                        // Barrier on the serial mpv queue BEFORE stopping `videoReady.relay` so
                        // `loadMedia`'s `permit.claim` (which checks `relay.pinnedDeclaredVideoURL`)
                        // has strictly completed before we retire the relay and publish `.failed`.
                        // Synchronously mirror `markNativeQueueIssued` on MainActor if `wasIssued`
                        // so `context.ownsNativeSubmission` never races behind `.referenceNativeQueueIssued`.
                        let failureStatus = checked.outcome.lastFailedStatusCode
                        let failureHost = checked.outcome.lastFailedAudioHost
                        let failureUnderlying = reason == .transientUnavailable ? "externalAudioPrecheckTransientUnavailable"
                            : (reason == .confirmedExhausted ? "externalAudioPrecheckConfirmedExhausted" : "externalAudioPrecheckNoAdmissibleCandidate")
                        bridge.cancelOverlappedAudioPrecheck(generation: generation, referencePermit: capturedPermit) { [weak self, weak capturedContext] permitWasIssued in
                            Task { @MainActor [weak self, weak capturedContext] in
                                videoReady.owner.retire()
                                guard let self else {
                                    videoReady.relay?.stop()
                                    return
                                }
                                if let relay = videoReady.relay, self.videoRangeRelay === relay {
                                    relay.stop(); self.videoRangeRelay = nil
                                }
                                guard self.isCurrentGeneration(generation) else { return }
                                if permitWasIssued, let permit = self.queuedReferenceNativePermit,
                                   permit.id == capturedPermit?.id, permit.generation == generation, permit.wasIssued {
                                    capturedContext?.markNativeQueueIssued(permit)
                                }
                                self.isWaitingForExternalAudio = false
                                self.isWaitingForInitialExternalAudioOpen = false
                                self.externalAudioWaitDeadline = nil
                                self.hasFailedCurrentMedia = true
                                self.isMPVPaused = true
                                self.wantsPlayback = false
                                self.lastErrorMessage = DASHAudioRecovery.exhausted
                                self.lastPlaybackFailureReason = HLSBridgeFailureReason(
                                    layer: .local,
                                    category: .externalAudioExhausted,
                                    statusCode: failureStatus,
                                    urlHost: failureHost,
                                    rangeDescription: nil,
                                    underlyingDescription: failureUnderlying,
                                    audioAttemptReceipt: receipt)
                                self.publishPlaybackState(.failed(DASHAudioRecovery.exhausted))
                                self.onPlaybackIntentChange?(false)
                            }
                        }
                    case .stale:
                        checked.outcome.backupProbeLease?.dispose()
                        checked.openAudioProof?.discard()
                        retireOverlappedStartup("referenceOwnerRetired")
                    }
                }
            }
            readyNativeEnqueued=true
            onLoadingProgressChange?(0.55)

            let drainLabel = prepareDrainMs.map { String(format: "%.1f", $0) } ?? "0.0"
            let cohortLabel = actualReferenceResumeTime > 0.25 ? "resumeStartPosition" : "coldStartPosition"
            let activeTelemetryTarget: (intent: StartupTapIntent, attempt: UUID)? = {
                if let observation = resumeFrameObservation, observation.generation == generation,
                   StartupTapMeasurementLedger.shared.active(observation.token.tap, attempt: observation.token.attempt) {
                    return (observation.token.tap, observation.token.attempt)
                }
                if let intent = source.startupTapIntent, let attempt = tapAttempt,
                   StartupTapMeasurementLedger.shared.active(intent, attempt: attempt) {
                    return (intent, attempt)
                }
                return nil
            }()
            if let activeTelemetryTarget {
                var prepareEvidence: [String: String] = [
                    "relayPreflightMs":prepareRelayPreflightMs.map{String(format:"%.1f",$0)} ?? "unknown",
                    "prepareInitMs":String(format:"%.1f",prepareInitMs),
                    "prepareWorkMs":String(format:"%.1f",(CACurrentMediaTime()-tapPrepareStartedAt)*1000),
                    "prepareDrainMs":prepareDrainMs.map{String(format:"%.1f",$0)} ?? "unknown",
                    "standbyAdopted":standbyAdopted ? "1" : "0",
                    "standbyTakeState":standbyTakeState.rawValue,
                    "standbyMissReason":standbyMissReason,
                ]
                if let surfaceReadyAt = firstReferenceAudioSurfaceReadyAt {
                    prepareEvidence["surfaceReadyMs"] = StartupTapMeasurementLedger.formatTraceOffset(surfaceReadyAt, since: activeTelemetryTarget.intent.at)
                }
                StartupTapMeasurementLedger.shared.evidence(activeTelemetryTarget.intent,values:prepareEvidence)
            }
            let relayLabel = prepareRelayPreflightMs.map { String(format: "%.1f", $0) } ?? "none"
            let audioOriginLabel = referenceEffectiveSource.audioURL.map { MPVDeclaredAutoRoutePlan.hostOnlyLabel($0.host) } ?? "none"
            let audioWinnerLabel = (deferredInitialPrimary ?? resolvedAudioFiles.first).map { MPVDeclaredAutoRoutePlan.hostOnlyLabel($0) } ?? "none"
            PlayerMetricsLog.record(
                .manifestStage,
                metricsID: source.metricsID,
                title: source.title,
                message: "mpvLoad video=\(referenceEffectiveSource.videoStream?.codecs ?? "-")"
                    + " res=\(referenceEffectiveSource.videoStream?.resolutionLabel ?? "-")"
                    + " audio=\(referenceEffectiveSource.audioStream?.codecs ?? "-")"
                    + " audioID=\(referenceEffectiveSource.audioStream?.id ?? -1) audioBandwidth=\(referenceEffectiveSource.audioStream?.bandwidth ?? -1)"
                    + " audioOrigin=\(audioOriginLabel)"
                    + " audioWinner=\(audioWinnerLabel)"
                    + " dash=\(referenceEffectiveSource.audioURL != nil)"
                    + " range=\(source.dynamicRange.rawValue)"
                    + " cohort=\(cohortLabel)"
                    + " hwdec=\(forceHardwareDecode ? "videotoolbox" : "auto")"
                    + " drainMs=\(drainLabel)"
                    + " initMs=\(String(format: "%.1f", prepareInitMs))"
                    + " standbyAdopted=\(standbyAdopted ? "1" : "0")"
                    + " standbyTakeState=\(standbyTakeState.rawValue)"
                    + " standbyMissReason=\(standbyMissReason)"
                    + " relayPreflightMs=\(relayLabel)"
                    + (relayDirectSkipLabel.map { " relayDirectSkip=\($0)" } ?? ""))
        #else
            hasFailedCurrentMedia = true
            lastErrorMessage = PlayerEngineError.unsupportedMedia.localizedDescription
            publishPlaybackState(.failed(lastErrorMessage))
            throw PlayerEngineError.unsupportedMedia
        #endif
    }

    // MARK: - Transport & Audio Controls

    private func resetPlaybackState(isStopped: Bool, expectsExternalAudio: Bool) {
        self.isStopped = isStopped
        hasLoadedOrLoadingMedia = !isStopped
        hasFileLoaded = false
        isWaitingForExternalAudio = expectsExternalAudio
        isWaitingForInitialExternalAudioOpen = false
        externalAudioWaitDeadline = nil
        disposeActiveBackupProbeLease()
        hasObservedPlaybackRestart = false
        observedRouteGeneration = nil
        observedVideoURLHost = nil
        observedAudioURLHost = nil
        audioReadyTelemetryGeneration = nil
        audioReadyTelemetryAt = nil
        didReportFirstFrame = false
        hasFailedCurrentMedia = false
        lastErrorMessage = nil
        lastPlaybackFailureReason = nil
        wantsPlayback = false
        immediateUnpauseInFlight = nil
        isMPVPaused = true
        isPausedForCache = false
        isCoreIdle = true
        isEOFReached = false
        usesAlternateResizeCrop = false
        cancelLiveScrubPreview()
        invalidateAudioSessionActivation()
    }

    private func audioSessionEligibility(
        allowsStartupFirstFrameSuppression: Bool,
        allowsCommittedSeekRevealSuppression: Bool = false,
        hasPlaybackContext: Bool
    ) -> PlaybackAudioSessionEligibility {
        let coordinatorActive = viewModel.map { ActivePlaybackCoordinator.shared.isActive($0) } ?? false
        let viewModelStandby = viewModel?.isStandbyPrewarm ?? false
        let viewModelTerminated = viewModel?.isTerminated ?? false
        // A committed seek may restart transport while the held-frame UI keeps its
        // separate audio mute. This is not permission to bypass ownership or prewarm gates.
        let seekRevealPermitted = allowsCommittedSeekRevealSuppression
            && viewModel?.allowsCommittedSeekRevealAudioActivation(for: self) == true
        let effectiveAudioSuppressed = isTemporaryAudioSuppressed
            && !(allowsStartupFirstFrameSuppression && viewModel?.isSuppressingAudioForStartupFirstFrame == true)
            && !seekRevealPermitted
        return PlaybackAudioSessionEligibility(
            isStopped: isStopped,
            isStandbyPrewarm: isStandbyPrewarmMode || viewModelStandby,
            isTemporaryAudioSuppressed: effectiveAudioSuppressed,
            isViewModelTerminated: viewModelTerminated,
            isCoordinatorActive: coordinatorActive,
            hasPlaybackContext: hasPlaybackContext,
            wantsPlayback: wantsPlayback)
    }

    /// Changes only for a real external invalidation, not an owned grace deactivation.
    var committedSeekExternalAudioEpoch: UInt64 { audioSession.externalInvalidationEpoch }

    var canActivatePlaybackAudio: Bool {
        let hasPlaybackContext = surfaceView != nil
            || source?.playbackContentMode == .audioOnly
            || (isVideoSurfaceSuspendedForBackgroundPlayback && didReportFirstFrame)
        return audioSessionEligibility(
            allowsStartupFirstFrameSuppression: true,
            allowsCommittedSeekRevealSuppression: true,
            hasPlaybackContext: hasPlaybackContext
        ).canPrewarm
    }

    private var hasActiveImmediateUnpauseInFlight: Bool {
        guard let inFlight = immediateUnpauseInFlight,
              inFlight.generation == playbackGeneration,
              isMPVPaused,
              wantsPlayback,
              !isWaitingForExternalAudio,
              audioSession.isActiveForPlayback,
              !isAwaitingAudioSessionActivation
        else { return false }
        return CACurrentMediaTime() - inFlight.dispatchedAt < 1.5
    }

    func play() {
        guard canActivatePlaybackAudio, hasMedia, lastErrorMessage != DASHAudioRecovery.exhausted else { return }
        if hasActiveImmediateUnpauseInFlight { return }
        wantsPlayback = true
        onPlaybackIntentChange?(true)
        configureAudioSession()
        if wantsPlayback, isAwaitingAudioSessionActivation { publishPlaybackState(.buffering) }
    }

    func pause() {
        invalidateTapMeasurement(reason:"pause")
        pauseInternal(deactivatesAudioSession: true, notifiesStateChange: true)
    }

    func pauseForUserScrub() {
        invalidateTapMeasurement(reason:"scrub")
        pauseInternal(deactivatesAudioSession: false, notifiesStateChange: false)
    }

    func pauseForAppBackground() {
        retireReferenceRetainedAudio()
        invalidateTapMeasurement(reason:"background")
        guard !isStopped else { return }
        pendingPresentationWindowTrigger = nil
        isVideoSurfaceSuspendedForBackgroundPlayback = true
        updatePresentationActivity()
        invalidateAudioSessionActivation()
        wantsPlayback = false
        immediateUnpauseInFlight = nil
        onPlaybackIntentChange?(false)
        #if canImport(Libmpv)
            runtime?.suspendVideoOutputSynchronously(pausePlayback: true)
        #endif
        deactivateAudioSessionIfPossible(immediate: true)
        publishPlaybackState(.paused)
    }

    func pauseForNavigation() {
        videoRangeRelay?.cancelNativeBodyHealthSample()
        videoRangeRelay?.discardVideoStartupHandoff()
        retireForegroundStartupGrant()
        pauseInternal(deactivatesAudioSession: false, notifiesStateChange: true)
    }

    func suspendForNavigation() {
        invalidateTapMeasurement(reason:"navigation")
        isTemporaryAudioSuppressed = true
        pauseInternal(deactivatesAudioSession: false, notifiesStateChange: true, usesSoftNavigationFadeOut: true)
    }

    func stop() {
        stop(synchronousVideoSuspend: false)
    }

    func stop(synchronousVideoSuspend: Bool) {
        overlappedAudioDeliveryTask?.cancel(); overlappedAudioDeliveryTask = nil
        queuedReferenceNativePermit?.retire();queuedReferenceNativePermit=nil
        retireReferenceRetainedAudio();referenceSubmittedVideoPath=nil
        retireForegroundStartupGrant()
        videoRangeRelay?.discardVideoStartupHandoff()
        clearTapDrawableMeasurement()
        if let stalledDurationMs = stallSummaryTracker.finishIfActive(at: CACurrentMediaTime()) {
            emitCacheStallSummary(durationMs: stalledDurationMs, sample: .empty, terminalReason: "stop")
        }
        finishAndEmitPresentationWindow(at: CACurrentMediaTime())
        cancelAnomalyTelemetryWindow()
        removeAppLifecycleObservers()
        playbackGeneration &+= 1
        currentSeekFenceGeneration &+= 1
        videoRangeRelay?.stop()
        videoRangeRelay = nil
        didReportFirstFrame = false
        hasObservedPlaybackRestart = false
        emitAndClearStartupMilestones(outcome: .cancelled, at: CACurrentMediaTime(), sawPlaybackRestart: false)
        resetPlaybackState(isStopped: true, expectsExternalAudio: false)
        isVideoSurfaceSuspendedForBackgroundPlayback = false
        lastReconfiguredDrawableSize = .zero
        pendingSurfaceResizeReconfig = false

        source = nil
        firstReferenceAudioSurfaceReadyAt = nil
        pendingStandbyTakeTelemetry = .init(takeState: .miss, missReason: "engineReusedAfterStop")
        cachedCurrentTime = nil
        cachedRenderedVideoTime = nil
        cachedDuration = nil
        cachedDemuxerCacheEndTime = nil
        cachedDemuxerCacheDuration = nil
        cachedDemuxerSeekableRanges = nil
        cachedVideoWidth = 0
        cachedVideoHeight = 0
        cachedHwdecCurrent = nil

        let previousHostView = hostView
        previousHostView.metalLayer.setWindowPresentationHandler(owner: ObjectIdentifier(self), handler: nil)
        previousHostView.isHidden = true
        previousHostView.onDrawableSizeChanged = nil
        previousHostView.onWindowChanged = nil
        previousHostView.removeFromSuperview()
        surfaceView = nil

        // Capture active ownership and deactivate immediately while `self.viewModel` and
        // `ActivePlaybackCoordinator` are still intact (before `PlayerStateViewModel.stop()`
        // calls `engine.setViewModel(nil)` and `unregister(self)`).
        let wasActiveOwner = viewModel.map { ActivePlaybackCoordinator.shared.isActive($0) } ?? false
        if wasActiveOwner {
            deactivateAudioSessionIfPossible(immediate: synchronousVideoSuspend)
        }

        #if canImport(Libmpv)
            if let activeRuntime = runtime {
                runtime = nil
                // Swap to a fresh CAMetalLayer host so any subsequent `stop() -> prepare()`
                // reuse can never collide on `vkCreateMetalSurfaceEXT` with the draining runtime.
                let replacementHostView = MPVMetalHostView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
                replacementHostView.isHidden = true
                replacementHostView.onDrawableSizeChanged = { [weak self] size in
                    self?.handleMetalDrawableSizeChanged(size)
                }
                replacementHostView.onWindowChanged = { [weak self] in
                    self?.confirmPendingReferenceAudioPresentationIfSurfaceReady()
                }
                self.hostView = replacementHostView

                let shouldSuspendSynchronously = synchronousVideoSuspend || UIApplication.shared.applicationState != .active
                if shouldSuspendSynchronously {
                    activeRuntime.suspendVideoOutputSynchronously(pausePlayback: true)
                }

                let drainBarrierToken = MPVRuntimeDrainCoordinator.shared.beginDrain()
                let drainToken = MPVDrainingRuntimeRegistry.shared.register { done in
                    activeRuntime.suspendVideoOutputAsync(pausePlayback: true, completion: done)
                }
                activeRuntime.shutdownAsync {
                    MPVDrainingRuntimeRegistry.shared.unregister(drainToken)
                    MPVRuntimeDrainCoordinator.shared.endDrain(drainBarrierToken)
                    MPVStandbyHandlePool.shared.schedulePostCloseWarmIfEligible()
                }
            }
        #else
            let replacementHostView = MPVMetalHostView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
            replacementHostView.isHidden = true
            replacementHostView.onDrawableSizeChanged = { [weak self] size in
                self?.handleMetalDrawableSizeChanged(size)
            }
            replacementHostView.onWindowChanged = { [weak self] in
                self?.confirmPendingReferenceAudioPresentationIfSurfaceReady()
            }
            self.hostView = replacementHostView
        #endif

        publishPlaybackState(.idle)
    }

    func setPlaybackRate(_ rate: Double) {
        applyPlaybackRate(rate, isTemporary: false)
    }

    func setTemporaryPlaybackRate(_ rate: Double) {
        applyPlaybackRate(rate, isTemporary: true)
    }

    private func applyPlaybackRate(_ rate: Double, isTemporary: Bool) {
        let clamped = max(rate, 0.1)
        let previousRate = currentRate
        guard abs(previousRate - clamped) > 0.001 else { return }
        currentRate = clamped
        armAnomalyTelemetryWindow(trigger: "rateChange", generation: playbackGeneration)
        if hasFileLoaded, !isMPVPaused, !isStopped, source?.playbackContentMode != .audioOnly {
            beginPresentationWindow(trigger: .rateChange)
        }
        #if canImport(Libmpv)
            guard let runtime else { return }
            guard isTemporary,
                UserDefaults.standard.bool(forKey: LibraryStore.playerPerformanceOverlayEnabledKey)
            else {
                runtime.setSpeed(clamped)
                return
            }
            runtime.setSpeed(clamped, temporaryRateTrace: MPVTemporaryRateEdgeTrace(
                fromRate: previousRate, toRate: clamped, enqueueTime: CACurrentMediaTime(),
                cachePausedAtEnqueue: isPausedForCache))
        #endif
    }

    func syncPlaybackRateMetadata(_ rate: Double) {
        let clamped = max(rate, 0.1)
        guard abs(currentRate - clamped) > 0.001 else { return }
        currentRate = clamped
        #if canImport(Libmpv)
            runtime?.setSpeed(clamped)
        #endif
    }

    func setPreferredPeakBitRate(_: Double?) {}

    func setVolume(_ volume: Float) {
        targetVolume = min(max(volume, 0), 1)
        applyAudioStateToMPV()
    }

    func setMuted(_ isMuted: Bool) {
        targetMuted = isMuted
        applyAudioStateToMPV()
    }

    func setTemporaryAudioSuppressed(_ isSuppressed: Bool) {
        guard isTemporaryAudioSuppressed != isSuppressed else { return }
        isTemporaryAudioSuppressed = isSuppressed
        applyAudioStateToMPV()
    }

    func setStandbyPrewarmMode(_ enabled: Bool) {
        isStandbyPrewarmMode = enabled
    }

    func setPictureInPictureEnabled(_: Bool) {}
    func setAutomaticPictureInPictureFromInlineAllowed(_: Bool) {}

    func setBackgroundPlaybackEnabled(_ isEnabled: Bool) {
        isBackgroundPlaybackEnabled = isEnabled
    }

    func suspendVideoSurfaceForBackgroundPlayback() {
        invalidateTapMeasurement(reason: "background")
        isVideoSurfaceSuspendedForBackgroundPlayback = true
        updatePresentationActivity()
        #if canImport(Libmpv)
            runtime?.suspendVideoOutputSynchronously(pausePlayback: false)
        #endif
    }

    func restoreVideoSurfaceAfterBackgroundPlayback() {
        restoreSuspendedVideoSurfaceIfNeeded(requiresNotStopped: false)
    }

    // MARK: - Seeking & Buffering

    /// A shared late history receipt is not an explicit user seek. Preserve
    /// the tap ledger, and mark the issue time only on the real native queue.
    func applyReferenceLateHistorySeek(_ seek: SharedReferenceHistoryCoordinator.LateSeek,
                                      diagnosticsOwnerID: UUID?) -> TimeInterval? {
        #if canImport(Libmpv)
        guard hasMedia, runtime != nil, seek.authorization(), !isWaitingForExternalAudio else { return nil }
        let target = clampSeekTime(seek.target, durationHint: nil)
        guard target > 0.25 else { return nil }
        let intent = source?.startupTapIntent, attempt = tapAttempt
        if let intent, let attempt, let diagnosticsOwnerID {
            _ = StartupTapMeasurementLedger.shared.registerLateHistorySeek(intent, owner: diagnosticsOwnerID,
                cid: seek.cid, attempt: attempt, receipt: seek.receipt)
        }
        let receipt = seek.receipt, bvid = source?.metricsID ?? "-", cid = seek.cid
        return submitSeek(to: target, explicit: false, authorization: seek.authorization, onNativeCommandIssued: { at in
            receipt.markIssued(at: at)
            if let attempt {
                Task { @MainActor in
                    StartupTapMeasurementLedger.shared.recordLateHistorySeekIssued(receipt,
                        tapID: intent?.id, bvid: bvid, cid: cid, nativeAttemptID: attempt)
                }
            }
        })
        #else
        return nil
        #endif
    }

    func seek(toTime time: TimeInterval) -> TimeInterval? {
        submitSeek(to: time, explicit: true)
    }
    private func submitSeek(to time: TimeInterval, explicit: Bool,
                            authorization: (@Sendable () -> Bool)? = nil,
                            onNativeCommandIssued: (@Sendable (Double) -> Void)? = nil) -> TimeInterval? {
        if explicit { invalidateTapMeasurement(reason:"seek") }
        guard hasMedia, authorization?() != false else { return nil }
        retireReferenceRetainedAudio()
        cancelLiveScrubPreview()
        disposeActiveBackupProbeLease()
        let target = clampSeekTime(time, durationHint: nil)
        currentSeekFenceGeneration &+= 1
        immediateUnpauseInFlight = nil
        cancelPresentationWindow()
        if source?.playbackContentMode != .audioOnly {
            pendingPresentationWindowTrigger = .seek
        }
        cancelAnomalyTelemetryWindow()
        stallSummaryTracker.reset()
        clearCachedDemuxerObservation()
        // Explicit user seeks preview immediately; deferred history must wait
        // for real native position rather than claiming a revoked queued seek.
        if explicit { cachedCurrentTime = target }
        cachedRenderedVideoTime = nil
        hasObservedPlaybackRestart = false
        audioReadyTelemetryGeneration = nil
        audioReadyTelemetryAt = nil
        isEOFReached = false
        #if canImport(Libmpv)
            runtime?.recordSeekTarget(target, generation: playbackGeneration)
            runtime?.seek(to: target, authorization: authorization, onNativeCommandIssued: onNativeCommandIssued)
        #endif
        if wantsPlayback { publishPlaybackState(.buffering) }
        return target
    }

    func seekToLiveEdge() -> TimeInterval? {
        syncCachedPositionsFromRuntime(refreshCache: true)
        guard hasMedia, let cacheEnd = cachedDemuxerCacheEndTime, cacheEnd.isFinite, cacheEnd > 0 else {
            return nil
        }
        let target = max(cacheEnd - 1.0, 0)
        return seek(toTime: target)
    }

    func seek(toProgress progress: Double, duration: TimeInterval?) -> TimeInterval? {
        guard hasMedia else { return nil }
        let resolvedDuration = effectiveDuration(durationHint: duration)
        guard resolvedDuration > 0 else { return nil }
        let target = min(max(progress, 0), 1) * resolvedDuration
        return seek(toTime: target)
    }

    func seek(by interval: TimeInterval, from currentTime: TimeInterval, duration: TimeInterval?) -> TimeInterval? {
        guard hasMedia else { return nil }
        let target = clampSeekTime(currentTime + interval, durationHint: duration)
        return seek(toTime: target)
    }

    func scrubLivePreview(toProgress progress: Double, duration: TimeInterval?) {
        videoRangeRelay?.cancelNativeBodyHealthSample()
        videoRangeRelay?.discardVideoStartupHandoff()
        retireForegroundStartupGrant()
        guard hasMedia else { return }
        disposeActiveBackupProbeLease()
        let resolvedDuration = effectiveDuration(durationHint: duration)
        guard resolvedDuration > 0 else { return }
        let target = min(max(progress, 0), 1) * resolvedDuration
        pendingLiveScrubTarget = target
        resetForUserSeek(target: target, generation: playbackGeneration)
        guard !isLiveScrubInFlight else { return }
        dispatchNextLiveScrub()
    }

    private func resetForUserSeek(target: TimeInterval, generation: Int, setsSeekPresentationWindow: Bool = false) {
        currentSeekFenceGeneration &+= 1
        cancelPresentationWindow()
        if setsSeekPresentationWindow, source?.playbackContentMode != .audioOnly {
            pendingPresentationWindowTrigger = .seek
        }
        cancelAnomalyTelemetryWindow()
        stallSummaryTracker.reset()
        clearCachedDemuxerObservation()
        cachedCurrentTime = target
        cachedRenderedVideoTime = nil
        hasObservedPlaybackRestart = false
        audioReadyTelemetryGeneration = nil
        audioReadyTelemetryAt = nil
        #if canImport(Libmpv)
            runtime?.recordSeekTarget(target, generation: generation)
        #endif
    }

    func seekAfterUserScrub(toProgress progress: Double, duration: TimeInterval?) async -> TimeInterval? {
        videoRangeRelay?.cancelNativeBodyHealthSample()
        videoRangeRelay?.discardVideoStartupHandoff()
        retireForegroundStartupGrant()
        guard hasMedia else { return nil }
        cancelLiveScrubPreview()
        disposeActiveBackupProbeLease()
        let resolvedDuration = effectiveDuration(durationHint: duration)
        guard resolvedDuration > 0 else { return nil }
        let target = min(max(progress, 0), 1) * resolvedDuration
        let generation = playbackGeneration
        wantsPlayback = false
        isEOFReached = false
        resetForUserSeek(target: target, generation: generation, setsSeekPresentationWindow: true)
        publishPlaybackState(.buffering)

        #if canImport(Libmpv)
            if let bridge = runtime {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    bridge.seek(to: target) {
                        continuation.resume()
                    }
                }
            }
        #endif

        guard isCurrentGeneration(generation), hasMedia else {
            pendingPresentationWindowTrigger = nil
            return nil
        }
        return target
    }

    func isTimeBuffered(_ time: TimeInterval) -> Bool {
        guard hasMedia, hasFileLoaded, time.isFinite, time >= 0 else { return false }
        syncCachedPositionsFromRuntime(refreshCache: true)
        guard let ranges = cachedDemuxerSeekableRanges else { return false }
        return MPVDemuxerCacheObservation(
            seekableRanges: ranges, cacheEnd: nil, duration: nil).containsPreviewTarget(time)
    }

    var currentBufferAheadSeconds: Double? {
        syncCachedPositionsFromRuntime(refreshCache: true)
        let observation = MPVDemuxerCacheObservation(
            seekableRanges: cachedDemuxerSeekableRanges,
            cacheEnd: cachedDemuxerCacheEndTime,
            duration: cachedDemuxerCacheDuration)
        return observation.bufferAheadSeconds(at: cachedCurrentTime ?? 0)
    }

    func snapshot(durationHint: TimeInterval?) -> PlayerPlaybackSnapshot {
        syncCachedPositionsFromRuntime(refreshCache: true)
        let resolvedDuration = effectiveDuration(durationHint: durationHint)
        let isActivelyPlaying = !isStopped && hasFileLoaded && !isMPVPaused && !isPausedForCache && !isCoreIdle
        let visibleRanges = hasFileLoaded ? cachedDemuxerSeekableRanges : nil
        return PlayerPlaybackSnapshot(
            currentTime: cachedCurrentTime,
            renderedVideoTime: cachedRenderedVideoTime,
            requiresRenderedVideoTimeForRecovery: false,
            duration: resolvedDuration > 0 ? resolvedDuration : durationHint,
            isPlaying: isActivelyPlaying,
            isSeekable: hasFileLoaded || resolvedDuration > 0,
            bufferedRanges: visibleRanges ?? [],
            bufferObservationAvailable: hasMedia && hasFileLoaded && visibleRanges != nil)
    }

    func recoveryBufferSnapshot() -> PlayerPlaybackSnapshot? {
        guard hasMedia else { return nil }
        return snapshot(durationHint: nil)
    }

    func currentRenderedVideoTime() -> TimeInterval? {
        syncCachedPositionsFromRuntime()
        return cachedRenderedVideoTime
    }

    func currentVideoFrameImage() -> UIImage? {
        nil
    }

    func currentSurfaceSnapshotImage() -> UIImage? {
        // Never invoke `drawHierarchy`/`layer.render` on a live `framebufferOnly = true` CAMetalLayer.
        nil
    }

    func pictureInPictureContentSource() -> AVPictureInPictureController.ContentSource? {
        nil
    }

    func togglePictureInPicture() {}
    func stopPictureInPictureIfNeeded() {}
    func invalidatePictureInPicturePlaybackState() {}
    func setExternalPlaybackAllowed(_: Bool) {}

    @discardableResult func switchToExternalDirectStream(url _: URL, headers _: [String: String]) -> Bool {
        false
    }

    // MARK: - Private Runtime Helpers

    #if canImport(Libmpv)
        private func ensureRuntimeBridge() -> MPVRuntimeBridge {
            if let existing = runtime { return existing }
            let bridge = MPVRuntimeBridge { [weak self] generation, events in
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        self?.handleRuntimeEventBatch(generation: generation, events: events)
                    }
                }
            }
            runtime = bridge
            installAudioRouteObserverIfNeeded()
            return bridge
        }
    #endif

    #if canImport(Libmpv)
        private func installAudioRouteObserverIfNeeded() {
            guard audioRouteObserver == nil else { return }
            audioRouteObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
            ) { [weak self] notification in
                Task { @MainActor [weak self] in
                    self?.handleAudioRouteChangeNotification(notification)
                }
            }
            Task.detached(priority: .utility) { [weak self] in
                let signature = Self.audioRouteSignature()
                await MainActor.run { [weak self] in
                    guard let self, !self.isStopped, self.lastAudioRouteSignature == nil else { return }
                    self.lastAudioRouteSignature = signature
                }
            }
        }

        nonisolated static func audioRouteSignature() -> String {
            let session = AVAudioSession.sharedInstance()
            let outputs = session.currentRoute.outputs
                .map { "\($0.portType.rawValue):\($0.uid)" }
                .sorted()
                .joined(separator: ",")
            return "\(outputs)|\(session.sampleRate)|\(session.ioBufferDuration)|\(session.outputNumberOfChannels)|\(session.maximumOutputNumberOfChannels)"
        }

        private func handleAudioRouteChangeNotification(_ notification: Notification) {
            guard !isStopped, runtime != nil else { return }
            guard let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason) else { return }
            guard MPVAudioRouteChangePolicy.isRouteChangingReason(reason) else { return }
            Task.detached(priority: .utility) { [weak self] in
                let signature = Self.audioRouteSignature()
                await MainActor.run { [weak self] in
                    guard let self, !self.isStopped, self.runtime != nil else { return }
                    let shouldRevalidate = MPVAudioRouteChangePolicy.shouldRevalidate(
                        reason: reason, previousSignature: self.lastAudioRouteSignature,
                        currentSignature: signature)
                    self.lastAudioRouteSignature = signature
                    guard shouldRevalidate else { return }
                    self.runtime?.revalidateAudioRoute()
                }
            }
        }
    #endif

    private func handleAudioRecoveryExhausted(_ report: MPVAudioRecoveryReport, generation: Int) {
        referenceRetainedAudioToken = nil
        if let context = referencePlaybackContext, context.isCurrentScope(),
           let receiptContext = audioReceiptContext, receiptContext.generation == generation, receiptContext.scope.isCurrent(),
           receiptContext.seekFence.matches(generation: generation, seekEpoch: currentSeekFenceGeneration),
           receiptContext.token == (liveAudioProbeContextTokenProvider?() ?? ""),
           let receipt = report.attemptReceipt, receipt.isValid, receipt.matchesDeclaredStream(source?.audioStream),
           let epoch = report.nativeSeekEpoch, acceptsPositionEvent(epoch) {
            referenceRetainedAudioToken = report.referenceRetainedAudioToken
        }
        observedAudioURLHost = nil
        recordTapAttemptFailure(reason: "audioExhausted")
        isWaitingForExternalAudio = false
        isWaitingForInitialExternalAudioOpen = false
        externalAudioWaitDeadline = nil
        disposeActiveBackupProbeLease()
        hasFailedCurrentMedia = true
        isMPVPaused = true
        wantsPlayback = false
        immediateUnpauseInFlight = nil
        cancelPresentationWindow()
        invalidateAudioSessionActivation()
        deactivateAudioSessionIfPossible(immediate: true)
        lastErrorMessage = DASHAudioRecovery.exhausted
        // Keep layer=.local and typed .externalAudioExhausted with actual audio host (never video host)
        // so exhausted external audio never triggers video codec/host fallback.
        lastPlaybackFailureReason = HLSBridgeFailureReason(
            layer: .local,
            category: .externalAudioExhausted,
            statusCode: nil,
            urlHost: report.audioHost ?? source?.audioURL?.host?.lowercased(),
            rangeDescription: nil,
            underlyingDescription: "externalAudioExhausted",
            audioAttemptReceipt: {
                guard let context = audioReceiptContext, context.generation == generation, context.scope.isCurrent(),
                      context.seekFence.matches(generation: generation, seekEpoch: currentSeekFenceGeneration),
                      context.token == (liveAudioProbeContextTokenProvider?() ?? ""),
                      let receipt = report.attemptReceipt, receipt.isValid, receipt.matchesDeclaredStream(source?.audioStream),
                      let seekEpoch = report.nativeSeekEpoch, acceptsPositionEvent(seekEpoch) else { return nil }
                return receipt
            }())
        emitAndClearStartupMilestones(
            outcome: .failed,
            at: CACurrentMediaTime(),
            sawPlaybackRestart: hasObservedPlaybackRestart,
            failureType: "externalAudioExhausted",
            recoveryAction: "none")
        // Publish `.failed` BEFORE clearing playback intent so recovery
        // snapshots the real pre-failure autoplay intent instead of pausing.
        publishPlaybackState(.failed(DASHAudioRecovery.exhausted))
        onPlaybackIntentChange?(false)
    }

    private func handleRuntimeEventBatch(generation: Int, events: [MPVRuntimeEvent]) {
        guard !isStopped, isCurrentGeneration(generation) else { return }

        var shouldSyncState = false
        var shouldFlushSurfaceResizeReconfig = false
        var shouldRefreshHostFrame = false
        var shouldUpdatePresentationActivity = false
        var observedPlaybackRestartInBatch = false
        var observedStallRecoveryInBatch = false
        var startupTapSignal: UUID?
        for event in events {
            switch event {
            case let .externalAudioWaitDeadline(deadlineAt):
                if isWaitingForExternalAudio, deadlineAt.isFinite {
                    isWaitingForInitialExternalAudioOpen = false
                    externalAudioWaitDeadline = deadlineAt
                }
            case let .audioStartupDiagnostic(message,seekEpoch):
                guard !hasFailedCurrentMedia, !isEOFReached, acceptsPositionEvent(seekEpoch) else {continue}
                if let source {
                    PlayerMetricsLog.record(.manifestStage,metricsID:source.metricsID,title:source.title,message:"mpvAudioStartupV1 \(message)")
                }
            case let .openedVideoURLHost(host):
                observedRouteGeneration = generation
                observedVideoURLHost = host
            case let .audioOutputDiagnostic(message, seekEpoch):
                guard !hasFailedCurrentMedia, !isEOFReached, acceptsPositionEvent(seekEpoch), let source else { continue }
                let session = AVAudioSession.sharedInstance()
                let ports = session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
                let outputVolume = String(format: "%.3f", session.outputVolume)
                PlayerMetricsLog.record(.manifestStage, metricsID: source.metricsID, title: source.title,
                    message: "mpvAudioOutputV1 gen=\(generation) seekEpoch=\(seekEpoch) \(message) portTypes=\(ports.isEmpty ? "unknown" : ports) systemOutputVolume=\(outputVolume) audible=unverified")
            case let .audioRecovery(report):
                if let source {
                    let reasonField = report.reason.map { " reason=\($0)" } ?? ""
                    // No receipt epoch means the native terminal cannot be joined to an earlier probe.
                    let terminalUnavailable = report.event == .exhausted && report.nativeSeekEpoch == nil
                        ? " audioTerminalCorrelation=unavailable nativeTransportEvidence=unobserved" : ""
                    PlayerMetricsLog.record(.manifestStage, metricsID: source.metricsID, title: source.title,
                        message: "mpvAudioRecovery=\(report.event.rawValue) host=\(report.host)\(reasonField) generation=\(generation)\(terminalUnavailable)")
                }
                switch report.event {
                case .trying: observedAudioURLHost = nil
                case .primaryReady, .attached:
                    referenceRetainedAudioToken=nil
                    guard !hasFailedCurrentMedia else { continue }
                    observedRouteGeneration = generation
                    observedAudioURLHost = report.audioHost
                    let audioReadyAt = CACurrentMediaTime()
                    recordTapStage("audioReadyMs",at:audioReadyAt)
                    startupMilestones?.record(.audioReady, at: audioReadyAt)
                    if audioReadyTelemetryGeneration != generation {
                        audioReadyTelemetryGeneration = generation
                        audioReadyTelemetryAt = audioReadyAt
                        if let source, let recordedAt = audioReadyTelemetryAt {
                            let sinceLoadField: String
                            let acceptsNative=report.nativeSeekEpoch.map{acceptsPositionEvent($0)} ?? false
                            if acceptsNative,let native=report.nativeLoadToReadyMs {sinceLoadField=native}
                            else if let loadAt = startupMilestones?.loadSubmittedAt {
                                sinceLoadField = String(format: "%.1f", max(0, (recordedAt - loadAt) * 1_000))
                            } else {
                                sinceLoadField = "unknown"
                            }
                            PlayerMetricsLog.record(
                                .manifestStage,
                                metricsID: source.metricsID,
                                message: "mpvAudioReadySplit gen=\(generation) event=\(report.event.rawValue) audioReadyMono=\(String(format: "%.3f", recordedAt)) sinceLoadMs=\(sinceLoadField) sinceFileMs=\(acceptsNative ? report.nativeFileToReadyMs ?? "unknown":"unknown") elapsedClock=\(acceptsNative && report.nativeLoadToReadyMs != nil ? "native" : "legacy") earlyEngineMarkerAlreadyFired=\(didReportFirstFrame) proxyOnly=true")
                        }
                    }
                    isWaitingForExternalAudio = false
                    isWaitingForInitialExternalAudioOpen = false
                    externalAudioWaitDeadline = nil
                    syncImmediateUnpauseAllowed()
                    disposeActiveBackupProbeLease()
                    if wantsPlayback {
                        if report.didUnpauseImmediately && audioSession.isActiveForPlayback {
                            immediateUnpauseInFlight = isMPVPaused ? (generation: generation, dispatchedAt: CACurrentMediaTime()) : nil
                            applyAudioStateToMPV()
                            startupMilestones?.record(.unpauseRequested, at: CACurrentMediaTime())
                            if source?.playbackContentMode != .audioOnly {
                                if !didReportFirstFrame {
                                    requestPresentationWindow(trigger: .firstFrame)
                                } else if !(pendingPresentationWindowTrigger == .seek && !hasObservedPlaybackRestart) {
                                    requestPresentationWindow(trigger: .resume)
                                }
                            }
                            if hasFileLoaded && hasObservedPlaybackRestart {
                                if tapQualification.baseline == nil, let pos = cachedRenderedVideoTime ?? cachedCurrentTime {
                                    _ = tapQualification.seedBaseline(position: pos, videoReady: true)
                                }
                                reportFirstFrameIfNeeded(at: cachedRenderedVideoTime ?? cachedCurrentTime ?? 0)
                            }
                            if hasFileLoaded, !isPausedForCache, !isCoreIdle {
                                publishPlaybackState(.playing)
                            } else {
                                publishPlaybackState(.buffering)
                            }
                        } else {
                            startMPVPlaybackNow()
                            if hasFileLoaded && hasObservedPlaybackRestart {
                                if tapQualification.baseline == nil, let pos = cachedRenderedVideoTime ?? cachedCurrentTime {
                                    _ = tapQualification.seedBaseline(position: pos, videoReady: true)
                                }
                                reportFirstFrameIfNeeded(at: cachedRenderedVideoTime ?? cachedCurrentTime ?? 0)
                            }
                        }
                    }
                    else {
                        #if canImport(Libmpv)
                        runtime?.clearAudioStartupTrace()
                        #endif
                        if hasFileLoaded && hasObservedPlaybackRestart {
                            reportFirstFrameIfNeeded(at: cachedRenderedVideoTime ?? cachedCurrentTime ?? 0)
                        }
                        publishPlaybackState(.ready)
                    }
                case .exhausted:
                    handleAudioRecoveryExhausted(report, generation: generation)
                }
            case let .acceptedLocalAudioSeekRetired(target, rawURL, isRefreshPausedFrame):
                let safeTarget = target.isFinite ? max(target, 0) : 0
                let isUserScrubPreservingPlayback = !isRefreshPausedFrame
                    && (viewModel?.preservesPlaybackIntentDuringUserScrub == true)
                let shouldPlay = isRefreshPausedFrame ? false : (wantsPlayback || isUserScrubPreservingPlayback)
                let isAudioSuppressedWithoutUserScrub = isTemporaryAudioSuppressed && !isUserScrubPreservingPlayback
                let hostLabel = MPVDeclaredAutoRoutePlan.hostOnlyLabel(rawURL)
                if let source {
                    PlayerMetricsLog.record(
                        .manifestStage,
                        metricsID: source.metricsID,
                        title: source.title,
                        message: "mpvAudioRecovery=acceptedLocalSeekRetired host=\(hostLabel) target=\(String(format: "%.2f", safeTarget)) shouldPlay=\(shouldPlay ? 1 : 0) generation=\(generation)")
                }
                if onAcceptedLocalAudioSeekRetired?(safeTarget, shouldPlay) == true {
                    observedAudioURLHost = nil
                    isWaitingForExternalAudio = false
                    isWaitingForInitialExternalAudioOpen = false
                    externalAudioWaitDeadline = nil
                    isMPVPaused = true
                    immediateUnpauseInFlight = nil
                    cancelPresentationWindow()
                    return
                }
                if isRefreshPausedFrame || !shouldPlay || isAudioSuppressedWithoutUserScrub {
                    observedAudioURLHost = nil
                    isWaitingForExternalAudio = false
                    isWaitingForInitialExternalAudioOpen = false
                    externalAudioWaitDeadline = nil
                    wantsPlayback = false
                    isMPVPaused = true
                    immediateUnpauseInFlight = nil
                    #if canImport(Libmpv)
                        runtime?.setPaused(true)
                    #endif
                    cancelPresentationWindow()
                    updatePresentationActivity()
                    if !isRefreshPausedFrame {
                        // Mark media for recovery on next foreground resume without surfacing a
                        // terminal audio error while there is no active playback intent.
                        hasFailedCurrentMedia = true
                    }
                    if !isStopped, (isRefreshPausedFrame ? !hasFailedCurrentMedia : true) {
                        publishPlaybackState(.paused)
                    }
                    if let source {
                        let deferredSource = isRefreshPausedFrame
                            ? "pausedRedraw"
                            : (isAudioSuppressedWithoutUserScrub ? "navigationSuspended" : "inactiveIntent")
                        let diagMessage = "mpvAudioRecovery=acceptedLocalSeekRetiredDeferred source=\(deferredSource) host=\(hostLabel) target=\(String(format: "%.2f", safeTarget)) generation=\(generation) handoffAccepted=0 outcome=pausedKeepFrame"
                        PlayerMetricsLog.record(
                            .manifestStage,
                            metricsID: source.metricsID,
                            title: source.title,
                            message: diagMessage)
                        PlayerMetricsLog.recordReleaseTerminalDiagnostic(
                            event: "localAudioSeekRetired",
                            metricsID: source.metricsID,
                            message: diagMessage)
                    }
                    return
                }
                let fallbackReport = MPVAudioRecoveryReport(.exhausted, url: rawURL, reason: "localAudioInconclusive")
                if let source {
                    PlayerMetricsLog.record(
                        .manifestStage,
                        metricsID: source.metricsID,
                        title: source.title,
                        message: "mpvAudioRecovery=exhausted host=\(fallbackReport.host) reason=localAudioInconclusive generation=\(generation) audioTerminalCorrelation=unavailable nativeTransportEvidence=unobserved")
                }
                handleAudioRecoveryExhausted(fallbackReport, generation: generation)
            case .fileLoaded:
                syncCachedPositionsFromRuntime()
                startupMilestones?.record(.fileLoaded, at: CACurrentMediaTime())
                recordTapStage("fileLoadedMs")
                hasFileLoaded = true
                hasFailedCurrentMedia = false
                usesAlternateResizeCrop = false
                if !pendingSurfaceResizeReconfig {
                    let currentSize = hostView.currentDrawablePixelSize
                    if MPVSurfaceResizePolicy.isValidDrawableSize(currentSize) {
                        lastReconfiguredDrawableSize = currentSize
                    }
                }
                onLoadingProgressChange?(0.86)
                if source?.playbackContentMode == .audioOnly {
                    reportFirstFrameIfNeeded(at: cachedCurrentTime ?? 0)
                }
                if !isWaitingForExternalAudio {
                    if wantsPlayback { startMPVPlaybackNow() }
                    else {
                        #if canImport(Libmpv)
                        runtime?.clearAudioStartupTrace()
                        #endif
                        publishPlaybackState(.ready)
                    }
                }
                shouldSyncState = true
                shouldFlushSurfaceResizeReconfig = true
                shouldUpdatePresentationActivity = true

            case .videoReconfig:
                tapVideoReconfigured=true
                syncCachedPositionsFromRuntime()
                startupMilestones?.record(.videoReconfigured, at: CACurrentMediaTime())
                shouldFlushSurfaceResizeReconfig = true

            case let .playbackRestart(epoch):
                guard acceptsPositionEvent(epoch) else { continue }
                hasObservedPlaybackRestart = true
                recordTapStage("restartMarkerMs")
                observedPlaybackRestartInBatch = true
                syncCachedPositionsFromRuntime()
                if hasFileLoaded, !isWaitingForExternalAudio, let observed = cachedRenderedVideoTime {
                    if tapQualification.baseline == nil {
                        _ = tapQualification.seedBaseline(position: observed, videoReady: true)
                    }
                    reportFirstFrameIfNeeded(at: observed)
                }
                shouldSyncState = true
                shouldFlushSurfaceResizeReconfig = true
                shouldUpdatePresentationActivity = true

            case .endFileEOF:
                invalidateTapMeasurement(reason: "eof")
                isEOFReached = true
                wantsPlayback = false
                immediateUnpauseInFlight = nil
                pendingPresentationWindowTrigger = nil
                shouldUpdatePresentationActivity = true
                publishPlaybackState(.ended)

            case let .endFileUnexpected(reasonCode, errorCode):
                guard !isStopped, !hasFailedCurrentMedia else { continue }
                let reasonLabel = Self.endFileReasonLabel(reasonCode)
                let diagMessage = "mpvEndFileUnexpected reason=\(reasonLabel)(\(reasonCode)) error=\(errorCode) hadFileLoaded=\(hasFileLoaded ? 1 : 0) hadFirstFrame=\(didReportFirstFrame ? 1 : 0) gen=\(generation)"
                if let source {
                    PlayerMetricsLog.record(
                        .manifestStage,
                        metricsID: source.metricsID,
                        title: source.title,
                        message: diagMessage)
                    PlayerMetricsLog.recordReleaseTerminalDiagnostic(
                        event: "mpvEndFileUnexpected",
                        metricsID: source.metricsID,
                        message: diagMessage)
                }
                recordTapAttemptFailure(reason: "endFileUnexpected(\(reasonLabel))")
                hasFileLoaded = false
                hasFailedCurrentMedia = true
                isWaitingForExternalAudio = false
                isWaitingForInitialExternalAudioOpen = false
                externalAudioWaitDeadline = nil
                disposeActiveBackupProbeLease()
                wantsPlayback = false
                isMPVPaused = true
                immediateUnpauseInFlight = nil
                cancelPresentationWindow()
                let reason = HLSBridgeFailureReason(
                    layer: .local,
                    category: .unknown,
                    statusCode: nil,
                    urlHost: nil,
                    rangeDescription: nil,
                    underlyingDescription: "mpvEndFileUnexpected(\(reasonLabel),\(errorCode))")
                lastPlaybackFailureReason = reason
                lastErrorMessage = reason.playbackMessage
                emitAndClearStartupMilestones(
                    outcome: .failed,
                    at: CACurrentMediaTime(),
                    sawPlaybackRestart: hasObservedPlaybackRestart,
                    failureType: "endFileUnexpected(\(reasonLabel),\(errorCode))",
                    recoveryAction: "none")
                Self.logger.error("mpv unexpected end_file reason=\(reasonLabel, privacy: .public) code=\(errorCode, privacy: .public) gen=\(generation, privacy: .public)")
                shouldUpdatePresentationActivity = true
                publishPlaybackState(.failed(reason.playbackMessage))
                onPlaybackIntentChange?(false)

            case let .referenceNativeQueueIssued(id):
                if let permit=queuedReferenceNativePermit,permit.id==id,permit.generation==generation {
                    referencePlaybackContext?.markNativeQueueIssued(permit)
                }
            case let .referenceNativeQueueRetired(id):
                guard let permit=queuedReferenceNativePermit,permit.id==id,permit.generation==generation else{continue}
                queuedReferenceNativePermit=nil;permit.retire()
                referenceSubmittedVideoPath=nil
                videoRangeRelay?.stop();videoRangeRelay=nil
                disposeActiveBackupProbeLease()
                isWaitingForExternalAudio=false;isWaitingForInitialExternalAudioOpen=false;externalAudioWaitDeadline=nil
                recordTapAttemptFailure(reason:"referenceNativeQueueRetired")
                emitAndClearStartupMilestones(outcome:.cancelled,at:CACurrentMediaTime(),sawPlaybackRestart:false)
                // Scope loss is not a network/representation failure. An old
                // generation is already discarded by the event receiver.
                let reason=HLSBridgeFailureReason(layer:.local,category:.cancelled,statusCode:nil,urlHost:nil,
                    rangeDescription:nil,underlyingDescription:"referenceNativeQueueRetired")
                lastPlaybackFailureReason=reason;lastErrorMessage=reason.playbackMessage;hasFailedCurrentMedia=true
                publishPlaybackState(.failed(reason.playbackMessage))
            case let .loadCommandResult(code, message, submittedAt):
                if code < 0 {
                    let redactedMessage = PlayerPerformanceCopyTextFormatter.redactedDiagnosticText(message)
                    recordTapAttemptFailure(reason: redactedMessage.isEmpty ? "loadCommandFailed(\(code))" : redactedMessage)
                    hasFailedCurrentMedia = true
                    isWaitingForExternalAudio = false
                    isWaitingForInitialExternalAudioOpen = false
                    externalAudioWaitDeadline = nil
                    disposeActiveBackupProbeLease()
                    wantsPlayback = false
                    cancelPresentationWindow()
                    let classified = MPVEndFileErrorCode.classifyEndFileError(
                        code: code,
                        message: redactedMessage,
                        hasFileLoaded: hasFileLoaded,
                        didReportFirstFrame: didReportFirstFrame)
                    let policyExcluded=message==MPVLoadRequest.mediaPolicyExcludedMessage
                    if policyExcluded {
                        videoRangeRelay?.stop(); videoRangeRelay = nil
                    }
                    let reason: HLSBridgeFailureReason = (policyExcluded || (classified.layer == .stream && classified.category == .unknown))
                        ? HLSBridgeFailureReason(
                            layer: .local,
                            category: .unknown,
                            statusCode: nil,
                            urlHost: nil,
                            rangeDescription: nil,
                            underlyingDescription: classified.underlyingDescription)
                        : classified
                    lastErrorMessage = redactedMessage
                    lastPlaybackFailureReason = reason
                    if !policyExcluded,let attemptedDirectVideoURL {
                        confirmedFailedDirectVideoURLs.insert(attemptedDirectVideoURL)
                    }
                    emitAndClearStartupMilestones(
                        outcome: .failed,
                        at: submittedAt,
                        sawPlaybackRestart: hasObservedPlaybackRestart,
                        failureType: "loadCommandFailed(\(code))",
                        recoveryAction: "none")
                    Self.logger.error("mpv loadfile failed code=\(code, privacy: .public) gen=\(generation, privacy: .public) error=\(redactedMessage, privacy: .public)")
                    publishPlaybackState(.failed(redactedMessage))
                } else {
                    recordTapStage("nativeLoadfileCallMs", at: submittedAt)
                    startupMilestones?.record(.loadCommandAccepted, at: submittedAt)
                }

            case let .endFileError(code, message, videoReceipt):
                let redactedMessage = PlayerPerformanceCopyTextFormatter.redactedDiagnosticText(message)
                recordTapAttemptFailure(reason: redactedMessage.isEmpty ? "endFileError(\(code))" : redactedMessage)
                hasFailedCurrentMedia = true
                isWaitingForExternalAudio = false
                isWaitingForInitialExternalAudioOpen = false
                externalAudioWaitDeadline = nil
                disposeActiveBackupProbeLease()
                wantsPlayback = false
                immediateUnpauseInFlight = nil
                cancelPresentationWindow()
                var classifiedReason = MPVEndFileErrorCode.classifyEndFileError(
                    code: code,
                    message: redactedMessage,
                    hasFileLoaded: hasFileLoaded,
                    didReportFirstFrame: didReportFirstFrame)
                if let videoReceipt, videoReceipt.attempt == .mobile(generation), !hasFileLoaded, !didReportFirstFrame,
                   videoReceipt.exactURL.absoluteString == attemptedDirectVideoURL?.absoluteString {
                    classifiedReason.directVideoOpenReceipt = videoReceipt
                }
                lastErrorMessage = redactedMessage
                lastPlaybackFailureReason = classifiedReason
                if !hasFileLoaded, let attemptedDirectVideoURL {
                    confirmedFailedDirectVideoURLs.insert(attemptedDirectVideoURL)
                }
                emitAndClearStartupMilestones(
                    outcome: .failed,
                    at: CACurrentMediaTime(),
                    sawPlaybackRestart: hasObservedPlaybackRestart,
                    failureType: "endFileError(\(code),\(classifiedReason.category.rawValue),videoOnlyProof=\(classifiedReason.directVideoOpenReceipt != nil))",
                    recoveryAction: "none")
                Self.logger.error("mpv playback error code=\(code, privacy: .public) category=\(classifiedReason.category.rawValue, privacy: .public) error=\(redactedMessage, privacy: .public)")
                publishPlaybackState(.failed(redactedMessage))

            case let .startupTapPositionAvailable(attempt):
                // Process after all state transitions in this batch, never from stale position payload.
                startupTapSignal = attempt
            case let .startupTapNativeArmed(context):
                if isCurrentGeneration(generation), tapAttempt == context.attempt, !tapDrawableArmed {
                    tapLastGate = "awaitingPresentedDrawable"
                    recordTapStage("videoAdvanceMs", at: context.armedAt)
                    tapDrawableArmed = true
                }
            case let .timePos(seconds, epoch):
                guard acceptsPositionEvent(epoch), seconds.isFinite, seconds >= 0 else { continue }
                // Startup qualification still uses native cache snapshots, not queued time-pos events.
                let previous = cachedCurrentTime
                cachedCurrentTime = seconds
                if hasFileLoaded, !isMPVPaused || hasObservedPlaybackRestart {
                    cachedRenderedVideoTime = seconds
                }
                if hasFileLoaded, !didReportFirstFrame, !isWaitingForExternalAudio,
                   hasObservedPlaybackRestart || (seconds > 0 && previous != seconds)
                {
                    reportFirstFrameIfNeeded(at: seconds)
                }
                if presentationWindowLock.withLockUnchecked({ $0.tracker.isActive }) {
                    let fence = MPVPresentationFence(
                        playbackGeneration: playbackGeneration,
                        seekGeneration: currentSeekFenceGeneration)
                    let activeToken = activePresentationWindowToken
                    presentationWindowLock.withLockUnchecked { state in
                        guard let activeToken, state.ownerContext?.token == activeToken else { return }
                        state.tracker.recordTimePosProxy(seconds, fence: fence)
                    }
                }

            case let .duration(seconds):
                if seconds.isFinite, seconds > 0 {
                    cachedDuration = seconds
                }

            case let .pause(paused):
                isMPVPaused = paused
                if !paused { immediateUnpauseInFlight = nil }
                shouldSyncState = true
                shouldUpdatePresentationActivity = true

            case let .pausedForCache(buffering):
                let wasPausedForCache = isPausedForCache
                isPausedForCache = buffering
                shouldUpdatePresentationActivity = true
                let now = CACurrentMediaTime()
                let stallDurationMs = stallSummaryTracker.transition(isPausedForCache: buffering, at: now)
                if buffering, !wasPausedForCache {
                    armAnomalyTelemetryWindow(trigger: "cacheStall", generation: generation)
                } else {
                    if wasPausedForCache, !buffering {
                        observedStallRecoveryInBatch = true
                    }
                    if let stallDurationMs {
                    let capturedRate = currentRate
                    let capturedAudioState = telemetryAudioStateLabel()
                    let capturedMode = videoRangeRelay != nil ? "relay" : "direct"
                    let capturedOriginHost = source?.videoURL?.host ?? source?.audioURL?.host
                    let capturedCacheAhead = currentBufferAheadSeconds
                    let capturedMetricsID = source?.metricsID ?? ""
                    let capturedTitle = source?.title ?? ""
                    #if canImport(Libmpv)
                        if let bridge = runtime {
                            bridge.readTelemetrySample(forGeneration: generation) { sample in
                                Task { @MainActor in
                                    let message = MPVStallSummaryTracker.formatSummary(
                                        durationMs: stallDurationMs,
                                        cacheAheadSeconds: sample.demuxerCacheDuration ?? capturedCacheAhead,
                                        rate: capturedRate,
                                        audioState: capturedAudioState,
                                        mode: capturedMode,
                                        originHost: capturedOriginHost,
                                        sample: sample)
                                    if !capturedMetricsID.isEmpty {
                                        PlayerMetricsLog.record(.manifestStage, metricsID: capturedMetricsID,
                                                                title: capturedTitle, message: message)
                                    }
                                }
                            }
                        } else {
                            emitCacheStallSummary(durationMs: stallDurationMs, sample: .empty)
                        }
                    #else
                        emitCacheStallSummary(durationMs: stallDurationMs, sample: .empty)
                    #endif
                    }
                }
                shouldSyncState = true

            case let .eofReached(reached):
                isEOFReached = reached
                if reached {
                    pendingPresentationWindowTrigger = nil
                }
                shouldUpdatePresentationActivity = true
                if reached, hasFileLoaded, !hasFailedCurrentMedia {
                    wantsPlayback = false
                    publishPlaybackState(.ended)
                } else {
                    shouldSyncState = true
                }

            case let .videoWidth(width):
                if width > 0, cachedVideoWidth != width {
                    cachedVideoWidth = width
                    shouldFlushSurfaceResizeReconfig = true
                    shouldRefreshHostFrame = true
                }

            case let .videoHeight(height):
                if height > 0, cachedVideoHeight != height {
                    cachedVideoHeight = height
                    shouldFlushSurfaceResizeReconfig = true
                    shouldRefreshHostFrame = true
                }

            case let .hwdecCurrent(value):
                cachedHwdecCurrent = value

            case let .coreIdle(idle):
                isCoreIdle = idle
                shouldSyncState = true
                shouldUpdatePresentationActivity = true

            case let .videoSigPeak(sigPeak):
                applyObservedVideoSigPeak(sigPeak)
            }
        }

        if shouldRefreshHostFrame {
            refreshSurfaceLayout()
        }
        if shouldFlushSurfaceResizeReconfig {
            flushPendingSurfaceResizeReconfigIfNeeded()
        }
        if shouldSyncState {
            syncDerivedPlaybackState()
        }
        if shouldUpdatePresentationActivity {
            let now = CACurrentMediaTime()
            if observedPlaybackRestartInBatch, pendingPresentationWindowTrigger == .seek {
                pendingPresentationWindowTrigger = nil
                if wantsPlayback, !isEOFReached, source?.playbackContentMode != .audioOnly {
                    requestPresentationWindow(trigger: .seek, at: now)
                }
            } else if observedStallRecoveryInBatch, wantsPlayback, !isEOFReached,
                      source?.playbackContentMode != .audioOnly
            {
                requestPresentationWindow(trigger: .stall, at: now)
            }
            syncPresentationWindowActivityAndPending(at: now)
        }
        #if canImport(Libmpv)
            if let attempt=startupTapSignal, isCurrentGeneration(generation), tapAttempt==attempt, !tapDrawableArmed,
               let latest=runtime?.consumeStartupTapPositionSignal(forGeneration:generation,attempt:attempt) {
                observeTapPositionSnapshot(latest, observationSource: "nativeWake")
            } else if shouldSyncState, isCurrentGeneration(generation), tapAttempt != nil, !tapDrawableArmed,
                      tapQualification.baseline == nil,
                      let latest=runtime?.latestPositionSnapshot(forGeneration:generation) {
                observeTapPositionSnapshot(latest, observationSource: "existingSnapshot")
            }
        #endif
    }

    @discardableResult
    private func handleMetalDrawableSizeChanged(_ size: CGSize) -> Bool {
        if referenceAudioAdmission?.token.permitsConsumption == true {
            if !MPVSurfaceResizePolicy.isValidDrawableSize(size) { retireReferenceAudioAdmission() }
        } else if MPVSurfaceResizePolicy.isValidDrawableSize(size) {
            confirmPendingReferenceAudioPresentationIfSurfaceReady()
        }
        guard MPVSurfaceResizePolicy.needsDrawableReconfig(
            size, since: lastReconfiguredDrawableSize, pending: pendingSurfaceResizeReconfig)
        else { return false }

        guard hasFileLoaded,
              !isVideoSurfaceSuspendedForBackgroundPlayback,
              source?.playbackContentMode != .audioOnly,
              cachedVideoWidth > 2,
              cachedVideoHeight > 2,
              !isStopped
        else {
            pendingSurfaceResizeReconfig = true
            return false
        }

        lastReconfiguredDrawableSize = size
        pendingSurfaceResizeReconfig = false
        guard Self.surfaceResizeNeedsLegacyCrop(
            nativeResizeEvents: Self.hasMoltenVKNativeResizeEvents,
            canRenderOnPlaybackFrame: wantsPlayback && !isMPVPaused && !isPausedForCache && !isCoreIdle
        ) else { return false }
        usesAlternateResizeCrop.toggle()
        let crop = Self.surfaceResizeCropOption(
            videoWidth: cachedVideoWidth,
            videoHeight: cachedVideoHeight,
            useAlternateCrop: usesAlternateResizeCrop)
        #if canImport(Libmpv)
            runtime?.triggerSurfaceResizeReconfig(
                cropOption: crop,
                refreshPausedFrame: isMPVPaused || !wantsPlayback)
        #else
            _ = crop
        #endif
        return true
    }

    @discardableResult
    private func flushPendingSurfaceResizeReconfigIfNeeded() -> Bool {
        guard hasFileLoaded,
              !isVideoSurfaceSuspendedForBackgroundPlayback,
              source?.playbackContentMode != .audioOnly,
              cachedVideoWidth > 2,
              cachedVideoHeight > 2,
              !isStopped
        else { return false }

        let currentSize = hostView.currentDrawablePixelSize
        guard MPVSurfaceResizePolicy.needsDrawableReconfig(
            currentSize, since: lastReconfiguredDrawableSize, pending: pendingSurfaceResizeReconfig)
        else { return false }
        return handleMetalDrawableSizeChanged(currentSize)
    }

    func applyObservedVideoSigPeak(_ sigPeak: Double) {
        guard sigPeak.isFinite, sigPeak > 0 else { return }
        let wantsEDR = Self.shouldEnableExtendedDynamicRange(
            sigPeak: sigPeak,
            isAudioOnly: source?.playbackContentMode == .audioOnly)
        if hostView.metalLayer.wantsExtendedDynamicRangeContent != wantsEDR {
            hostView.metalLayer.wantsExtendedDynamicRangeContent = wantsEDR
        }
    }

    // MARK: - App Lifecycle GPU Protection

    private func registerAppLifecycleObserversIfNeeded() {
        guard lifecycleObservers.isEmpty else { return }
        let center = NotificationCenter.default
        let resignObserver = center.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleAppWillResignActive() }
        }
        let backgroundObserver = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleAppDidEnterBackground() }
        }
        let activeObserver = center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleAppDidBecomeActive() }
        }
        let windowResignObserver=center.addObserver(forName:UIWindow.didResignKeyNotification,object:nil,queue:.main){[weak self] note in
            let identity=(note.object as AnyObject?).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {if let self,let window=self.hostView.window,ObjectIdentifier(window)==identity {self.retireReferenceAudioAdmission()}}
        }
        let windowHiddenObserver=center.addObserver(forName:UIWindow.didBecomeHiddenNotification,object:nil,queue:.main){[weak self] note in
            let identity=(note.object as AnyObject?).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {if let self,let window=self.hostView.window,ObjectIdentifier(window)==identity {self.retireReferenceAudioAdmission()}}
        }
        lifecycleObservers = [resignObserver, backgroundObserver, activeObserver,windowResignObserver,windowHiddenObserver]
    }

    nonisolated private func removeAppLifecycleObservers() {
        let observers = lifecycleObservers
        lifecycleObservers = []
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func handleAppWillResignActive() {
        if tapAttempt != nil || activeForegroundStartupGrant != nil || videoStartupAuthorizationSeed?.foregroundGrant != nil || referenceAudioAdmission != nil || referenceReadyTransportAuthority != nil {
            invalidateTapMeasurement(reason: "inactive")
        } else {
            videoRangeRelay?.discardVideoStartupHandoff()
        }
        // Keep video output alive across transient inactive overlays (Control Center,
        // Notification Center, Face ID, permission alerts). GPU suspension runs
        // synchronously on `didEnterBackground`, which is when iOS forbids Metal submits.
    }

    private func handleAppDidEnterBackground() {
        guard !isStopped else { return }
        invalidateTapMeasurement(reason: "background")
        isVideoSurfaceSuspendedForBackgroundPlayback = true
        updatePresentationActivity()
        #if canImport(Libmpv)
            runtime?.suspendVideoOutputSynchronously(pausePlayback: !isBackgroundPlaybackEnabled)
        #endif
    }

    private func handleAppDidBecomeActive() {
        restoreSuspendedVideoSurfaceIfNeeded(requiresNotStopped: true)
    }

    private func restoreSuspendedVideoSurfaceIfNeeded(requiresNotStopped: Bool) {
        guard isVideoSurfaceSuspendedForBackgroundPlayback else { return }
        if requiresNotStopped, isStopped { return }
        isVideoSurfaceSuspendedForBackgroundPlayback = false
        guard !isStopped else {
            updatePresentationActivity()
            return
        }
        #if canImport(Libmpv)
            if source?.playbackContentMode != .audioOnly {
                runtime?.setVideoTrackMode("auto")
            }
        #endif
        refreshSurfaceLayout()
        pendingSurfaceResizeReconfig = true
        let didTriggerResizeReconfig = flushPendingSurfaceResizeReconfigIfNeeded()
        #if canImport(Libmpv)
            if !didTriggerResizeReconfig,
               hasFileLoaded,
               source?.playbackContentMode != .audioOnly,
               isMPVPaused || !wantsPlayback
            {
                runtime?.refreshPausedFrameIfNeeded()
            }
        #endif
        updatePresentationActivity()
    }

    private func syncDerivedPlaybackState() {
        guard !isStopped, !hasFailedCurrentMedia else { return }
        if isEOFReached, hasFileLoaded {
            publishPlaybackState(.ended)
            return
        }
        guard hasFileLoaded else {
            publishPlaybackState(.preparing)
            return
        }
        if wantsPlayback {
            if isPausedForCache || isAwaitingAudioSessionActivation || isBlockedByAudioSessionActivation || isMPVPaused || isCoreIdle {
                publishPlaybackState(.buffering)
            } else {
                onLoadingProgressChange?(1.0)
                publishPlaybackState(.playing)
            }
        } else if lastPlaybackState != .ready, lastPlaybackState != .ended {
            publishPlaybackState(.paused)
        }
    }

    private func emitAndClearStartupMilestones(
        outcome: MPVStartupMilestones.Outcome,
        at endedAt: CFTimeInterval,
        sawPlaybackRestart: Bool,
        failureType: String? = nil,
        recoveryAction: String? = nil
    ) {
        guard let milestones = startupMilestones else { return }
        startupMilestones = nil
        guard let source else { return }
        let shouldEmit = outcome == .failed
            || UserDefaults.standard.bool(forKey: LibraryStore.playerPerformanceOverlayEnabledKey)
        guard shouldEmit else { return }
        let fields = milestones.fields(
            outcome: outcome,
            endedAt: endedAt,
            sawPlaybackRestart: sawPlaybackRestart,
            failureType: failureType,
            recoveryAction: recoveryAction)
        let summary = fields.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        PlayerMetricsLog.record(
            .manifestStage,
            metricsID: source.metricsID,
            message: PlayerPerformanceCopyTextFormatter.redactedDiagnosticText("mpvStartupMilestones \(summary)"))
    }

    // Proof is deliberately conservative: a physically presented drawable
    // acquired after current-generation video track + playback progression.
    // Exact frame pixels/PTS and obscuring SwiftUI overlays remain unknown.
    private func recordTapStage(_ name:String,at:Double=CACurrentMediaTime()){
        if let observation=resumeFrameObservation, observation.generation==playbackGeneration {
            let token=observation.token
            StartupTapMeasurementLedger.shared.stage(token.tap,attempt:token.attempt,name:name,at:at)
        } else if let intent=source?.startupTapIntent, let attempt=tapAttempt {
            StartupTapMeasurementLedger.shared.stage(intent,attempt:attempt,name:name,at:at)
        }
    }
    @discardableResult
    private func installStartupTapPresentationGate(for attempt: UUID) -> MPVStartupTapPresentationGate {
        let owner = ObjectIdentifier(self)
        tapPresentationGate?.invalidate()
        tapPresentationLayer?.setPresentationHandler(slot: .startupTap, owner: owner, handler: nil)
        let gate = MPVStartupTapPresentationGate(attempt: attempt)
        tapPresentationGate = gate
        bindStartupTapPresentationHandler(gate: gate, to: hostView.metalLayer)
        return gate
    }

    private func bindStartupTapPresentationHandler(gate: MPVStartupTapPresentationGate, to layer: MPVMetalLayer) {
        let owner = ObjectIdentifier(self)
        if let previousLayer = tapPresentationLayer, previousLayer !== layer {
            previousLayer.setPresentationHandler(slot: .startupTap, owner: owner, handler: nil)
        }
        tapPresentationLayer = layer
        // Unpresented/zero callbacks and pre-arm presentations return immediately without
        // claiming. Only one valid timestamp >= armedAt schedules a MainActor handoff.
        layer.setPresentationHandler(slot: .startupTap, owner: owner) { [weak self, weak layer, gate] presentedAt in
            let observedAt = CACurrentMediaTime()
            guard let claim = gate.evaluatePresentation(presentedAt: presentedAt, observedAt: observedAt) else { return }
            Task { @MainActor [weak self, weak layer] in
                self?.completeTapDrawableQualification(claim: claim, layer: layer, owner: owner)
            }
        }
    }

    private func syncStartupTapPresentationHandlerIfNeeded() {
        guard let attempt = tapAttempt,
              let gate = tapPresentationGate,
              gate.attempt == attempt,
              !gate.isInvalidated
        else { return }
        if tapPresentationLayer !== hostView.metalLayer {
            bindStartupTapPresentationHandler(gate: gate, to: hostView.metalLayer)
        }
    }

    private func completeTapDrawableQualification(
        claim: MPVStartupTapPresentationGate.Claim,
        layer: MPVMetalLayer?,
        owner: ObjectIdentifier
    ) {
        let context = claim.context
        let isNativeArmedClaim = context.observationSource.hasPrefix("native")
            && context.observationSource != "nativeWake"
            && tapPresentationGate?.attempt == context.attempt
            && tapPresentationGate?.isClaimed == true
            && tapPresentationGate?.isInvalidated != true
        guard let layer, tapAttempt == context.attempt, tapDrawableArmed || isNativeArmedClaim else { return }
        if !tapDrawableArmed {
            tapLastGate = "awaitingPresentedDrawable"
            recordTapStage("videoAdvanceMs", at: context.armedAt)
            tapDrawableArmed = true
        }
        guard hostView.metalLayer === layer else {
            layer.setPresentationHandler(slot: .startupTap, owner: owner, handler: nil)
            invalidateTapMeasurement(reason: "presentationLayerChanged")
            return
        }
        guard isCurrentGeneration(context.generation),
              currentSeekFenceGeneration == context.seek,
              StartupTapMeasurementLedger.shared.active(context.intent, attempt: context.attempt)
        else {
            invalidateTapMeasurement(reason: "presentationFenceChanged")
            return
        }
        guard isTapSurfaceEligible(),
              wantsPlayback,
              !hasFailedCurrentMedia,
              isNativeArmedClaim || (!isPausedForCache && !isMPVPaused && !isWaitingForExternalAudio)
        else {
            invalidateTapMeasurement(reason: "presentationSurfaceOrPlaybackChanged")
            return
        }
        #if canImport(Libmpv)
        guard let latest = runtime?.latestPositionSnapshot(forGeneration: context.generation),
              latest.isFileLoaded,
              latest.requestedSeekTarget == nil,
              latest.seekGeneration == context.runtimeSeekEpoch
        else {
            invalidateTapMeasurement(reason: "presentationRuntimeSeekChanged")
            return
        }
        #endif
        StartupTapMeasurementLedger.shared.evidence(context.intent, values: [
            "qualificationGate": "qualified",
            "positionEvidence": "nativePositionCacheDistinctSamples",
            "positionSignal": context.observationSource,
            "lastNativePositionMs": String(format: "%.1f", (context.nativeAt - context.intent.at) * 1000)
        ])
        clearTapDrawableMeasurement()
        StartupTapMeasurementLedger.shared.complete(
            context.intent,
            attempt: context.attempt,
            presentedAt: claim.presentedAt,
            armedAt: context.armedAt,
            observedAt: claim.observedAt)
    }

    private func clearTapDrawableMeasurement(){
        let owner = ObjectIdentifier(self)
        tapPresentationGate?.invalidate()
        tapPresentationGate = nil
        tapPresentationLayer?.setPresentationHandler(slot:.startupTap,owner:owner,handler:nil)
        tapPresentationLayer = nil
        hostView.metalLayer.setPresentationHandler(slot:.startupTap,owner:owner,handler:nil)
        #if canImport(Libmpv)
        if let attempt=tapAttempt {runtime?.clearStartupTapPositionSignal(forGeneration:playbackGeneration,attempt:attempt)}
        #endif
        tapAttempt=nil;tapQualification=StartupDrawableQualification();tapPositionFence=StartupTapPositionFence()
        tapLastNativeObservationAt=nil
        tapVideoReconfigured=false;tapDrawableArmed=false;tapLastGate="awaitingPositionCache"
    }
    private func invalidateTapMeasurement(reason:String){
        // An automatic initial seek is part of a history start. Explicit user seek is
        // fenced in the view model; ordinary pause/background/navigation are not startup.
        if reason != "seek", let observation=resumeFrameObservation, observation.generation==playbackGeneration {
            let token=observation.token
            if StartupTapMeasurementLedger.shared.active(token.tap,attempt:token.attempt) {
                StartupTapMeasurementLedger.shared.invalidate(token.tap,reason:reason)
            }
            resumeFrameObservation=nil
        }
        videoRangeRelay?.cancelNativeBodyHealthSample()
        videoRangeRelay?.discardVideoStartupHandoff()
        retireForegroundStartupGrant()
        if let intent=source?.startupTapIntent,tapAttempt != nil{
            StartupTapMeasurementLedger.shared.evidence(intent,values:["qualificationGate":tapLastGate])
            StartupTapMeasurementLedger.shared.invalidate(intent,reason:reason)
        }
        clearTapDrawableMeasurement()
    }
    private func recordTapAttemptFailure(reason:String){
        if let observation=resumeFrameObservation, observation.generation==playbackGeneration {
            let token=observation.token
            StartupTapMeasurementLedger.shared.recordAttemptFailure(token.tap,bvid:token.tap.bvid,cid:token.cid,attempt:token.attempt,reason:reason)
        }
        videoRangeRelay?.cancelNativeBodyHealthSample()
        videoRangeRelay?.discardVideoStartupHandoff()
        retireForegroundStartupGrant()
        if let intent=source?.startupTapIntent,let attempt=tapAttempt{
            let redacted=PlayerPerformanceCopyTextFormatter.redactedDiagnosticText(reason)
            let trimmed=redacted.trimmingCharacters(in:.whitespacesAndNewlines)
            let boundedReason=trimmed.isEmpty ? "playbackFailed" : String(trimmed.prefix(120))
            StartupTapMeasurementLedger.shared.evidence(intent,attempt:attempt,values:["qualificationGate":tapLastGate])
            StartupTapMeasurementLedger.shared.recordAttemptFailure(intent,attempt:attempt,reason:boundedReason)
        }
        clearTapDrawableMeasurement()
    }
    #if DEBUG
    func debugRecordTapAttemptFailureForTest(
        source: PlayerStreamSource,
        attempt: UUID,
        reason: String
    ) {
        self.source = source
        self.tapAttempt = attempt
        recordTapAttemptFailure(reason: reason)
    }
    var debugHasActiveTapAttemptForTest: Bool { tapAttempt != nil }
    #endif
    private func isTapSurfaceEligible()->Bool{
        guard let viewModel, !viewModel.isTerminated,!viewModel.isStandbyPrewarm,!viewModel.isPictureInPictureActive,
            ActivePlaybackCoordinator.shared.isActive(viewModel),
            !isVideoSurfaceSuspendedForBackgroundPlayback,
            UIApplication.shared.applicationState == .active,
            let window=hostView.window,!window.isHidden,window.alpha>0,
            !hostView.bounds.isEmpty,hostView.convert(hostView.bounds,to:window).intersects(window.bounds)
        else{return false}
        var ancestor:UIView?=hostView
        while let view=ancestor{
            if view.isHidden || view.alpha<=0.01{return false}
            ancestor=view.superview
        }
        return true
    }
    private func observeTapPositionSnapshot(_ latest:MPVPositionCacheState, observationSource:String) {
        guard !tapDrawableArmed, let attempt=tapAttempt, let intent=source?.startupTapIntent else{return}
        guard StartupTapMeasurementLedger.shared.active(intent,attempt:attempt) else {
            invalidateTapMeasurement(reason:"expiredOrSuperseded");return
        }
        guard let position=latest.visibleTimePos,let nativeAt=latest.startupTapObservationTime(for:attempt) else{return}
        observeTapVideoAdvance(position,runtimeGeneration:latest.generation,fileLoaded:latest.isFileLoaded,
            seekPending:latest.requestedSeekTarget != nil,runtimeSeekEpoch:latest.seekGeneration,nativeAt:nativeAt,
            observationSource:observationSource)
    }
    private func observeTapVideoAdvance(_ position:Double,runtimeGeneration:Int,fileLoaded:Bool,
        seekPending:Bool,runtimeSeekEpoch:UInt64,nativeAt:CFTimeInterval,observationSource:String){
        #if !targetEnvironment(simulator)
        guard !tapDrawableArmed,let intent=source?.startupTapIntent,let attempt=tapAttempt else{return}
        guard StartupTapMeasurementLedger.shared.active(intent,attempt:attempt) else{
            invalidateTapMeasurement(reason:"expiredOrSuperseded");return
        }
        guard isTapSurfaceEligible() else{tapLastGate="surfaceIneligible";return}
        guard hasFileLoaded,fileLoaded else{tapLastGate="fileNotLoaded";return}
        guard tapVideoReconfigured,cachedVideoWidth>1,cachedVideoHeight>1 else{tapLastGate="videoNotConfigured";return}
        guard hasObservedPlaybackRestart else{tapLastGate="restartMissing";return}
        guard wantsPlayback,!isMPVPaused,!isCoreIdle,!isWaitingForExternalAudio,!isPausedForCache,!hasFailedCurrentMedia
        else{tapLastGate="playbackNotAdvancing";return}
        switch tapPositionFence.inspect(generationMatches:runtimeGeneration==playbackGeneration,
            fileLoaded:fileLoaded,seekPending:seekPending,seekEpoch:runtimeSeekEpoch){
        case .wait:tapLastGate="positionFencePending";return
        case .seekChanged:invalidateTapMeasurement(reason:"runtimeSeekChanged");return
        case .sample:break
        }
        let armedAt=CACurrentMediaTime()
        guard nativeAt.isFinite,nativeAt>=intent.at,nativeAt<=armedAt,
              tapLastNativeObservationAt.map({nativeAt>$0}) ?? true else{return}
        tapLastNativeObservationAt=nativeAt
        // Distinct monotonic native samples prove progression; arm uses current
        // MainActor time, never the earlier observation timestamp as presentation time.
        guard tapQualification.observe(position:position,videoReady:true,at:nativeAt) else{
            tapLastGate="awaitingDistinctPosition";return
        }
        tapLastGate="awaitingPresentedDrawable"
        recordTapStage("videoAdvanceMs",at:armedAt)
        tapDrawableArmed=true
        #if canImport(Libmpv)
        runtime?.clearStartupTapPositionSignal(forGeneration:playbackGeneration,attempt:attempt)
        #endif
        let generation=playbackGeneration,seek=currentSeekFenceGeneration
        let gate: MPVStartupTapPresentationGate
        if let existing=tapPresentationGate, existing.attempt==attempt, !existing.isInvalidated {
            gate=existing
            syncStartupTapPresentationHandlerIfNeeded()
        } else {
            gate=installStartupTapPresentationGate(for:attempt)
        }
        gate.arm(
            intent:intent,
            armedAt:armedAt,
            generation:generation,
            seek:seek,
            runtimeSeekEpoch:runtimeSeekEpoch,
            nativeAt:nativeAt,
            observationSource:observationSource)
        #endif
    }

    private func reportFirstFrameIfNeeded(at time: TimeInterval) {
        guard !didReportFirstFrame, !isStopped, !isWaitingForExternalAudio else { return }
        didReportFirstFrame = true
        #if canImport(Libmpv)
            runtime?.markFirstFrameReported(generation: playbackGeneration)
        #endif
        let frameAt = CACurrentMediaTime()
        if let observation=resumeFrameObservation, observation.generation==playbackGeneration {
            let token=observation.token
            StartupTapMeasurementLedger.shared.recordResumeFrame(token, source:.mpvEngine, at:frameAt)
        }
        let sawPlaybackRestart = hasObservedPlaybackRestart
        let audioWaiting = isWaitingForExternalAudio
        // Snapshot reflects engine restart + external-audio gate only — NOT physical display presentation
        // or true hardware-decoded first frame (simulator stubs are proxy-only).
        let engineRestartWithAudioGateOpen = sawPlaybackRestart && !audioWaiting
        let safeTime = time.isFinite && time >= 0 ? time : 0
        onLoadingProgressChange?(1.0)
        onFirstFrame?(safeTime)
        if let source {
            let audioOrigin = audioReadyTelemetryGeneration == playbackGeneration ? "ready" : (audioWaiting ? "waiting" : "unknown")
            PlayerMetricsLog.record(
                .manifestStage,
                metricsID: source.metricsID,
                message: "mpvFirstFrameSplit gen=\(playbackGeneration) engineMarkerOnly=true sawPlaybackRestart=\(sawPlaybackRestart) audioWaiting=\(audioWaiting) engineRestartWithAudioGateOpen=\(engineRestartWithAudioGateOpen) audioReadyState=\(audioOrigin)")
        }
        emitAndClearStartupMilestones(
            outcome: .engineMarker,
            at: frameAt,
            sawPlaybackRestart: sawPlaybackRestart)
    }

    private func startMPVPlaybackNow() {
        guard canActivatePlaybackAudio, hasMedia, wantsPlayback, !hasFailedCurrentMedia, !isAwaitingAudioSessionActivation else { return }
        guard audioSession.isActiveForPlayback else {
            isBlockedByAudioSessionActivation = true
            publishPlaybackState(.buffering)
            return
        }
        isBlockedByAudioSessionActivation = false
        syncImmediateUnpauseAllowed()
        applyAudioStateToMPV()
        guard !isWaitingForExternalAudio else {
            publishPlaybackState(.buffering)
            return
        }
        if hasActiveImmediateUnpauseInFlight {
            if hasFileLoaded, !isPausedForCache, !isCoreIdle {
                publishPlaybackState(.playing)
            } else {
                publishPlaybackState(.buffering)
            }
            return
        }
        #if canImport(Libmpv)
            startupMilestones?.record(.unpauseRequested, at: CACurrentMediaTime())
            runtime?.setPaused(false, generation: playbackGeneration)
        #endif
        if source?.playbackContentMode != .audioOnly {
            if !didReportFirstFrame {
                requestPresentationWindow(trigger: .firstFrame)
            } else if !(pendingPresentationWindowTrigger == .seek && !hasObservedPlaybackRestart) {
                requestPresentationWindow(trigger: .resume)
            }
        }
        if hasFileLoaded, !isPausedForCache, !isCoreIdle {
            publishPlaybackState(.playing)
        } else {
            publishPlaybackState(.buffering)
        }
    }

    private func telemetryAudioStateLabel() -> String {
        if isWaitingForExternalAudio { return "waiting" }
        if lastErrorMessage == DASHAudioRecovery.exhausted { return "exhausted" }
        if source?.audioURL == nil && source?.playbackContentMode != .audioOnly { return "none" }
        return "ready"
    }

    private func emitCacheStallSummary(durationMs: Double, sample: MPVTelemetrySample, terminalReason: String? = nil) {
        guard let source, !source.metricsID.isEmpty else { return }
        let message = MPVStallSummaryTracker.formatSummary(
            durationMs: durationMs,
            cacheAheadSeconds: sample.demuxerCacheDuration ?? currentBufferAheadSeconds,
            rate: currentRate,
            audioState: telemetryAudioStateLabel(),
            mode: videoRangeRelay != nil ? "relay" : "direct",
            originHost: source.videoURL?.host ?? source.audioURL?.host,
            sample: sample,
            terminalReason: terminalReason)
        PlayerMetricsLog.record(.manifestStage, metricsID: source.metricsID, title: source.title, message: message)
    }

    private func cancelAnomalyTelemetryWindow() {
        anomalyTelemetryTask?.cancel()
        anomalyTelemetryTask = nil
        anomalyTelemetryWindow.cancel()
    }

    private func armAnomalyTelemetryWindow(trigger: String, generation: Int) {
        guard isCurrentGeneration(generation) else { return }
        #if canImport(Libmpv)
            guard let bridge = runtime else { return }
            let now = CACurrentMediaTime()
            guard anomalyTelemetryWindow.arm(trigger: trigger, generation: generation, at: now) else { return }
            anomalyTelemetryTask?.cancel()
            anomalyTelemetryTask = Task { @MainActor [weak self] in
                var previousOffset: TimeInterval = 0
                for offset in MPVBoundedTelemetryWindow.sampleOffsetsSeconds {
                    let delay = max(0, offset - previousOffset)
                    previousOffset = offset
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    guard !Task.isCancelled, let self, self.isCurrentGeneration(generation) else { return }
                    let sample: MPVTelemetrySample = await withCheckedContinuation { continuation in
                        bridge.readTelemetrySample(forGeneration: generation) { value in
                            continuation.resume(returning: value)
                        }
                    }
                    guard !Task.isCancelled, self.isCurrentGeneration(generation) else { return }
                    let summary = self.anomalyTelemetryWindow.recordSample(
                        sample,
                        generation: generation,
                        at: CACurrentMediaTime(),
                        rate: self.currentRate,
                        mode: self.videoRangeRelay != nil ? "relay" : "direct",
                        originHost: self.source?.videoURL?.host ?? self.source?.audioURL?.host)
                    if let summary {
                        if let source = self.source, !source.metricsID.isEmpty {
                            PlayerMetricsLog.record(.manifestStage, metricsID: source.metricsID,
                                                    title: source.title, message: summary)
                        }
                        self.anomalyTelemetryTask = nil
                        return
                    }
                }
                self?.anomalyTelemetryTask = nil
            }
        #else
            _ = trigger
        #endif
    }

    private func pauseInternal(deactivatesAudioSession: Bool, notifiesStateChange: Bool, usesSoftNavigationFadeOut: Bool = false) {
        guard !isStopped else { return }
        retireReferenceRetainedAudio()
        if activeForegroundStartupGrant != nil || videoStartupAuthorizationSeed?.foregroundGrant != nil || referenceAudioAdmission != nil || referenceReadyTransportAuthority != nil {
            retireForegroundStartupGrant()
        }
        pendingPresentationWindowTrigger = nil
        cancelAnomalyTelemetryWindow()
        invalidateAudioSessionActivation()
        wantsPlayback = false
        immediateUnpauseInFlight = nil
        updatePresentationActivity()
        onPlaybackIntentChange?(false)
        #if canImport(Libmpv)
            if usesSoftNavigationFadeOut {
                runtime?.softMuteAndPauseForNavigation()
            } else {
                runtime?.setPaused(true)
            }
        #endif
        if deactivatesAudioSession {
            deactivateAudioSessionIfPossible()
        }
        if notifiesStateChange {
            publishPlaybackState(.paused)
        } else {
            lastPlaybackState = .paused
        }
    }

    private func dispatchNextLiveScrub() {
        guard hasMedia, let target = pendingLiveScrubTarget else { return }
        pendingLiveScrubTarget = nil
        isLiveScrubInFlight = true
        liveScrubGeneration &+= 1
        let scrubGen = liveScrubGeneration
        let playGen = playbackGeneration

        #if canImport(Libmpv)
            if let bridge = runtime {
                bridge.seek(to: target, keyframesOnly: true) { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self, self.isCurrentGeneration(playGen), self.liveScrubGeneration == scrubGen else {
                            return
                        }
                        self.isLiveScrubInFlight = false
                        if self.pendingLiveScrubTarget != nil {
                            self.dispatchNextLiveScrub()
                        }
                    }
                }
                return
            }
        #endif
        isLiveScrubInFlight = false
    }

    func cancelLiveScrubPreview() {
        liveScrubGeneration &+= 1
        isLiveScrubInFlight = false
        pendingLiveScrubTarget = nil
    }

    private func resolvedMPVAudioState() -> (volumePercent: Double, isMuted: Bool) {
        if isTemporaryAudioSuppressed {
            return (0, true)
        }
        return (Double(targetVolume) * 100.0, targetMuted)
    }

    private func applyAudioStateToMPV() {
        let state = resolvedMPVAudioState()
        #if canImport(Libmpv)
            runtime?.setAudioState(volumePercent: state.volumePercent, isMuted: state.isMuted)
        #else
            _ = state
        #endif
    }

    private func effectiveDuration(durationHint: TimeInterval?) -> TimeInterval {
        if let cachedDuration, cachedDuration.isFinite, cachedDuration > 0 { return cachedDuration }
        if let durationHint, durationHint.isFinite, durationHint > 0 { return durationHint }
        if let sourceHint = source?.durationHint, sourceHint.isFinite, sourceHint > 0 { return sourceHint }
        return 0
    }

    private func clampSeekTime(_ time: TimeInterval, durationHint: TimeInterval?) -> TimeInterval {
        guard time.isFinite else { return 0 }
        let duration = effectiveDuration(durationHint: durationHint)
        if duration > 0 {
            return min(max(time, 0), duration)
        }
        return max(time, 0)
    }

    private func acceptsPositionEvent(_ epoch: UInt64) -> Bool {
        #if DEBUG
            if debugAcceptsPositionEventForTests { return true }
        #endif
        #if canImport(Libmpv)
            guard let state = runtime?.latestPositionSnapshot(forGeneration: playbackGeneration) else { return false }
            return state.seekGeneration == epoch && state.requestedSeekTarget == nil
        #else
            return false
        #endif
    }

    private func syncCachedPositionsFromRuntime(refreshCache: Bool = false) {
        #if canImport(Libmpv)
            guard let runtime, !isStopped else {
                clearCachedDemuxerObservation()
                return
            }
            guard hasFileLoaded else {
                clearCachedDemuxerObservation()
                return
            }
            if refreshCache { runtime.requestDemuxerCacheObservation(forGeneration: playbackGeneration) }
            guard let latest = runtime.latestPositionSnapshot(forGeneration: playbackGeneration) else {
                clearCachedDemuxerObservation()
                return
            }
            if let timePos = latest.visibleTimePos {
                if tapAttempt != nil && !tapDrawableArmed { observeTapPositionSnapshot(latest, observationSource:"existingSnapshot") }
                cachedCurrentTime = timePos
                if hasFileLoaded, !isMPVPaused || hasObservedPlaybackRestart {
                    cachedRenderedVideoTime = timePos
                }
            }
            // Nil is meaningful: pending seeks, pre-file-loaded states, stale dirty maps,
            // and unavailable observations must clear stale range/duration estimates.
            let observation = latest.visibleDemuxerCacheObservation(at: CACurrentMediaTime())
            cachedDemuxerCacheEndTime = observation?.cacheEnd
            cachedDemuxerCacheDuration = observation?.duration
            cachedDemuxerSeekableRanges = observation?.seekableRanges
        #endif
    }

    private func clearCachedDemuxerObservation() {
        cachedDemuxerCacheEndTime = nil
        cachedDemuxerCacheDuration = nil
        cachedDemuxerSeekableRanges = nil
    }

    private func isCurrentGeneration(_ generation: Int) -> Bool {
        !isStopped && playbackGeneration == generation
    }

    private func publishPlaybackState(_ state: PlayerEnginePlaybackState) {
        guard lastPlaybackState != state else { return }
        lastPlaybackState = state
        onPlaybackStateChange?(state)
    }

    // MARK: - Audio Session Coordination

    private func syncImmediateUnpauseAllowed() {
        #if canImport(Libmpv)
            let allowed = !isStopped && !hasFailedCurrentMedia && wantsPlayback && canActivatePlaybackAudio
                && !isAwaitingAudioSessionActivation
            runtime?.setUnpausePermit(allowed ? audioSession.playbackPermit : nil,
                immediate: isWaitingForExternalAudio, forGeneration: playbackGeneration)
        #endif
    }

    private func invalidateAudioSessionActivation() {
        audioSessionActivationGeneration &+= 1
        isAwaitingAudioSessionActivation = false
        isBlockedByAudioSessionActivation = false
        immediateUnpauseInFlight = nil
        #if canImport(Libmpv)
            runtime?.setUnpausePermit(nil, immediate: false, forGeneration: playbackGeneration)
        #endif
    }

    #if DEBUG
        func debugConfigureAudioSessionForTest(mayRetry: Bool = false) {
            configureAudioSession(mayRetry: mayRetry)
        }
        var debugWantsPlaybackForTest: Bool { wantsPlayback }
        var debugIsBlockedByAudioSessionActivationForTest: Bool { isBlockedByAudioSessionActivation }
    #endif

    private func configureAudioSession(mayRetry: Bool = true) {
        guard canActivatePlaybackAudio, wantsPlayback, hasMedia, !hasFailedCurrentMedia else {
            invalidateAudioSessionActivation()
            return
        }
        if audioSession.isActiveForPlayback, !isAwaitingAudioSessionActivation {
            startMPVPlaybackNow()
            return
        }
        if wantsPlayback && isAwaitingAudioSessionActivation {
            return
        }
        audioSessionActivationGeneration &+= 1
        let activationGeneration = audioSessionActivationGeneration
        let expectedPlaybackGeneration = playbackGeneration
        let sessionEpoch = audioSession.activationEpoch
        isAwaitingAudioSessionActivation = true
        syncImmediateUnpauseAllowed()

        audioSession.activateDetailed(
            when: { [weak self] in
                guard let self else { return false }
                let isEligible = self.isCurrentGeneration(expectedPlaybackGeneration)
                    && self.audioSessionActivationGeneration == activationGeneration
                    && self.canActivatePlaybackAudio
                    && self.wantsPlayback
                    && self.hasMedia
                    && !self.hasFailedCurrentMedia
                if !isEligible {
                    if self.audioSessionActivationGeneration == activationGeneration {
                        self.isAwaitingAudioSessionActivation = false
                        self.syncImmediateUnpauseAllowed()
                    }
                    return false
                }
                return true
            },
            completion: { [weak self] outcome in
                guard let self else { return }
                guard self.isCurrentGeneration(expectedPlaybackGeneration),
                      self.audioSessionActivationGeneration == activationGeneration
                else { return }
                if let source = self.source {
                    PlayerMetricsLog.record(.manifestStage, metricsID: source.metricsID, title: source.title,
                        message: "mpvAudioSessionActivateV1 gen=\(self.playbackGeneration) activationGen=\(activationGeneration) succeeded=\(outcome.succeeded ? 1 : 0) outcome=\(outcome.diagnosticValue) admittedEpoch=\(sessionEpoch) currentEpoch=\(self.audioSession.activationEpoch)")
                }
                self.isAwaitingAudioSessionActivation = false
                self.syncImmediateUnpauseAllowed()
                guard self.wantsPlayback, self.canActivatePlaybackAudio, self.hasMedia, !self.hasFailedCurrentMedia else {
                    self.isBlockedByAudioSessionActivation = false
                    return
                }
                guard outcome.succeeded && self.audioSession.isActiveForPlayback else {
                    let retryEpoch = self.audioSession.activationEpoch
                    // One retry only for a same-epoch system failure or an
                    // epoch change caused ONLY by our own deactivation.
                    if outcome.allowsSingleRetry(mayRetry: mayRetry, originalEpoch: sessionEpoch, currentEpoch: retryEpoch) {
                        self.isBlockedByAudioSessionActivation = true
                        // Polling/play must not start an additional retry while
                        // the bounded retry is waiting.
                        self.isAwaitingAudioSessionActivation = true
                        self.syncImmediateUnpauseAllowed()
                        self.publishPlaybackState(.buffering)
                        Task { @MainActor [weak self] in
                            try? await Task.sleep(for: .milliseconds(250))
                            guard let self, self.isCurrentGeneration(expectedPlaybackGeneration),
                                  self.audioSessionActivationGeneration == activationGeneration else { return }
                            self.isAwaitingAudioSessionActivation = false
                            guard self.wantsPlayback, self.canActivatePlaybackAudio, self.hasMedia,
                                  !self.hasFailedCurrentMedia else {
                                self.isBlockedByAudioSessionActivation = false
                                self.syncImmediateUnpauseAllowed()
                                return
                            }
                            guard self.audioSession.activationEpoch == retryEpoch else {
                                self.finishAudioSessionTerminalPause(activationGeneration: activationGeneration,
                                    reason: "retryEpochChanged")
                                return
                            }
                            self.configureAudioSession(mayRetry: false)
                        }
                    } else {
                        self.finishAudioSessionTerminalPause(activationGeneration: activationGeneration,
                            reason: outcome.diagnosticValue)
                    }
                    return
                }
                self.startMPVPlaybackNow()
            })
    }

    private func finishAudioSessionTerminalPause(activationGeneration: Int, reason: String) {
        isAwaitingAudioSessionActivation = false
        isBlockedByAudioSessionActivation = false
        wantsPlayback = false
        syncImmediateUnpauseAllowed()
        if let source {
            PlayerMetricsLog.record(.manifestStage, metricsID: source.metricsID, title: source.title,
                message: "mpvAudioSessionActivateTerminalPauseV1 gen=\(playbackGeneration) activationGen=\(activationGeneration) reason=\(reason)")
        }
        publishPlaybackState(.paused)
        onPlaybackIntentChange?(false)
    }

    func deactivateAudioSessionImmediatelyForRouteLoss() {
        deactivateAudioSessionIfPossible(immediate: true)
    }

    func beginPresentationWindow(
        trigger: MPVPresentationWindowTracker.WindowTrigger,
        at now: Double = CACurrentMediaTime()
    ) {
        guard !isStopped, source?.playbackContentMode != .audioOnly else {
            cancelPresentationWindow()
            return
        }
        let activity = currentPresentationActivityState()
        guard activity.isActiveForGapSampling else {
            pendingPresentationWindowTrigger = nil
            cancelPresentationWindow()
            return
        }
        if let existingToken = activePresentationWindowToken {
            finishAndEmitPresentationWindow(at: now, expectedToken: existingToken)
        }
        pendingPresentationWindowTrigger = nil
        presentationWindowToken &+= 1
        let token = presentationWindowToken
        activePresentationWindowToken = token
        let ownerContext = MPVPresentationWindowOwnerContext(
            token: token,
            metricsID: source?.metricsID ?? "",
            title: source?.title ?? "")
        let fence = MPVPresentationFence(
            playbackGeneration: playbackGeneration,
            seekGeneration: currentSeekFenceGeneration)
        presentationWindowLock.withLockUnchecked {
            $0.begin(trigger: trigger, fence: fence, ownerContext: ownerContext, at: now, activity: activity)
        }
        installWindowPresentationHandler(fence: fence, token: token)
        schedulePresentationWindowTimer(token: token)
    }

    func updatePresentationActivity(at now: Double = CACurrentMediaTime()) {
        syncPresentationWindowActivityAndPending(at: now)
    }

    private func tearDownPresentationWindowTimerAndHandler() {
        presentationWindowTask?.cancel()
        presentationWindowTask = nil
        let token = activePresentationWindowToken
        activePresentationWindowToken = nil
        pendingPresentationWindowTrigger = nil
        if let token {
            hostView.metalLayer.clearWindowPresentationHandler(owner: ObjectIdentifier(self), token: token)
        } else {
            hostView.metalLayer.setWindowPresentationHandler(owner: ObjectIdentifier(self), handler: nil)
        }
    }

    private func finishPresentationWindowWithOwner(
        at now: Double = CACurrentMediaTime()
    ) -> (summary: MPVPresentationWindowSummary, ownerContext: MPVPresentationWindowOwnerContext?)? {
        tearDownPresentationWindowTimerAndHandler()
        return presentationWindowLock.withLockUnchecked { $0.finish(at: now) }
    }

    func cancelPresentationWindow() {
        tearDownPresentationWindowTimerAndHandler()
        presentationWindowLock.withLockUnchecked { $0.cancel() }
    }

    private func requestPresentationWindow(
        trigger: MPVPresentationWindowTracker.WindowTrigger,
        at now: Double = CACurrentMediaTime()
    ) {
        #if !DEBUG
            guard PlayerPerformanceStore.isDiagnosticsFileLoggingEnabled else {
                cancelPresentationWindow()
                return
            }
        #endif
        guard !isStopped, source?.playbackContentMode != .audioOnly else {
            cancelPresentationWindow()
            return
        }
        if currentPresentationActivityState().isActiveForGapSampling {
            beginPresentationWindow(trigger: trigger, at: now)
        } else {
            pendingPresentationWindowTrigger = trigger
        }
    }

    private func syncPresentationWindowActivityAndPending(at now: Double) {
        let activity = currentPresentationActivityState()
        let outcome = presentationWindowLock.withLockUnchecked {
            state -> (
                expired: (summary: MPVPresentationWindowSummary, ownerContext: MPVPresentationWindowOwnerContext?)?,
                isActive: Bool,
                fence: MPVPresentationFence?
            ) in
            guard state.tracker.isActive else { return (nil, false, nil) }
            if state.tracker.isExpired(at: now) {
                return (state.finish(at: now), false, nil)
            }
            state.tracker.updateActivity(activity, at: now)
            return (nil, state.tracker.isActiveForGapSampling, state.tracker.activeFence)
        }
        if let expired = outcome.expired {
            presentationWindowTask?.cancel()
            presentationWindowTask = nil
            if let token = activePresentationWindowToken {
                hostView.metalLayer.clearWindowPresentationHandler(owner: ObjectIdentifier(self), token: token)
            }
            activePresentationWindowToken = nil
            emitPresentationWindowSummaryIfNeeded(expired.summary, ownerContext: expired.ownerContext)
        } else if let token = activePresentationWindowToken {
            if outcome.isActive, let fence = outcome.fence {
                installWindowPresentationHandler(fence: fence, token: token)
            } else {
                hostView.metalLayer.clearWindowPresentationHandler(owner: ObjectIdentifier(self), token: token)
            }
        }
        if let pending = pendingPresentationWindowTrigger,
           activity.isActiveForGapSampling,
           !isStopped,
           source?.playbackContentMode != .audioOnly
        {
            if pending == .seek && !hasObservedPlaybackRestart {
                return
            }
            pendingPresentationWindowTrigger = nil
            beginPresentationWindow(trigger: pending, at: now)
        }
    }

    private func installWindowPresentationHandler(fence: MPVPresentationFence, token: UInt64) {
        guard activePresentationWindowToken == token else { return }
        let lock = presentationWindowLock
        let ownerID = ObjectIdentifier(self)
        weak var weakLayer = hostView.metalLayer
        hostView.metalLayer.setWindowPresentationHandler(
            owner: ownerID,
            token: token
        ) { [weak self] presentedTime, observedAt in
            guard let layer = weakLayer,
                  layer.isWindowPresentationHandlerCurrent(owner: ownerID, token: token)
            else { return }
            let completed = lock.withLockUnchecked {
                state -> (summary: MPVPresentationWindowSummary, ownerContext: MPVPresentationWindowOwnerContext?)? in
                guard state.ownerContext?.token == token, state.tracker.activeFence == fence else { return nil }
                guard let summary = state.tracker.recordDrawablePresented(
                    time: presentedTime,
                    fence: fence,
                    at: observedAt,
                    autoFinish: true)
                else { return nil }
                let ownerContext = state.ownerContext
                state.ownerContext = nil
                return (summary, ownerContext)
            }
            if let completed {
                weakLayer?.clearWindowPresentationHandler(owner: ownerID, token: token)
                Task { @MainActor [weak self] in
                    self?.completePresentationWindow(
                        completed.summary,
                        ownerContext: completed.ownerContext,
                        token: token)
                }
            }
        }
    }

    private func schedulePresentationWindowTimer(token: UInt64) {
        presentationWindowTask?.cancel()
        let delayNanoseconds = UInt64(MPVPresentationWindowTracker.maxWindowDurationSeconds * 1_000_000_000)
        presentationWindowTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNanoseconds)
            guard !Task.isCancelled, let self, self.activePresentationWindowToken == token else { return }
            self.finishAndEmitPresentationWindow(at: CACurrentMediaTime(), expectedToken: token)
        }
    }

    private func completePresentationWindow(
        _ summary: MPVPresentationWindowSummary,
        ownerContext: MPVPresentationWindowOwnerContext?,
        token: UInt64
    ) {
        if activePresentationWindowToken == token {
            presentationWindowTask?.cancel()
            presentationWindowTask = nil
            hostView.metalLayer.clearWindowPresentationHandler(owner: ObjectIdentifier(self), token: token)
            activePresentationWindowToken = nil
        }
        emitPresentationWindowSummaryIfNeeded(summary, ownerContext: ownerContext)
    }

    private func finishAndEmitPresentationWindow(at now: Double, expectedToken: UInt64? = nil) {
        if let expectedToken, activePresentationWindowToken != expectedToken {
            return
        }
        guard let finished = finishPresentationWindowWithOwner(at: now) else { return }
        emitPresentationWindowSummaryIfNeeded(finished.summary, ownerContext: finished.ownerContext)
    }

    private func emitPresentationWindowSummaryIfNeeded(
        _ summary: MPVPresentationWindowSummary,
        ownerContext: MPVPresentationWindowOwnerContext?
    ) {
        guard summary.hasSamples else { return }
        let redactedMessage = PlayerPerformanceCopyTextFormatter.redactedDiagnosticText(
            "mpvPresentationWindow \(summary.formattedSummary)")
        #if DEBUG
            lastEmittedPresentationWindowSummary = summary
            lastEmittedPresentationWindowOwner = ownerContext
            debugPresentationWindowSummarySink?(summary)
            debugPresentationWindowEmissionSink?(summary, ownerContext)
        #endif
        guard let ownerContext, !ownerContext.metricsID.isEmpty else { return }
        PlayerMetricsLog.record(
            .manifestStage,
            metricsID: ownerContext.metricsID,
            title: ownerContext.title,
            message: redactedMessage)
    }

    private func currentPresentationActivityState() -> MPVPresentationActivityState {
        MPVPresentationActivityState(
            isPlaying: wantsPlayback && !isStopped && hasFileLoaded && !isCoreIdle,
            isPaused: isMPVPaused,
            isPausedForCache: isPausedForCache,
            isSurfaceVisible: surfaceView != nil && !hostView.isHidden,
            isForegroundActive: !isVideoSurfaceSuspendedForBackgroundPlayback
                && UIApplication.shared.applicationState == .active,
            isAudioOnly: source?.playbackContentMode == .audioOnly,
            isEOFOrStatic: isEOFReached)
    }

    nonisolated static func shouldExecuteReferenceDASHRound(
        hasReferenceRound: Bool,
        isReferenceProgressive: Bool
    ) -> Bool {
        hasReferenceRound && !isReferenceProgressive
    }

    private func deactivateAudioSessionIfPossible(immediate: Bool = false) {
        guard let viewModel, ActivePlaybackCoordinator.shared.isActive(viewModel) else { return }
        let sampleID = viewModel.manualPauseAudioDeactivationSampleID
        // A diagnostic sample records system work if grace expires; it must not
        // force a normal foreground pause to give up the shared session early.
        audioSession.deactivate(immediate: immediate) { [weak viewModel] milliseconds, succeeded in
            guard let sampleID else { return }
            viewModel?.recordManualPauseAudioDeactivation(
                milliseconds: milliseconds, succeeded: succeeded, sampleID: sampleID)
        }
    }
}
