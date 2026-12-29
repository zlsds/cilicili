import Foundation
import QuartzCore

/// Starts one already-authorized relay on the foreground-demand worker. The caller
/// still validates the current media owner, generation and signed source before use.
nonisolated enum SharedRelayStartupExecution {
    struct Result: Sendable {
        let url: URL?
        let scheduledAt: CFTimeInterval
        let workerDoneAt: CFTimeInterval
        var elapsedMs: Double { (workerDoneAt - scheduledAt) * 1_000 }
    }

    /// An actual current audio-terminal observation may be resolved before
    /// the ordinary video join. A desktop exact redirect recovery has a
    /// stronger upstream authorization; it is NOT inferred from generic
    /// unavailability. Each adapter must prove its evidence before calling.
    enum EarlyAudioEvidence: Sendable {
        case notTerminal
        case currentAttemptTerminal
        case exactRedirectRecoveryAuthorized
    }
    static func shouldResolveEarlyAudio(videoJoinStarted: Bool, evidence: EarlyAudioEvidence) -> Bool {
        guard !videoJoinStarted else{return false}
        switch evidence {
        case .notTerminal:return false
        case .currentAttemptTerminal,.exactRedirectRecoveryAuthorized:return true
        }
    }

    enum PreparationOwnerDisposition: Equatable, Sendable {case current,superseded,staleScope}
    /// Recheck after owned suspension and before any result side effect.
    static func preparationOwnerDisposition(generationCurrent:Bool,cancelled:Bool,scopeCurrent:Bool,
        capturedContextToken:String,currentContextToken:String)->PreparationOwnerDisposition {
        guard generationCurrent,!cancelled else{return .superseded}
        guard scopeCurrent,capturedContextToken==currentContextToken else{return .staleScope}
        return .current
    }
    static func localVideoAnchorStillCurrent(admitted:URL,current:URL?,sameRelay:Bool)->Bool {
        sameRelay && current?.absoluteString==admitted.absoluteString
    }

    enum AudioPreparationInput: Sendable {
        /// Explicit no external track, local/progressive or manual/direct
        /// media. Nil fallback is preserved (no synthetic requirement).
        case direct(files:[URL],fallback:[URL]?,expectsExternalAudio:Bool)
        /// Only the actual owned automatic external-audio precheck result.
        case prechecked(MPVAudioStartupPrecheck.Outcome,receipt:SharedAudioAttemptReceipt?)
    }
    enum AudioRecoveryReason: String, Sendable {
        case confirmedExhausted
        case transientUnavailable
        case noAdmissibleCandidate
    }
    struct PreparedSelection: Sendable {
        let video:URL
        let audioFiles:[URL]
        let fallbackAudio:[URL]?
        let deferredInitialPrimary:URL?
    }
    enum PreparationAdmission: Sendable {
        case stale
        case recoverAudio(AudioRecoveryReason)
        case submit(PreparedSelection)
        var selection:PreparedSelection? {
            if case .submit(let selection)=self {return selection}
            return nil
        }
        var diagnosticLabel:String {
            switch self {
            case .stale:return "stale"
            case .recoverAudio(let reason):return reason.rawValue
            case .submit:return "submit"
            }
        }
    }

    /// Common final admission of the actual resolved video leg and audio
    /// result. The caller owns video selection, native surface, exact account
    /// scope and recovery/reuse proof; final native submission must still
    /// revalidate those fences. This method never performs network I/O,
    /// fabricates a confirmed failure or changes the selected representation.
    static func admitPreparation(video:URL,ownerCurrent:Bool,audio:AudioPreparationInput) -> PreparationAdmission {
        guard ownerCurrent else{return .stale}
        switch audio {
        case .direct(let files,let fallback,let expectsExternalAudio):
            guard !expectsExternalAudio || !files.isEmpty || !(fallback?.isEmpty ?? true) else {
                return .recoverAudio(.noAdmissibleCandidate)
            }
            return .submit(.init(video:video,audioFiles:files,fallbackAudio:fallback,deferredInitialPrimary:nil))
        case .prechecked(let outcome,let receipt):
            guard let receipt else{return .recoverAudio(.noAdmissibleCandidate)}
            guard receipt.isValid,receipt.decodedURL==nil,receipt.nativeSubmittedURLs.isEmpty else{return .stale}
            if outcome.noUsableAudioThisAttempt,!outcome.transientUnavailableURLs.isEmpty {
                return .recoverAudio(.transientUnavailable)
            }
            // The old allConfirmedUnavailable sentinel can also mean only
            // scoped host exclusions with zero actual probes. Do not claim
            // current exact HTTP/transport exhaustion without coverage from
            // the actual precheck AND its exact receipt.
            let admitted=Set(receipt.admittedURLs.map(\.absoluteString))
            let observedFailures=Set(outcome.confirmedFailedURLs.map(\.absoluteString))
            let receiptFailures=Set(receipt.confirmedProbeFailures.map(\.absoluteString))
            if outcome.allConfirmedUnavailable,outcome.probedCount>0,!admitted.isEmpty,
               admitted.isSubset(of:observedFailures),admitted.isSubset(of:receiptFailures) {
                return .recoverAudio(.confirmedExhausted)
            }
            // Every candidate originates in the actual precheck. No repaired
            // or normalized signed URL, failed candidate, or foreign route
            // is inserted. Retain other still-valid candidates if one is bad.
            let failed=Set(receipt.exactFailedURLs.map(\.absoluteString))
            func exact(_ raw:String) -> URL? {
                guard let url=URL(string:raw),url.absoluteString==raw,url.scheme != nil,
                      admitted.contains(raw),!failed.contains(raw) else{return nil}
                return url
            }
            let audioFiles=outcome.audioFiles.compactMap(exact)
            let fallback=(outcome.fallbackAudio ?? []).compactMap(exact)
            let deferred=outcome.deferredInitialPrimary.flatMap(exact)
            guard !audioFiles.isEmpty || !fallback.isEmpty || deferred != nil else{
                return .recoverAudio(.noAdmissibleCandidate)
            }
            // A confirmed external track must be verified by native playback,
            // even when there is no fallback. The empty array is intentional.
            return .submit(.init(video:video,audioFiles:audioFiles,fallbackAudio:fallback,deferredInitialPrimary:deferred))
        }
    }

    /// Both tasks have already been started by this preparation owner. Observer
    /// cancellation never implicitly cancels a borrowed task or waits for its
    /// cancellation to drain. Producer cancellation is explicit and scoped.
    /// Workers already have bounded transport deadlines; an observer still
    /// awaiting a cancelled worker owns no media or adapter and exits when it returns.
    enum JoinBoundary: Sendable, Equatable {
        case videoAdmissionFirst
        case bothBeforeAdmission
    }
    enum EarlyAudioAction: Sendable {
        case wait
        case retireOwnedVideo
        /// Synchronous adapter recovery already transitioned the exact owner.
        case ownerTransitioned
    }
    enum Joined<Audio: Sendable>: Sendable {
        case video(Result, Audio?)
        case earlyAudio(Audio)
        case cancelled
    }
    private enum PreparationEvent<Audio: Sendable>: Sendable {
        case video(Result)
        case audio(Audio)
    }

    /// The desktop video-admission callback may immediately switch the signed
    /// representation on failed video proof; its existing subsequent audio
    /// wait owns that round. An adapter requiring the full pair instead waits
    /// for both. Early audio is considered only before the video admission,
    /// and the adapter supplies typed evidence, not a platform permission.
    @MainActor static func collect<Audio: Sendable>(
        video: Task<Result, Never>,
        audio: Task<Audio, Never>?,
        boundary: JoinBoundary,
        stopOwnedVideo: @escaping @Sendable () -> Void,
        onEarlyAudio: @MainActor (Audio) -> EarlyAudioAction
    ) async -> Joined<Audio> {
        let (events, continuation) = AsyncStream<PreparationEvent<Audio>>.makeStream(
            bufferingPolicy: .bufferingOldest(2))
        let videoObserver = Task.detached(priority: .userInitiated) {
            let value = await video.value
            if !Task.isCancelled { continuation.yield(.video(value)) }
        }
        let audioObserver = audio.map { task in
            Task.detached(priority: .userInitiated) {
                let value = await task.value
                if !Task.isCancelled { continuation.yield(.audio(value)) }
            }
        }
        defer {
            continuation.finish()
            videoObserver.cancel()
            audioObserver?.cancel()
        }
        return await withTaskCancellationHandler {
            var receivedVideo: Result?
            var receivedAudio: Audio?
            for await event in events {
                guard !Task.isCancelled else { return .cancelled }
                switch event {
                case .video(let result):
                    receivedVideo = result
                case .audio(let result):
                    receivedAudio = result
                    if receivedVideo == nil {
                        switch onEarlyAudio(result) {
                        case .wait: break
                        case .retireOwnedVideo:
                            video.cancel()
                            stopOwnedVideo()
                            return .earlyAudio(result)
                        case .ownerTransitioned:
                            return .earlyAudio(result)
                        }
                    }
                }
                if let receivedVideo,
                   boundary == .videoAdmissionFirst || audio == nil || receivedAudio != nil {
                    return .video(receivedVideo, receivedAudio)
                }
            }
            return .cancelled
        } onCancel: {
            continuation.finish()
            video.cancel()
            audio?.cancel()
            stopOwnedVideo()
        }
    }


    enum VideoAlternateProof: String, Sendable {
        case redirectTrap
        case confirmedDeclaredExhaustion
        var recoveryReason: String {
            switch self {
            case .redirectTrap: return MPVStableVideoRangeRelay.redirectMCDNTrapReason
            case .confirmedDeclaredExhaustion: return "confirmedDeclaredVideoExhaustionCleanAlternative"
            }
        }
        static func matchesRecoveryReason(_ reason: String?) -> Bool {
            reason == Self.redirectTrap.recoveryReason || reason == Self.confirmedDeclaredExhaustion.recoveryReason
        }
    }
    struct VideoAlternateCandidate<Payload> {
        let payload: Payload
        let url: URL
    }
    struct VideoTerminalEvidence {
        let primary: URL?
        let rejection: MPVStableVideoRangeRelay.RelayStartCandidateEvidence?
        let hasCurrentTransient: Bool
        let confirmedFailures: Set<URL>
        let hasCurrentConfirmedCoverage:Bool
        let reason: String
    }
    enum VideoRouteAdmission<Alternate> {
        case stale
        case ready(URL)
        case direct(URL)
        case sameQualityAlternate(Alternate, proof: VideoAlternateProof, skippedDirect: URL?)
        case terminal(VideoTerminalEvidence)
    }

    /// The only direct candidates are intact declarations from this selected
    /// representation's current relay scope. A listener result requires its
    /// exact pinned anchor; a manual rewrite is never resurrected on failure.
    /// The synchronous alternate provider must prove the actual same-quality
    /// plan (including its remaining recovery budget) without network I/O.
    @MainActor static func resolveVideo<Alternate>(
        localURL: URL?, pinnedAnchor: URL?, approvedURLs: [URL],
        evidence: [URL: MPVStableVideoRangeRelay.RelayStartCandidateEvidence],
        excludedURLs: Set<URL>, isAutomaticSelection: Bool, excludeBiliMCDN: Bool,
        ownerCurrent: Bool,
        cleanAlternate: () -> VideoAlternateCandidate<Alternate>?
    ) -> VideoRouteAdmission<Alternate> {
        guard ownerCurrent else { return .stale }
        let allowed: (URL) -> Bool = {
            BiliDeclaredMediaPolicy.acceptsRelay($0)
                && SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0,excludeBiliMCDN:excludeBiliMCDN)
        }
        let declarations = Set(approvedURLs.map(\.absoluteString))
        // A mismatched evidence key is not evidence about this signed object.
        let currentEvidence = evidence.filter { url,value in
            declarations.contains(url.absoluteString) && url.absoluteString == value.url.absoluteString
        }
        let confirmed = Set(currentEvidence.values.filter { $0.disposition == .confirmedUnplayable }.map(\.url))
        let excluded = excludedURLs.union(confirmed)
        let primary = approvedURLs.first
        let eligibleDeclarations=approvedURLs.filter(allowed)
        let transient = eligibleDeclarations.contains { currentEvidence[$0]?.disposition == .transientUnavailable }
        let confirmedCoverage = !eligibleDeclarations.isEmpty && eligibleDeclarations.allSatisfy{confirmed.contains($0)}
        func terminal(_ reason: String) -> VideoRouteAdmission<Alternate> {
            .terminal(.init(primary:primary,rejection:primary.flatMap { currentEvidence[$0] },
                hasCurrentTransient:transient,confirmedFailures:confirmed,
                hasCurrentConfirmedCoverage:confirmedCoverage,reason:reason))
        }
        guard let primary, allowed(primary) else { return terminal("noEligibleDeclaredRoute") }
        if let localURL {
            if let pinnedAnchor,declarations.contains(pinnedAnchor.absoluteString),allowed(pinnedAnchor),
               currentEvidence[pinnedAnchor]?.disposition.blocksDirectFallbackThisAttempt != true {
                return .ready(localURL)
            }
            // Invalid local proof is not CDN failure. Close that listener in the
            // adapter, but if current exact primary remains allowed/unblocked,
            // permit ordinary raw admission without manufacturing a negative.
            guard !excluded.contains(primary),
                  currentEvidence[primary]?.disposition.blocksDirectFallbackThisAttempt != true
            else{return terminal("localRelayAnchorUnverified")}
            return .direct(primary)
        }
        let direct = MPVStableVideoRangeRelay.selectDirectFallbackURL(primaryURL:primary,
            approvedURLs:approvedURLs,evidence:currentEvidence,excludedURLs:excluded,
            isAutomaticSelection:isAutomaticSelection,excludeBiliMCDN:excludeBiliMCDN)
        let proof: VideoAlternateProof? = {
            // A current auth/expiry/rate rejection vetoes BOTH codec
            // shortcuts even when the primary is independently a denied302.
            guard isAutomaticSelection,!currentEvidence.values.contains(where:{
                [401,403,410,429,451].contains($0.statusCode ?? 0)
            }) else{return nil}
            if MPVStableVideoRangeRelay.shouldSkipRedirectMCDNTrap(primaryURL:primary,directURL:direct,
                approvedURLs:approvedURLs,evidence:currentEvidence,excludedURLs:excluded,
                isAutomaticSelection:true,hasSameQualityCleanAlternative:true,excludeBiliMCDN:excludeBiliMCDN) {
                return .redirectTrap
            }
            // An unprobed/timed-out candidate is not confirmed exhaustion.
            // Do not turn transport temporaries or auth/expiry/rate decisions
            // into a speculative codec change. Existing upper recovery owns these.
            guard direct == nil,!transient,!confirmed.isEmpty,
                  eligibleDeclarations.allSatisfy({excluded.contains($0)})
            else { return nil }
            return .confirmedDeclaredExhaustion
        }()
        if let proof,let alternate=cleanAlternate(),allowed(alternate.url),
           !alternate.url.isPCDNOrMCDNURL,!excluded.contains(alternate.url) {
            return .sameQualityAlternate(alternate.payload,proof:proof,skippedDirect:direct)
        }
        if let direct { return .direct(direct) }
        return terminal(currentEvidence[primary]?.reason ?? "noEligibleDeclaredRoute")
    }

    static func launch(
        start: @escaping @Sendable () async throws -> URL,
        stop: @escaping @Sendable () -> Void
    ) -> Task<Result, Never> {
        let scheduledAt = CACurrentMediaTime()
        return Task.detached(priority: .userInitiated) {
            await run(scheduledAt: scheduledAt, start: start, stop: stop)
        }
    }

    /// A suspended start can ignore Swift cancellation. Stop its listener/transport
    /// immediately, and never return a raced success from a cancelled worker.
    static func run(
        scheduledAt: CFTimeInterval, start: @Sendable () async throws -> URL,
        stop: @Sendable () -> Void
    ) async -> Result {
        let url: URL? = await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                let url = try await start()
                try Task.checkCancellation()
                return url
            } catch { return nil }
        } onCancel: { stop() }
        return Result(url: url, scheduledAt: scheduledAt, workerDoneAt: CACurrentMediaTime())
    }
}
