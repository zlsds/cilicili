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
    let surfaceHeight: CGFloat
    let isPlaying: Bool
    let isLiveStream: Bool
    let isTerminated: Bool
    let currentRate: Double

    init(
        activationID: UUID,
        scope: MacPlaybackInputScope,
        windowIsKey: Bool,
        videoSurfaceEligible: Bool,
        canSeek: Bool,
        canPinchFullscreen: Bool,
        isPlayerFullscreen: Bool,
        position: Double,
        duration: Double,
        surfaceWidth: CGFloat,
        surfaceHeight: CGFloat = .greatestFiniteMagnitude,
        isPlaying: Bool = false,
        isLiveStream: Bool = false,
        isTerminated: Bool = false,
        currentRate: Double = 1.0
    ) {
        self.activationID = activationID
        self.scope = scope
        self.windowIsKey = windowIsKey
        self.videoSurfaceEligible = videoSurfaceEligible
        self.canSeek = canSeek
        self.canPinchFullscreen = canPinchFullscreen
        self.isPlayerFullscreen = isPlayerFullscreen
        self.position = position
        self.duration = duration
        self.surfaceWidth = surfaceWidth
        self.surfaceHeight = surfaceHeight
        self.isPlaying = isPlaying
        self.isLiveStream = isLiveStream
        self.isTerminated = isTerminated
        self.currentRate = currentRate
    }

    var acceptsSurfaceInput: Bool { windowIsKey && videoSurfaceEligible && scope.mediaID != nil }
    func containsPicture(_ point: CGPoint) -> Bool {
        point.x.isFinite && point.y.isFinite && surfaceWidth.isFinite && surfaceHeight.isFinite
            && surfaceWidth > 0 && surfaceHeight > 0
            && point.x >= 0 && point.x <= surfaceWidth && point.y >= 0 && point.y <= surfaceHeight
    }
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

    // Natural scrolling moves content with the fingers. Reverse the
    // non-natural event so rightward physical movement always advances.
    var physicalDirectionSign: CGFloat { invertedFromDevice ? 1 : -1 }
    var translation: CGSize {
        CGSize(width: physicalDirectionSign * deltaX, height: physicalDirectionSign * deltaY)
    }
}

/// Admission for a native back swipe on the detail canvas, never its player.
/// No unphased/momentum swipe, no axis switch after vertical/changing ownership.
struct MacDetailBackSwipeGate {
    enum Decision: Equatable { case pass, startNativeBack }
    private var admitted = false
    private var translation = CGSize.zero
    private var axis: PlayerSurfaceGestureAxis?
    mutating func reset() { admitted = false; translation = .zero; axis = nil }
    mutating func receive(_ sample: MacPlayerScrollSample, eligibleAtStart: Bool) -> Decision {
        guard sample.momentum == .none else { return .pass }
        if sample.phase == .ended || sample.phase == .cancelled { reset(); return .pass }
        guard sample.precise, sample.deltaX.isFinite, sample.deltaY.isFinite else { reset(); return .pass }
        if sample.phase == .began {
            reset(); admitted = eligibleAtStart
        }
        guard admitted, sample.phase == .began || sample.phase == .changed else { return .pass }
        translation.width += sample.translation.width; translation.height += sample.translation.height
        if axis == nil {
            axis = PlayerSurfaceGestureAxisPolicy.axis(
                translation: translation, activationDistance: 12, dominanceRatio: 2)
        }
        guard let axis else { return .pass }
        let back = axis == .horizontal && translation.width > 0
        reset() // either admit one native back or relinquish this sequence
        // There is no forward stack in WindowState.
        return back ? .startNativeBack : .pass
    }
    static func completesBack(gestureAmount: CGFloat, invertedFromDevice: Bool, cancelled: Bool) -> Bool {
        !cancelled && gestureAmount.isFinite && gestureAmount * (invertedFromDevice ? 1 : -1) >= 0.99
    }
}

enum MacPlayerPressCoordinates {
    static func location(_ local: CGPoint, bounds: CGRect, isFlipped: Bool) -> CGPoint {
        CGPoint(x: local.x - bounds.minX,
            y: isFlipped ? local.y - bounds.minY : bounds.maxY - local.y)
    }
}

enum MacPlayerSpeedBoostEvent: Equatable {
    case began(rate: Double, baselineRate: Double)
    case tierChanged(rate: Double)
    case lockHighlightChanged(Bool)
    case locked(rate: Double, baselineRate: Double)
    case restored(rate: Double, didCommitLockedMetadata: Bool)
    case clearedForExplicitRateChange
    case rejected(PlayerSpeedBoostPolicy.RejectionReason)
}

struct MacPlayerGestureUpdate: Equatable {
    var consumed = false
    var previewSeconds: Double? = nil
    var committedSeconds: Double? = nil
    var clearPreview = false
    var fullscreenDirection: PlayerSurfaceFullscreenSwipeDirection? = nil
    var speedBoostEvents: [MacPlayerSpeedBoostEvent] = []
}

/// Input-only adapter. The caller owns presentation, seek preview and the one playback engine.
/// Preview is local; never issue a decoder seek until committedSeconds is returned.
/// Long-press speed boost strictly reuses the shared `PlayerSpeedBoostStateMachine`.
struct MacPlayerGestureAdapter {
    private struct Identity: Equatable {
        let activationID: UUID
        let scope: MacPlaybackInputScope
        init(_ c: MacPlayerGestureContext) { activationID = c.activationID; scope = c.scope }
    }
    private struct PlaybackIdentity: Equatable {
        let activationID: UUID
        let mediaID: String?
        let cid: Int?
        init(_ c: MacPlayerGestureContext) {
            activationID = c.activationID; mediaID = c.scope.mediaID; cid = c.scope.cid
        }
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
    private var lastPlaybackIdentity: PlaybackIdentity?
    private var scrub: Scrub?
    private var pinch = PlayerSurfacePinchFullscreenGate()
    private var speedBoost = PlayerSpeedBoostStateMachine()
    private var pressStartLocation: CGPoint?
    private var ownedMomentum = false

    var isSpeedBoostActive: Bool { speedBoost.phase == .boosting }
    var speedBoostPhase: PlayerSpeedBoostPhase { speedBoost.phase }
    var speedBoostRate: Double { speedBoost.activeBoostRate }
    var speedBoostBaselineRate: Double? { speedBoost.restoredRate }
    var isSpeedBoostLockHighlighted: Bool { speedBoost.isLockTargetHighlighted }
    var isPinchActive: Bool { pinch.isActive }
    var isScrubEngaged: Bool { scrub?.engaged == true }

    /// Call also on window resign, detach, source replacement, lock, and overlay interruptions.
    /// Transient interruptions cancel active boosting while preserving a locked boost (matching iOS).
    /// Pass `.playerChanged` or `.terminated` to end even a locked boost.
    mutating func reset(reason: PlayerSpeedBoostEndReason = .systemInterrupted) -> MacPlayerGestureUpdate {
        let hadPreview = scrub?.engaged == true
        identity = nil; scrub = nil; pinch.reset(); pressStartLocation = nil; ownedMomentum = false
        var update = MacPlayerGestureUpdate(clearPreview: hadPreview)
        if reason.endsLockedBoost {
            lastPlaybackIdentity = nil
        }
        let boostResult = speedBoost.end(reason: reason, isTerminated: reason == .terminated)
        appendSpeedBoostEnd(boostResult, to: &update)
        return update
    }

    mutating func unlockSpeedBoost(isTerminated: Bool = false) -> MacPlayerGestureUpdate {
        var update = MacPlayerGestureUpdate()
        let result = speedBoost.end(reason: .lockTapped, isTerminated: isTerminated)
        appendSpeedBoostEnd(result, to: &update)
        return update
    }

    mutating func clearSpeedBoostForExplicitRateChange() -> MacPlayerGestureUpdate {
        var update = MacPlayerGestureUpdate()
        if speedBoost.restoredRate != nil || speedBoost.phase != .idle {
            pressStartLocation = nil
            speedBoost.clearForExplicitRateChange()
            update.speedBoostEvents.append(.clearedForExplicitRateChange)
        }
        return update
    }

    private func appendSpeedBoostEnd(
        _ result: PlayerSpeedBoostStateMachine.EndResult, to update: inout MacPlayerGestureUpdate
    ) {
        switch result {
        case .locked(let rate, let baseline):
            update.speedBoostEvents.append(.locked(rate: rate, baselineRate: baseline))
        case .restored(let rate, let didCommit, let skipped):
            if !skipped {
                update.speedBoostEvents.append(.restored(rate: rate, didCommitLockedMetadata: didCommit))
            }
        case .preservedLocked, .ignored:
            break
        }
    }

    private mutating func validate(_ context: MacPlayerGestureContext) -> MacPlayerGestureUpdate {
        if context.isTerminated { return reset(reason: .terminated) }
        guard context.acceptsSurfaceInput else {
            return reset(reason: context.scope.mediaID == nil ? .playerChanged : .systemInterrupted)
        }
        let nextPlayback = PlaybackIdentity(context)
        if let prev = lastPlaybackIdentity, prev != nextPlayback {
            let update = reset(reason: .playerChanged)
            lastPlaybackIdentity = nextPlayback
            identity = Identity(context)
            return update
        }
        lastPlaybackIdentity = nextPlayback
        let next = Identity(context)
        if identity != next {
            let update = reset(reason: .systemInterrupted)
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
        if isSpeedBoostActive {
            if scrub?.engaged == true { update.clearPreview = true }
            scrub = nil; ownedMomentum = false
            update.consumed = true
            return update
        }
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
            // First accepted movement includes the motion used to decide the axis, as on iOS.
            let step = wasEngaged ? movement.width : tracking.translation.width
            tracking.progress = tracking.velocity.progress(from: tracking.progress,
                stepDX: step, width: tracking.width, duration: tracking.duration,
                horizontalVelocity: velocity, at: sample.timestamp)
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
    @MainActor mutating func magnify(_ recognizer: NSMagnificationGestureRecognizer,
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
        if isSpeedBoostActive {
            pinch.reset()
            update.consumed = true
            return update
        }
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

    /// Install NSPressGestureRecognizer only on the native video surface.
    /// Supports both trackpad click-hold and mouse button long-press.
    @MainActor mutating func press(_ recognizer: NSPressGestureRecognizer,
        context: MacPlayerGestureContext) -> MacPlayerGestureUpdate {
        let phase: MacPlayerGesturePhase
        switch recognizer.state {
        case .began: phase = .began
        case .changed: phase = .changed
        case .ended: phase = .ended
        case .cancelled, .failed: phase = .cancelled
        default: phase = .none
        }
        let location = recognizer.view.map { view in
            let local = recognizer.location(in: view)
            // Shared gesture coordinates are UIKit-style: positive y is down.
            return MacPlayerPressCoordinates.location(local, bounds: view.bounds, isFlipped: view.isFlipped)
        } ?? .zero
        return press(phase: phase, location: location, context: context)
    }

    mutating func press(phase: MacPlayerGesturePhase, location: CGPoint,
        context c: MacPlayerGestureContext) -> MacPlayerGestureUpdate {
        var update = validate(c)
        guard c.acceptsSurfaceInput else { return update }
        switch phase {
        case .began:
            guard c.scope.isReady, !c.isTerminated, !isSpeedBoostActive,
                scrub?.engaged != true, !pinch.isActive,
                c.containsPicture(location)
            else { return update }
            switch speedBoost.begin(
                isTerminated: c.isTerminated, isLiveStream: c.isLiveStream,
                isPlaying: c.isPlaying, currentRate: c.currentRate
            ) {
            case .began(let rate, let baseline, _, _):
                pressStartLocation = location
                if scrub?.engaged == true { update.clearPreview = true }
                scrub = nil; ownedMomentum = false
                update.consumed = true
                update.speedBoostEvents.append(.began(rate: rate, baselineRate: baseline))
            case .rejected(let reason):
                update.speedBoostEvents.append(.rejected(reason))
            case .alreadyBoosting:
                break
            }
        case .changed:
            guard isSpeedBoostActive, let start = pressStartLocation,
                location.x.isFinite, location.y.isFinite else { return update }
            update.consumed = true
            if let change = speedBoost.updateOffset(
                horizontalOffset: location.x - start.x, verticalOffset: location.y - start.y
            ) {
                if change.lockHighlightChanged {
                    update.speedBoostEvents.append(.lockHighlightChanged(change.isLockTargetHighlighted))
                }
                if change.rateChanged {
                    update.speedBoostEvents.append(.tierChanged(rate: change.activeBoostRate))
                }
            }
        case .ended:
            guard isSpeedBoostActive else { return update }
            pressStartLocation = nil
            update.consumed = true
            appendSpeedBoostEnd(
                speedBoost.end(reason: .gestureEnded, isTerminated: c.isTerminated), to: &update)
        case .cancelled:
            guard isSpeedBoostActive else { return update }
            pressStartLocation = nil
            update.consumed = true
            appendSpeedBoostEnd(
                speedBoost.end(reason: .systemInterrupted, isTerminated: c.isTerminated), to: &update)
        default:
            break
        }
        return update
    }
}
