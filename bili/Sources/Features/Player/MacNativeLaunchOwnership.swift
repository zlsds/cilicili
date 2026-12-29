import Foundation

/// One native launch phase, owned serially by WindowState. No runtime/Metal
/// dependency; actual relay and task release stays with the window adapter.
nonisolated struct MacNativeLaunchOwnership<Payload> {
    enum RestingPhase:Equatable { case idle, waitingForSurface, terminal }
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
    func ownsPreparation(_ id:UUID)->Bool {
        if case .preparing(let owner)=phase {return owner==id}
        return false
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
    /// A detached surface can only retire the prepared attempt it was armed
    /// for. Guarded experimental plans must not lose their exact manifest
    /// fence by reverting to an unguarded future surface restart.
    func surfaceTimeoutDisposition(for id:UUID,requiresExactPreparationFence:(Payload)->Bool)->RestingPhase? {
        guard let payload=preparedPayload(for:id) else{return nil}
        return requiresExactPreparationFence(payload) ? .terminal:.waitingForSurface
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

/// Exact value fence for an unsubmitted video listener; not an audio receipt.
nonisolated enum MacPreNativeVideoRetentionPolicy {
    static func reusableManifest(_ plan:MacDeclaredPlaybackPlan,bvid:String?,cid:Int?,now:Date=Date())->Bool {
        guard let manifest=plan.manualManifest,manifest.bvid==bvid,manifest.cid==cid else{return false}
        return PlayURLMediaExpiration.isReusable(expirationDate:manifest.expiresAt,now:now)
    }
    static func audioRound(_ plan:MacDeclaredPlaybackPlan,bvid:String?,cid:Int?) -> SharedAudioRecoveryVideoRetention.AudioRound? {
        guard let manifest=plan.manualManifest,manifest.bvid==bvid,manifest.cid==cid,
              let video=plan.variant.videoStream,MacRenditionKey(plan.variant) != nil,
              let selectedURL=plan.variant.videoURL else{return nil}
        let declaration=SharedAudioRecoveryVideoRetention.Declaration(bvid:manifest.bvid,cid:manifest.cid,
            accountMID:plan.accountMID,credentialVersion:plan.credentialVersion,
            accountScope:(plan.accountMID.map(String.init) ?? "guest")+"|"+String(plan.credentialVersion),
            networkScope:plan.scope,networkSelection:plan.networkSelection,streamSource:plan.streamSource,
            requiresHardwareDecode:plan.requiresHardwareDecode,prefersBackup:manifest.backup,cellular:manifest.cellular,
            video:video,quality:plan.variant.quality,range:plan.variant.dynamicRange,selectedURL:selectedURL.absoluteString,
            orderedVideoURLs:plan.videoCandidates.map(\.absoluteString),reusableUntil:manifest.expiresAt)
        return .init(video:declaration,variant:plan.variant,candidates:plan.audioCandidates,scopedExcluded:plan.knownFailedAudioCandidates)
    }
    static func sameAudioRound(_ retained:MacDeclaredPlaybackPlan,_ current:MacDeclaredPlaybackPlan,
        bvid:String?,cid:Int?,now:Date=Date())->Bool {
        guard let retained=audioRound(retained,bvid:bvid,cid:cid),let current=audioRound(current,bvid:bvid,cid:cid) else{return false}
        return retained==current && retained.video.reusable(now:now)
    }
    static func sameDeclaration(_ old:MacDeclaredPlaybackPlan,_ next:MacDeclaredPlaybackPlan,
        bvid:String?,cid:Int?,now:Date=Date())->Bool {
        guard let old=audioRound(old,bvid:bvid,cid:cid),let next=audioRound(next,bvid:bvid,cid:cid) else{return false}
        return SharedAudioRecoveryVideoRetention.sameDeclaration(old.video,next.video,now:now) &&
            SharedAudioRecoveryVideoRetention.sameVideoRendition(old.variant,next.variant)
    }
}
