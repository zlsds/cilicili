import AppKit

struct MacPlaybackInputScope: Equatable {
    let mediaID: String?
    let cid: Int?
    let isReady: Bool
}

enum MacPlaybackInputCommand: Equatable {
    case togglePlayback, seek(Double), toggleFullscreen, exitPlayerFullscreen, ignore
}

enum MacPlaybackKeyPolicy {
    // The video surface must have keyboard focus; never use a global event monitor.
    static func command(keyCode: UInt16, modified: Bool, repeated: Bool) -> MacPlaybackInputCommand? {
        guard !modified else { return nil }
        switch keyCode {
        case 49: return repeated ? .ignore : .togglePlayback // Space
        case 123: return .seek(-10)
        case 124: return .seek(10)
        case 53: return .exitPlayerFullscreen
        default: return nil
        }
    }
}

struct MacTrackpadScrubAccumulator {
    enum Phase { case began, changed, ended, cancelled, none }
    struct Outcome: Equatable { let consumed: Bool; let seek: Double? }
    private var tracking = false
    private var dx = 0.0, dy = 0.0
    private var engaged = false, vertical = false

    mutating func reset() {
        tracking = false; dx = 0; dy = 0; engaged = false; vertical = false
    }

    mutating func handle(phase: Phase, precise: Bool, momentum: Bool, dx: Double, dy: Double) -> Outcome {
        let pass = Outcome(consumed: false, seek: nil)
        guard precise, !momentum, phase != .none, dx.isFinite, dy.isFinite else { return pass }
        if phase == .began { reset(); tracking = true }
        guard tracking else { return pass }
        if phase == .cancelled {
            let consumed = engaged
            reset()
            return Outcome(consumed: consumed, seek: nil)
        }
        self.dx += dx; self.dy += dy
        if !engaged && !vertical {
            if abs(self.dx) > 8 && abs(self.dx) > 1.5 * abs(self.dy) { engaged = true }
            else if abs(self.dy) > 8 { vertical = true }
        }
        let consumed = engaged
        if phase == .ended {
            let target = engaged && abs(self.dx) > 8 ? max(-120, min(120, -self.dx / 6)) : nil
            reset()
            return Outcome(consumed: consumed, seek: target)
        }
        return Outcome(consumed: consumed, seek: nil)
    }
}

extension MacTrackpadScrubAccumulator {
    mutating func handle(_ event: NSEvent) -> Outcome {
        let phase: Phase =
            event.phase.contains(.cancelled) ? .cancelled :
            event.phase.contains(.ended) ? .ended :
            event.phase.contains(.began) ? .began :
            event.phase.contains(.changed) ? .changed : .none
        return handle(phase: phase, precise: event.hasPreciseScrollingDeltas,
            momentum: !event.momentumPhase.isEmpty, dx: event.scrollingDeltaX, dy: event.scrollingDeltaY)
    }
}
