import CoreGraphics
import Foundation

nonisolated enum PlayerHorizontalSeekSensitivity {
    static func secondsPerFullWidth(duration: TimeInterval?) -> TimeInterval {
        guard let duration, duration.isFinite, duration > 0 else { return 90 }
        return seekSpan(forDuration: duration, containerWidth: 1)
    }
    /// Progressive full-width horizontal seek span scaled by video duration (LiLite curve):
    /// short clips stay precise (1:1 under 60s), rising to 100s at 23 min, 120s at 45 min,
    /// and approaching ~400s for very long videos without endless swiping.
    nonisolated static func seekSpan(forDuration duration: TimeInterval, containerWidth: CGFloat) -> TimeInterval {
        guard duration.isFinite, duration > 0, containerWidth.isFinite, containerWidth > 0 else { return 0 }
        let s = duration
        let span: Double
        if s < 60 {
            span = s
        } else if s < 1_380 {
            span = 100 - 40 * pow((s - 1_380) / 1_320, 2)
        } else if s < 2_700 {
            span = 100 + 20 * pow((s - 1_380) / 1_320, 2)
        } else {
            span = atan((s - 2_700) / 1_000) * 177 + 120
        }
        return min(s, max(1, span.rounded(.down)))
    }
    static func effectiveSecondsPerFullWidth(duration: TimeInterval?, widthsPerSecond: CGFloat) -> TimeInterval {
        let base = secondsPerFullWidth(duration: duration)
        guard widthsPerSecond.isFinite else { return base }
        // Keep the established 400pt phone feel, independent of the viewport width.
        // A fast drag is bounded by the clip, twice the normal span and a long-video cap.
        let t = Double(min(max((abs(widthsPerSecond) - 0.45) / 2.05, 0), 1))
        let clipLimit = duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 360
        let longVideoCap = min(600, max(360, base * 1.5))
        let cap = max(base, min(clipLimit, base * 2, longVideoCap))
        return base + (cap - base) * t * t * (3 - 2 * t)
    }
    static func progress(
        from baseProgress: Double, stepDX: CGFloat, width: CGFloat,
        duration: TimeInterval, widthsPerSecond: CGFloat
    ) -> Double {
        let start = baseProgress.isFinite ? min(max(baseProgress, 0), 1) : 0
        guard stepDX.isFinite, width.isFinite, width > 0, duration.isFinite, duration > 0 else {
            return start
        }
        let effectiveSeconds = effectiveSecondsPerFullWidth(
            duration: duration, widthsPerSecond: widthsPerSecond)
        return min(max(start + Double(stepDX / width) * effectiveSeconds / duration, 0), 1)
    }
}

/// One filter per picture drag. Both UIKit and AppKit supply signed point velocities;
/// normalize before smoothing so equivalent relative motion has the same gain.
nonisolated struct PlayerSeekVelocityFilter {
    private var timestamp: TimeInterval?
    private var velocity: CGFloat = 0

    mutating func update(_ sample: CGFloat, stepDX: CGFloat, width: CGFloat, at now: TimeInterval) -> CGFloat {
        guard sample.isFinite, stepDX.isFinite, width.isFinite, width > 0, now.isFinite else {
            velocity = 0
            return 0
        }
        guard let previous = timestamp else {
            timestamp = now
            return 0
        }
        guard now > previous else { return 0 }
        timestamp = now
        let elapsed = now - previous
        // A pause, reversal or stale recognizer velocity must not amplify the correction.
        guard elapsed <= 0.25, stepDX != 0, sample != 0,
            sample.sign == stepDX.sign, velocity == 0 || velocity.sign == stepDX.sign else {
            velocity = 0
            return 0
        }
        let weight = CGFloat(1 - exp(-elapsed / 0.08))
        let normalized = min(max(sample / width, -2.5), 2.5)
        velocity += (normalized - velocity) * weight
        return velocity
    }

    mutating func progress(
        from baseProgress: Double, stepDX: CGFloat, width: CGFloat,
        duration: TimeInterval, horizontalVelocity: CGFloat, at now: TimeInterval
    ) -> Double {
        let normalized = update(horizontalVelocity, stepDX: stepDX, width: width, at: now)
        return PlayerHorizontalSeekSensitivity.progress(
            from: baseProgress, stepDX: stepDX, width: width, duration: duration,
            widthsPerSecond: normalized)
    }
}

nonisolated enum PlayerSurfaceGestureAxis: Equatable {
    case horizontal
    case vertical
}

nonisolated enum PlayerSurfaceGestureAxisPolicy {
    static func axis(translation: CGSize, activationDistance: CGFloat, dominanceRatio: CGFloat)
        -> PlayerSurfaceGestureAxis? {
        let h = abs(translation.width)
        let v = abs(translation.height)
        if h >= activationDistance, h > v * dominanceRatio { return .horizontal }
        if v >= activationDistance, v > h * dominanceRatio { return .vertical }
        return nil
    }
}

nonisolated enum PlayerSurfaceFullscreenSwipeDirection: Equatable {
    case enterFullscreen
    case exitFullscreen
}

nonisolated enum PlayerSurfacePinchFullscreenPolicy {
    static let enterFullscreenScaleThreshold: CGFloat = 1.22
    static let exitFullscreenScaleThreshold: CGFloat = 0.80
    static func action(scale: CGFloat, isFullscreenActive: Bool) -> PlayerSurfaceFullscreenSwipeDirection? {
        guard scale.isFinite, scale > 0 else { return nil }
        if !isFullscreenActive, scale >= enterFullscreenScaleThreshold { return .enterFullscreen }
        if isFullscreenActive, scale <= exitFullscreenScaleThreshold { return .exitFullscreen }
        return nil
    }
}

/// One decision per native pinch sequence. Call markTriggered only after a presentation action exists.
nonisolated struct PlayerSurfacePinchFullscreenGate {
    private(set) var isActive = false
    private var didTrigger = false

    mutating func begin() { isActive = true; didTrigger = false }
    func candidate(scale: CGFloat, isFullscreenActive: Bool) -> PlayerSurfaceFullscreenSwipeDirection? {
        guard isActive, !didTrigger else { return nil }
        return PlayerSurfacePinchFullscreenPolicy.action(scale: scale, isFullscreenActive: isFullscreenActive)
    }
    mutating func markTriggered() { didTrigger = true }
    mutating func reset() { isActive = false; didTrigger = false }
}

nonisolated enum PlayerSpeedBoostPhase: Equatable, Sendable { case idle, boosting, locked, restoring }

nonisolated enum PlayerSpeedBoostEndReason: String, Sendable {
    case gestureEnded, lockTapped, supersededBySeek, systemInterrupted
    case background, disappear, playerChanged, terminated
    var isInterruption: Bool { self != .gestureEnded && self != .lockTapped }
    var endsLockedBoost: Bool {
        switch self {
        case .lockTapped, .playerChanged, .terminated: true
        case .gestureEnded, .supersededBySeek, .systemInterrupted, .background, .disappear: false
        }
    }
    var shouldShowPlaybackControls: Bool { false }
}

nonisolated enum PlayerSpeedBoostPolicy {
    enum RejectionReason: String, Equatable, Sendable { case terminated, live, paused, alreadyAtMaximumRate }
    static let defaultBoostRate: Double = 2.0
    static let minimumPressDuration: TimeInterval = 0.20
    static let allowableMovement: CGFloat = 32
    static let stepHorizontalDistance: CGFloat = 36
    static let hysteresisMargin: CGFloat = 6
    static let lockTriggerVerticalOffset: CGFloat = -40
    static let lockReleaseVerticalOffset: CGFloat = -28
    static let phaseAnimationDuration: TimeInterval = 0.09
    static func defaultBoostRate(forBaseline baselineRate: Double) -> Double {
        baselineRate >= 2.0 ? 3.0 : 2.0
    }
    static func releaseDecelerationSteps(from _: Double, to targetRate: Double) -> [Double] { [targetRate] }
    static func rejectionReason(
        isTerminated: Bool, isLiveStream: Bool, isPlaying: Bool, currentRate: Double
    ) -> RejectionReason? {
        if isTerminated { return .terminated }
        if isLiveStream { return .live }
        if !isPlaying { return .paused }
        return currentRate >= 3.0 ? .alreadyAtMaximumRate : nil
    }
    static func allowsGestureStart(at locationX: CGFloat, containerWidth: CGFloat) -> Bool {
        guard containerWidth > 0 else { return true }
        let edgeGuard = min(max(containerWidth * 0.05, 14), 24)
        return locationX >= edgeGuard && locationX <= containerWidth - edgeGuard
    }
    static func availableBoostRates(forBaseline baselineRate: Double) -> [Double] {
        if baselineRate >= 2.0 { return [3.0] }
        if baselineRate >= 1.5 { return [2.0, 3.0] }
        return [1.5, 2.0, 3.0]
    }
    static func resolvedBoostRate(
        forHorizontalOffset deltaX: CGFloat, baselineRate: Double, currentRate: Double
    ) -> Double {
        let tiers = availableBoostRates(forBaseline: baselineRate)
        let startRate = defaultBoostRate(forBaseline: baselineRate)
        guard let defaultIndex = tiers.firstIndex(of: startRate) else { return startRate }
        let currentIndex = tiers.firstIndex(of: currentRate) ?? defaultIndex
        let rawStep = Int((deltaX / stepHorizontalDistance).rounded(.towardZero))
        let targetIndex = min(max(defaultIndex + rawStep, 0), tiers.count - 1)
        if targetIndex == currentIndex { return currentRate }
        if targetIndex > currentIndex {
            let threshold: CGFloat = currentIndex < defaultIndex
                ? CGFloat(currentIndex - defaultIndex) * stepHorizontalDistance + hysteresisMargin
                : CGFloat(currentIndex + 1 - defaultIndex) * stepHorizontalDistance
            if deltaX < threshold { return currentRate }
        } else {
            let threshold: CGFloat = currentIndex > defaultIndex
                ? CGFloat(currentIndex - defaultIndex) * stepHorizontalDistance - hysteresisMargin
                : CGFloat(currentIndex - 1 - defaultIndex) * stepHorizontalDistance
            if deltaX > threshold { return currentRate }
        }
        return tiers[targetIndex]
    }
    static func isLockTargetHighlighted(forVerticalOffset deltaY: CGFloat, currentlyHighlighted: Bool) -> Bool {
        abs(deltaY) >= abs(currentlyHighlighted ? lockReleaseVerticalOffset : lockTriggerVerticalOffset)
    }
    static func formattedRateTitle(_ rate: Double) -> String {
        "\(rate.formatted(.number.precision(.fractionLength(0...2))))x"
    }
}

/// Shared pure state machine for long-press speed boost (iOS & macOS).
/// Owners apply the returned rate changes to their playback engine and handle haptics/UI/timers.
nonisolated struct PlayerSpeedBoostStateMachine: Equatable, Sendable {
    enum BeginResult: Equatable, Sendable {
        case began(rate: Double, baselineRate: Double, isReboostFromLocked: Bool, didCommitLockedMetadata: Bool)
        case alreadyBoosting
        case rejected(PlayerSpeedBoostPolicy.RejectionReason)
    }
    struct OffsetUpdate: Equatable, Sendable {
        let lockHighlightChanged: Bool
        let isLockTargetHighlighted: Bool
        let rateChanged: Bool
        let activeBoostRate: Double
    }
    enum EndResult: Equatable, Sendable {
        case locked(rate: Double, baselineRate: Double)
        case restored(rate: Double, didCommitLockedMetadata: Bool, skippedDueToTermination: Bool)
        case preservedLocked
        case ignored
    }

    private(set) var phase: PlayerSpeedBoostPhase = .idle
    private(set) var restoredRate: Double?
    private(set) var activeBoostRate: Double = PlayerSpeedBoostPolicy.defaultBoostRate
    private(set) var isLockTargetHighlighted = false
    private(set) var didCommitLockedMetadata = false

    mutating func begin(
        isTerminated: Bool, isLiveStream: Bool, isPlaying: Bool, currentRate: Double
    ) -> BeginResult {
        let baselineRate: Double
        let isReboostFromLocked: Bool
        let lockedMetadata: Bool
        if let existingBaseline = restoredRate {
            guard phase == .locked else { return phase == .boosting ? .alreadyBoosting : .rejected(.terminated) }
            baselineRate = existingBaseline
            isReboostFromLocked = true
            lockedMetadata = didCommitLockedMetadata
        } else {
            baselineRate = currentRate
            isReboostFromLocked = false
            lockedMetadata = false
        }
        if let rejection = PlayerSpeedBoostPolicy.rejectionReason(
            isTerminated: isTerminated, isLiveStream: isLiveStream,
            isPlaying: isPlaying, currentRate: baselineRate
        ) {
            return .rejected(rejection)
        }
        let initialBoostRate = PlayerSpeedBoostPolicy.defaultBoostRate(forBaseline: baselineRate)
        restoredRate = baselineRate
        activeBoostRate = initialBoostRate
        didCommitLockedMetadata = lockedMetadata
        isLockTargetHighlighted = false
        phase = .boosting
        return .began(
            rate: initialBoostRate, baselineRate: baselineRate,
            isReboostFromLocked: isReboostFromLocked, didCommitLockedMetadata: lockedMetadata)
    }

    mutating func updateOffset(horizontalOffset: CGFloat, verticalOffset: CGFloat) -> OffsetUpdate? {
        guard phase == .boosting, let baselineRate = restoredRate else { return nil }
        let nextLockHighlighted = PlayerSpeedBoostPolicy.isLockTargetHighlighted(
            forVerticalOffset: verticalOffset, currentlyHighlighted: isLockTargetHighlighted)
        let lockHighlightChanged = nextLockHighlighted != isLockTargetHighlighted
        isLockTargetHighlighted = nextLockHighlighted
        let nextRate = PlayerSpeedBoostPolicy.resolvedBoostRate(
            forHorizontalOffset: horizontalOffset, baselineRate: baselineRate, currentRate: activeBoostRate)
        let rateChanged = nextRate != activeBoostRate
        activeBoostRate = nextRate
        return OffsetUpdate(
            lockHighlightChanged: lockHighlightChanged, isLockTargetHighlighted: nextLockHighlighted,
            rateChanged: rateChanged, activeBoostRate: nextRate)
    }

    mutating func end(reason: PlayerSpeedBoostEndReason, isTerminated: Bool) -> EndResult {
        guard let baselineRate = restoredRate else { return .ignored }
        if phase == .boosting, reason == .gestureEnded, isLockTargetHighlighted {
            didCommitLockedMetadata = true
            isLockTargetHighlighted = false
            phase = .locked
            return .locked(rate: activeBoostRate, baselineRate: baselineRate)
        }
        if phase == .locked, !reason.endsLockedBoost { return .preservedLocked }
        let hadLockedMetadata = didCommitLockedMetadata
        restoredRate = nil
        didCommitLockedMetadata = false
        isLockTargetHighlighted = false
        activeBoostRate = baselineRate
        phase = .restoring
        return .restored(
            rate: baselineRate, didCommitLockedMetadata: hadLockedMetadata,
            skippedDueToTermination: isTerminated)
    }

    mutating func restoreLockedState(restoredRate: Double, activeBoostRate: Double) {
        self.restoredRate = restoredRate
        self.activeBoostRate = activeBoostRate
        didCommitLockedMetadata = true
        isLockTargetHighlighted = false
        phase = .locked
    }

    mutating func markIdle() {
        guard restoredRate == nil, phase == .restoring else { return }
        phase = .idle
    }

    mutating func clearForExplicitRateChange() {
        restoredRate = nil
        didCommitLockedMetadata = false
        isLockTargetHighlighted = false
        phase = .idle
    }
}
