import AppKit

/// The owner supplies a fresh scope per playback activation, not per SwiftUI update.
/// Only the actual video surface may accept input; controls, sheets, editors and sidebar pass through.
struct MacPlayerGestureContext {
    let activationID: UUID
    let scope: MacPlaybackInputScope
    let windowIsKey: Bool
    let videoSurfaceEligible: Bool
    let canSeek: Bool
    let canPinchFullscreen: Bool
    let isPlayerFullscreen: Bool
    let position: Double
    let duration: Double
    let surfaceWidth: CGFloat

    var acceptsSurfaceInput: Bool { windowIsKey && videoSurfaceEligible && scope.mediaID != nil }
}

enum MacPlayerGesturePhase: Equatable {
    case mayBegin, began, changed, ended, cancelled, none
    init(_ phase: NSEvent.Phase) {
        if phase.contains(.cancelled) { self = .cancelled }
        else if phase.contains(.ended) { self = .ended }
        else if phase.contains(.began) { self = .began }
        else if phase.contains(.changed) { self = .changed }
        else if phase.contains(.mayBegin) { self = .mayBegin }
        else { self = .none }
    }
}

struct MacPlayerScrollSample {
    let phase: MacPlayerGesturePhase
    let precise: Bool
    let momentum: MacPlayerGesturePhase
    let deltaX: CGFloat
    let deltaY: CGFloat
    let invertedFromDevice: Bool
    let timestamp: TimeInterval

    init(phase: MacPlayerGesturePhase, precise: Bool, momentum: MacPlayerGesturePhase = .none,
         deltaX: CGFloat, deltaY: CGFloat, invertedFromDevice: Bool, timestamp: TimeInterval) {
        self.phase = phase; self.precise = precise; self.momentum = momentum
        self.deltaX = deltaX; self.deltaY = deltaY
        self.invertedFromDevice = invertedFromDevice; self.timestamp = timestamp
    }
    init(_ event: NSEvent) {
        self.init(phase: .init(event.phase), precise: event.hasPreciseScrollingDeltas,
            momentum: .init(event.momentumPhase), deltaX: event.scrollingDeltaX,
            deltaY: event.scrollingDeltaY, invertedFromDevice: event.isDirectionInvertedFromDevice,
            timestamp: event.timestamp)
    }

    // Match the original natural-scrolling rightward seek sign in either scroll preference.
    // The physical direction needs actual built-in and Magic Trackpad verification.
    var translation: CGSize {
        let sign: CGFloat = invertedFromDevice ? -1 : 1
        return CGSize(width: sign * deltaX, height: sign * deltaY)
    }
}

struct MacPlayerGestureUpdate: Equatable {
    var consumed = false
    var previewSeconds: Double? = nil
    var committedSeconds: Double? = nil
    var clearPreview = false
    var fullscreenDirection: PlayerSurfaceFullscreenSwipeDirection? = nil
}

/// Input-only adapter. The caller owns presentation, seek preview and the one playback engine.
/// Preview is local; never issue a decoder seek until committedSeconds is returned.
struct MacPlayerGestureAdapter {
    private struct Identity: Equatable {
        let activationID: UUID
        let scope: MacPlaybackInputScope
        init(_ c: MacPlayerGestureContext) { activationID = c.activationID; scope = c.scope }
    }
    private struct Scrub {
        var translation = CGSize.zero
        var axis: PlayerSurfaceGestureAxis?
        var progress: Double
        let duration: Double
        let width: CGFloat
        var lastTimestamp: TimeInterval
        var velocity = PlayerSeekVelocityFilter()
        var engaged: Bool { axis == .horizontal }
    }

    private var identity: Identity?
    private var scrub: Scrub?
    private var pinch = PlayerSurfacePinchFullscreenGate()
    private var ownedMomentum = false

    /// Call also on window resign, detach, source replacement, lock, and overlay interruptions.
    mutating func reset() -> MacPlayerGestureUpdate {
        let hadPreview = scrub?.engaged == true
        identity = nil; scrub = nil; pinch.reset(); ownedMomentum = false
        return .init(clearPreview: hadPreview)
    }

    private mutating func validate(_ context: MacPlayerGestureContext) -> MacPlayerGestureUpdate {
        guard context.acceptsSurfaceInput else { return reset() }
        let next = Identity(context)
        if identity != next {
            let update = reset()
            identity = next
            return update
        }
        return .init()
    }

    mutating func scroll(_ event: NSEvent, context: MacPlayerGestureContext) -> MacPlayerGestureUpdate {
        guard event.type == .scrollWheel else { return .init() }
        return scroll(MacPlayerScrollSample(event), context: context)
    }

    /// A precise scroll sequence represents two-finger motion; do not treat legacy wheel ticks,
    /// unphased samples, or momentum as a new finger-driven seek.
    mutating func scroll(_ sample: MacPlayerScrollSample, context c: MacPlayerGestureContext) -> MacPlayerGestureUpdate {
        var update = validate(c)
        guard c.acceptsSurfaceInput else { return update }
        guard c.canSeek, c.scope.isReady, !pinch.isActive else {
            if scrub?.engaged == true { update.clearPreview = true }
            scrub = nil; ownedMomentum = false
            return update
        }
        if sample.momentum != .none {
            update.consumed = ownedMomentum
            if sample.momentum == .ended || sample.momentum == .cancelled { ownedMomentum = false }
            return update
        }
        guard sample.precise, sample.phase != .none, sample.phase != .mayBegin else { return update }
        if sample.phase == .cancelled {
            update.consumed = scrub?.engaged == true
            update.clearPreview = update.clearPreview || update.consumed
            scrub = nil; ownedMomentum = false
            return update
        }
        guard sample.deltaX.isFinite, sample.deltaY.isFinite, sample.timestamp.isFinite,
            c.duration.isFinite, c.duration > 0, c.surfaceWidth.isFinite, c.surfaceWidth > 0,
            c.position.isFinite else {
            update.clearPreview = update.clearPreview || scrub?.engaged == true
            scrub = nil; ownedMomentum = false; return update
        }
        if sample.phase == .began {
            update.clearPreview = update.clearPreview || scrub?.engaged == true
            ownedMomentum = false
            scrub = Scrub(progress: min(max(c.position / c.duration, 0), 1),
                duration: c.duration, width: c.surfaceWidth, lastTimestamp: sample.timestamp)
        }
        guard var tracking = scrub else { return update }
        // An active gesture is tied to its captured geometry/duration. No partial commit after resize.
        guard tracking.width == c.surfaceWidth, tracking.duration == c.duration,
            sample.timestamp >= tracking.lastTimestamp else {
            update.clearPreview = update.clearPreview || tracking.engaged
            scrub = nil; ownedMomentum = false; return update
        }
        let movement = sample.translation
        tracking.translation.width += movement.width
        tracking.translation.height += movement.height
        let wasEngaged = tracking.engaged
        if tracking.axis == nil {
            tracking.axis = PlayerSurfaceGestureAxisPolicy.axis(
                translation: tracking.translation, activationDistance: 12, dominanceRatio: 2)
        }
        if tracking.engaged {
            let elapsed = sample.timestamp - tracking.lastTimestamp
            let velocity = elapsed > 0 ? movement.width / elapsed : 0
            let filtered = tracking.velocity.update(velocity, at: sample.timestamp)
            // First accepted movement includes the motion used to decide the axis, as on iOS.
            let step = wasEngaged ? movement.width : tracking.translation.width
            tracking.progress = PlayerHorizontalSeekSensitivity.progress(from: tracking.progress,
                stepDX: step, width: tracking.width, duration: tracking.duration, horizontalVelocity: filtered)
            update.consumed = true
            if sample.phase == .ended {
                update.committedSeconds = tracking.progress * tracking.duration
                update.clearPreview = true
                ownedMomentum = true
            } else {
                update.previewSeconds = tracking.progress * tracking.duration
            }
        }
        tracking.lastTimestamp = sample.timestamp
        scrub = sample.phase == .ended ? nil : tracking
        return update
    }

    /// Install NSMagnificationGestureRecognizer only on the native video surface.
    /// AppKit magnification is cumulative relative to 1.0. No NSWindow fullscreen command here.
    mutating func magnify(_ recognizer: NSMagnificationGestureRecognizer,
        context: MacPlayerGestureContext) -> MacPlayerGestureUpdate {
        let phase: MacPlayerGesturePhase
        switch recognizer.state {
        case .began: phase = .began
        case .changed: phase = .changed
        case .ended: phase = .ended
        case .cancelled, .failed: phase = .cancelled
        default: phase = .none
        }
        return magnify(phase: phase, scale: 1 + recognizer.magnification, context: context)
    }

    mutating func magnify(phase: MacPlayerGesturePhase, scale: CGFloat,
        context c: MacPlayerGestureContext) -> MacPlayerGestureUpdate {
        var update = validate(c)
        guard c.acceptsSurfaceInput, c.canPinchFullscreen else { pinch.reset(); return update }
        switch phase {
        case .began:
            guard scrub?.engaged != true else { return update }
            scrub = nil; ownedMomentum = false; pinch.begin()
            update.consumed = true
        case .changed:
            guard pinch.isActive else { return update }
            update.consumed = true
            if let direction = pinch.candidate(scale: scale, isFullscreenActive: c.isPlayerFullscreen) {
                pinch.markTriggered()
                update.fullscreenDirection = direction
            }
        case .ended, .cancelled:
            update.consumed = pinch.isActive
            pinch.reset()
        default: break
        }
        return update
    }
}
