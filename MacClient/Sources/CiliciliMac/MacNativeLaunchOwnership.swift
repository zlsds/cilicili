import Foundation

/// One native launch phase, owned serially by WindowState. No runtime/Metal
/// dependency; actual relay and task release stays with the window adapter.
nonisolated struct MacNativeLaunchOwnership<Payload> {
    enum RestingPhase { case idle, waitingForSurface, terminal }
    enum RetainedAudioCompletion:Equatable {case reattach,restart,discard}
    private enum Phase {
        case resting(RestingPhase), preparing(UUID), prepared(UUID, Payload), submitted(UUID), capturing(UUID)
    }
    private var phase: Phase = .resting(.idle)
    var attempt: UUID? {
        switch phase {
        case .preparing(let id), .prepared(let id, _), .submitted(let id): return id
        default: return nil
        }
    }
    var submittedAttempt: UUID? {
        if case .submitted(let id) = phase { return id }
        return nil
    }
    var canStart: Bool {
        switch phase {
        case .resting(.terminal), .capturing: return false
        default: return true
        }
    }
    var waitingForSurface: Bool {
        if case .resting(.waitingForSurface) = phase { return true }
        return false
    }
    mutating func begin(_ id: UUID) -> Bool {
        switch phase {
        case .resting(.idle), .resting(.waitingForSurface):
            phase = .preparing(id); return true
        default: return false
        }
    }
    mutating func prepare(_ payload: Payload, for id: UUID) -> Bool {
        guard case .preparing(let owner) = phase, owner == id else { return false }
        phase = .prepared(id, payload)
        return true
    }
    /// Caller has the actual synchronous native-destroy receipt for old.
    /// Atomically reserve one direct-only replacement without exposing idle
    /// or letting a stale duplicate callback replace a newer handle.
    mutating func prepareReplacementAfterRetirement(_ payload:Payload,old:UUID,new:UUID)->Bool {
        guard old != new,case .submitted(let owner)=phase,owner==old else{return false}
        phase = .prepared(new,payload)
        return true
    }
    func preparedPayload(for id:UUID)->Payload? {
        guard case .prepared(let owner,let payload)=phase,owner==id else{return nil}
        return payload
    }
    /// Same exact prepared owner, still before native submission. A stale
    /// precheck can be replaced without exposing idle or retiring the video
    /// Relay; an already submitted/stale owner's payload cannot be reused.
    mutating func reprepare(for id:UUID)->Payload? {
        guard case .prepared(let owner,let payload)=phase,owner==id else{return nil}
        phase = .preparing(id)
        return payload
    }
    mutating func take(for id: UUID, surfaceReady: Bool) -> Payload? {
        guard surfaceReady, case .prepared(let owner, let payload) = phase, owner == id else { return nil }
        phase = .submitted(id)
        return payload
    }
    mutating func beginCapture() -> UUID? {
        guard let owner = submittedAttempt else { return nil }
        phase = .capturing(owner)
        return owner
    }
    func ownsCapture(_ id: UUID) -> Bool {
        guard case .capturing(let owner) = phase else { return false }
        return owner == id
    }
    /// Called only by the current media/plan/task owner after clearing its
    /// asynchronous precheck. A captured handle can no longer accept audio.
    func retainedAudioCompletion(expected id:UUID)->RetainedAudioCompletion {
        switch phase {
        case .submitted(let owner) where owner==id:return .reattach
        case .capturing(let owner) where owner==id:return .restart
        case .resting(.idle),.resting(.waitingForSurface):return .restart
        default:return .discard
        }
    }
    mutating func reset(to resting: RestingPhase) { phase = .resting(resting) }
}
