import CoreGraphics
import Foundation

enum PlayerHorizontalSeekSensitivity {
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
    static func effectiveSecondsPerFullWidth(duration: TimeInterval?, horizontalVelocity: CGFloat) -> TimeInterval {
        let base = secondsPerFullWidth(duration: duration)
        guard horizontalVelocity.isFinite else { return base }
        // Slow drags are linear. Fast drags smoothly reach at most twice the
        // duration-aware span. Above six minutes of base span, no boost is added.
        let t = Double(min(max((abs(horizontalVelocity) - 180) / 820, 0), 1))
        let cap = max(base, min(duration ?? 360, base * 2, 360))
        return base + (cap - base) * t * t * (3 - 2 * t)
    }
    static func progress(
        from baseProgress: Double, stepDX: CGFloat, width: CGFloat,
        duration: TimeInterval, horizontalVelocity: CGFloat
    ) -> Double {
        let effectiveSeconds = effectiveSecondsPerFullWidth(
            duration: duration, horizontalVelocity: horizontalVelocity)
        return min(max(baseProgress + Double(stepDX / width) * effectiveSeconds / duration, 0), 1)
    }
}

/// A new filter per gesture: early or isolated velocity spikes cannot jump the playhead.
nonisolated struct PlayerSeekVelocityFilter {
    private var timestamp: TimeInterval?
    private var velocity: CGFloat = 0

    mutating func update(_ sample: CGFloat, at now: TimeInterval) -> CGFloat {
        guard sample.isFinite, now.isFinite else { return velocity }
        defer { timestamp = now }
        guard let timestamp else { return 0 }
        let elapsed = min(max(now - timestamp, 0), 0.25)
        let weight = CGFloat(1 - exp(-elapsed / 0.08))
        velocity += (min(max(sample, -1_000), 1_000) - velocity) * weight
        return velocity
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
