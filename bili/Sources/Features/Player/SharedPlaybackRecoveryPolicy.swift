import Foundation

nonisolated enum VideoDetailPlaybackRecoveryFailureSource: String, Sendable { case playerCallback, errorObserver, appResume }

nonisolated enum VideoDetailPlaybackRecoveryIgnoreReason: String, Sendable, Equatable {
    case navigationInvalidated, navigationInterrupted, staleVariant, duplicateFailure, cancelled, playURLReloadInFlight
}

nonisolated enum VideoDetailPlaybackRecoveryAction: Sendable, Equatable {
    case ignore(VideoDetailPlaybackRecoveryIgnoreReason)
    case reloadPlayURL, switchVariant, exhausted
}

nonisolated struct VideoDetailPlaybackRecoveryInput: Sendable, Equatable {
    let source: VideoDetailPlaybackRecoveryFailureSource
    let message: String
    let reason: HLSBridgeFailureReason?
    let failedVariantID: String
    let selectedVariantID: String?
    let hasFallbackVariant, playURLIsLoading: Bool
    let recoveryAttemptCount, maxRecoveryReloadAttempts: Int
    let isPlaybackInvalidatedForNavigation, hasPendingNavigationInterruption: Bool
}

nonisolated struct VideoDetailPlaybackRecoveryDecision: Sendable, Equatable {
    let action: VideoDetailPlaybackRecoveryAction
    let shouldMarkFailedVariant, shouldRefreshCDN: Bool
    var shouldHandleFailure: Bool {
        if case .ignore = action { return false }
        return true
    }
}

nonisolated struct PlaybackSourceContextScope: Equatable, Hashable, Sendable {
    let accountScope: String
    let networkGeneration: UInt64
    var probeConfiguration: String? = nil
}

/// Current video-owned audio recovery. Declarations are immutable values;
/// a receipt carries no socket or audio bytes and cannot substitute for the
/// actual live Relay's strict, unsubmitted 206 verification.
nonisolated enum SharedAudioRecoveryVideoRetention {
    static func sameVideoRendition(_ old:PlayVariant,_ next:PlayVariant)->Bool {
        old.videoURL != nil && old.videoURL?.absoluteString==next.videoURL?.absoluteString &&
            old.videoStream==next.videoStream && old.quality==next.quality && old.dynamicRange==next.dynamicRange
    }

    struct Declaration:Equatable,Sendable {
        let bvid:String
        let cid:Int
        let accountMID:Int?
        let credentialVersion:Int
        let accountScope:String
        let networkScope:PlaybackCDNRouteHealthScope
        let networkSelection:SharedDeclaredPlaybackNetworkSelection
        let streamSource:PlaybackStreamSourcePreference
        let requiresHardwareDecode:Bool
        let prefersBackup:Bool
        let cellular:Bool
        let video:DASHStream
        let quality:Int
        let range:BiliVideoDynamicRange
        let selectedURL:String
        let orderedVideoURLs:[String]
        let reusableUntil:Date

        func reusable(now:Date=Date())->Bool {
            !bvid.isEmpty && cid>0 && !accountScope.isEmpty && networkSelection.isAutomatic &&
                !selectedURL.isEmpty && !orderedVideoURLs.isEmpty &&
                PlayURLMediaExpiration.isReusable(expirationDate:reusableUntil,now:now)
        }
    }

    struct AudioRound:Equatable,Sendable {
        let video:Declaration
        let variant:PlayVariant
        let candidates:[URL]
        let scopedExcluded:[URL]
        // Preserve literal signed ordering and actual selected track.
        static func ==(lhs:Self,rhs:Self)->Bool {
            lhs.video==rhs.video && lhs.variant==rhs.variant &&
                lhs.candidates.map(\.absoluteString)==rhs.candidates.map(\.absoluteString) &&
                lhs.scopedExcluded==rhs.scopedExcluded
        }
    }

    struct Owner:Equatable,Sendable {
        let mediaOwnerID:String
        let attempt:MPVDirectVideoOpenReceipt.Attempt
        let relayScope:MPVStableVideoRangeRelayScope
        let seekEpoch:UInt64
        let resumeTime:Double
        let paused:Bool
    }

    static func sameDeclaration(_ old:Declaration,_ next:Declaration,now:Date=Date())->Bool {
        old==next && old.reusable(now:now)
    }

    /// Evidence is exactly the old admitted audio track, exhausted via the
    /// existing strict pre-native redirect path. No scoped-only, timeout or
    /// native receipt can create a new retained audio round.
    static func mayRetain(previous:AudioRound,next:AudioRound,exhausted:SharedAudioAttemptReceipt,
                          owner:Owner,currentRound:Int,ownerCurrent:Bool,now:Date=Date())->Bool {
        guard ownerCurrent,owner.seekEpoch==0,owner.resumeTime.isFinite,owner.resumeTime>=0,!owner.mediaOwnerID.isEmpty,
              (1..<3).contains(currentRound),sameDeclaration(previous.video,next.video,now:now),
              sameVideoRendition(previous.variant,next.variant),
              let previousAudio=previous.variant.audioStream,let nextAudio=next.variant.audioStream,
              !MPVAudioCompatibilityPolicy.sameSpec(previousAudio,nextAudio),!next.candidates.isEmpty,
              exhausted.admittedURLs==Set(previous.candidates),
              exhausted.authorizesSecondCompatibleAudio(for:previous.variant.audioStream),
              owner.relayScope.accountScope==previous.video.accountScope,
              owner.relayScope.representationID==MPVStableVideoRangeRelayScope.declaredRepresentationID(previous.video.video),
              !owner.relayScope.approvedURLs.isEmpty,owner.relayScope.isAutomaticSelection,
              !owner.relayScope.sessionID.isEmpty,
              owner.relayScope.approvedURLs.allSatisfy({previous.video.orderedVideoURLs.contains($0.absoluteString)})
        else{return false}
        switch owner.attempt {
        case .desktop(let attempt):
            guard owner.relayScope.sessionID==attempt.uuidString else{return false}
        case .mobile(let generation):
            // Existing mobile Relay scope identity; a future in-engine
            // audio-only round must keep this exact generation. No transfer.
            guard owner.relayScope.sessionID=="\(previous.video.bvid)-\(generation)" else{return false}
        }
        return true
    }

    struct Receipt:Sendable,CustomStringConvertible,CustomDebugStringConvertible {
        var description:String {"RetainedAudioRoundReceipt(redacted)"}
        var debugDescription:String {description}
        let owner:Owner
        let round:AudioRound
        let roundNumber:Int
        let localPlaybackURL:URL
        fileprivate init(owner:Owner,round:AudioRound,roundNumber:Int,localPlaybackURL:URL) {
            self.owner=owner;self.round=round;self.roundNumber=roundNumber;self.localPlaybackURL=localPlaybackURL
        }
        /// Current adapter must independently verify the same Relay object is
        /// still live, unused, and strictly pinned before every consume.
        func permits(owner:Owner,round:AudioRound,roundNumber:Int,
                     verifiedRelayURL:URL?,ownerCurrent:Bool,now:Date=Date())->Bool {
            ownerCurrent && self.owner==owner && self.round==round &&
                self.roundNumber==roundNumber && round.video.reusable(now:now) &&
                verifiedRelayURL==localPlaybackURL
        }
    }

    static func issue(previous:AudioRound,next:AudioRound,exhausted:SharedAudioAttemptReceipt,
                      owner:Owner,currentRound:Int,ownerCurrent:Bool,verifiedRelayURL:URL?,now:Date=Date())->Receipt? {
        guard let verifiedRelayURL,verifiedRelayURL.scheme=="http",verifiedRelayURL.host=="127.0.0.1",
              verifiedRelayURL.port != nil,!verifiedRelayURL.path.isEmpty,
              mayRetain(previous:previous,next:next,exhausted:exhausted,owner:owner,currentRound:currentRound,ownerCurrent:ownerCurrent,now:now)
        else{return nil}
        return .init(owner:owner,round:next,roundNumber:currentRound+1,localPlaybackURL:verifiedRelayURL)
    }
}

nonisolated struct SameRepresentationRouteRetryBudget: Sendable, Equatable {
    struct Key: Hashable, Sendable {
        let videoID: String
        let cid: Int
        let accountScope: String
        let networkGeneration: UInt64
    }

    private static let maxEntries = 64
    private var insertionOrder: [Key] = []
    private var spentKeys = Set<Key>()

    func hasSpent(for key: Key) -> Bool {
        spentKeys.contains(key)
    }

    mutating func markSpent(for key: Key) {
        guard spentKeys.insert(key).inserted else { return }
        insertionOrder.append(key)
        if insertionOrder.count > Self.maxEntries {
            let evicted = insertionOrder.removeFirst()
            spentKeys.remove(evicted)
        }
    }

    mutating func resetForExplicitUserChange() {
        spentKeys.removeAll()
        insertionOrder.removeAll()
    }
}

/// Strictly chain-scoped exact failed video attempt URL memory shared across
/// automatic MPV `sameRepRouteRetry` reprepare and `relayDirectSkip`.
/// Never shared globally and never applied as a blanket host penalty across audio/video.
nonisolated struct MPVChainFailedVideoURLMemory: Equatable, Sendable {
    struct Key: Hashable, Sendable {
        let bvid: String
        let cid: Int
        let representationID: String
        let accountScope: String
        let networkGeneration: UInt64

        static func make(
            bvid: String,
            cid: Int,
            videoStream: DASHStream?,
            accountScope: String,
            networkGeneration: UInt64
        ) -> Self {
            Self(
                bvid: bvid,
                cid: cid,
                representationID: MPVChainFailedVideoURLMemory.representationID(for: videoStream),
                accountScope: accountScope,
                networkGeneration: networkGeneration)
        }
    }

    static func representationID(for videoStream: DASHStream?) -> String {
        guard let stream = videoStream else { return "none" }
        return [
            "id=\(stream.id.map(String.init) ?? "-")",
            "codecs=\(stream.codecs ?? "-")",
            "codecid=\(stream.codecid.map(String.init) ?? "-")",
            "bw=\(stream.bandwidth.map(String.init) ?? "-")",
            "size=\(stream.width.map(String.init) ?? "-")x\(stream.height.map(String.init) ?? "-")",
            "fps=\(stream.frameRate ?? "-")",
        ].joined(separator: ";")
    }

    private(set) var key: Key?
    private(set) var failedURLs: Set<URL> = []

    func urls(for requestedKey: Key) -> Set<URL> {
        guard key == requestedKey else { return [] }
        return failedURLs
    }

    mutating func record(_ urls: Set<URL>, for requestedKey: Key) {
        guard !urls.isEmpty else { return }
        if key != requestedKey {
            key = requestedKey
            failedURLs = urls
        } else {
            failedURLs.formUnion(urls)
        }
    }

    mutating func validate(against activeKey: Key?) {
        guard activeKey != key else { return }
        key = nil
        failedURLs.removeAll(keepingCapacity: false)
    }

    mutating func clear() {
        key = nil
        failedURLs.removeAll(keepingCapacity: false)
    }
}

nonisolated enum SameRepresentationRouteCandidateSelector {
    static func declaresExactVideoURL(_ url: URL, stream: DASHStream?) -> Bool {
        guard let stream, DASHAudioRecovery.accepts(url) else { return false }
        return ([URL(string: stream.baseURL)].compactMap { $0 } + stream.backupPlayURLs)
            .contains { $0.absoluteString == url.absoluteString }
    }

    static func selectAlternateVariant(
        for failedVariant: PlayVariant,
        confirmedFailedDirectURL: URL? = nil,
        usesAutomaticCDNSelection: Bool,
        excludedURLs: Set<URL> = [],
        excludeBiliMCDN: Bool = SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN(),
        rankCandidates: ([URL]) -> [URL] = { $0 }
    ) -> PlayVariant? {
        guard usesAutomaticCDNSelection,
              !failedVariant.isProgressiveFastStart,
              let videoStream = failedVariant.videoStream,
              let failedURL = confirmedFailedDirectURL ?? failedVariant.videoURL
        else { return nil }
        if let confirmedFailedDirectURL,
           !declaresExactVideoURL(confirmedFailedDirectURL, stream: videoStream) { return nil }

        let declared = ([URL(string: videoStream.baseURL)].compactMap { $0 } + videoStream.backupPlayURLs)
            .removingDuplicates()
        let eligible = declared.filter { candidate in
            candidate != failedURL && !excludedURLs.contains(candidate) && DASHAudioRecovery.accepts(candidate)
                && SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(candidate,excludeBiliMCDN:excludeBiliMCDN)
        }
        guard !eligible.isEmpty else { return nil }

        let ranked = rankCandidates(eligible).filter { eligible.contains($0) }.removingDuplicates()
        let ordered = ranked.isEmpty ? eligible : (ranked + eligible).removingDuplicates()
        let clean = ordered.filter { !$0.isPCDNOrMCDNURL }
        let pcdn = ordered.filter(\.isPCDNOrMCDNURL)
        let failedHost = failedURL.host?.lowercased()
        guard let chosenURL = clean.first(where: { $0.host?.lowercased() != failedHost })
            ?? clean.first
            ?? pcdn.first(where: { $0.host?.lowercased() != failedHost })
            ?? pcdn.first
        else {
            return nil
        }

        return PlayVariant(
            quality: failedVariant.quality,
            title: failedVariant.title,
            videoURL: chosenURL,
            audioURL: failedVariant.audioURL,
            videoStream: videoStream,
            audioStream: failedVariant.audioStream,
            codec: failedVariant.codec,
            resolution: failedVariant.resolution,
            frameRate: failedVariant.frameRate,
            bandwidth: failedVariant.bandwidth,
            isHDR: failedVariant.isHDR,
            badge: failedVariant.badge,
            dynamicRangeOverride: failedVariant.dynamicRangeOverride)
    }

    static func rankByReadOnlyHealth(
        _ candidates: [URL],
        healthSummary: (String?) -> PlaybackCDNRouteHealthSummary
    ) -> [URL] {
        guard candidates.count > 1 else { return candidates }
        let indexed = candidates.enumerated().map {
            (offset: $0.offset, url: $0.element, summary: healthSummary($0.element.host))
        }
        return indexed.sorted { lhs, rhs in
            let lhsDegraded = lhs.summary.isDegraded
            let rhsDegraded = rhs.summary.isDegraded
            if lhsDegraded != rhsDegraded { return !lhsDegraded }
            let lhsTrusted = lhs.summary.isTrustedCandidate && !lhsDegraded
            let rhsTrusted = rhs.summary.isTrustedCandidate && !rhsDegraded
            if lhsTrusted != rhsTrusted { return lhsTrusted }
            if lhsTrusted && rhsTrusted, abs(lhs.summary.score - rhs.summary.score) > 0.01 {
                return lhs.summary.score < rhs.summary.score
            }
            return lhs.offset < rhs.offset
        }.map(\.url)
    }
}

nonisolated enum SharedPlaybackRefreshPolicy {
    static let playURLAttemptLimit = 2

    static func hasPlayURLBudget(attemptCount: Int, limit: Int, isLoading: Bool) -> Bool {
        attemptCount < limit && !isLoading
    }

    static func canStartPlayURLRefresh(
        attemptCount: Int, limit: Int = playURLAttemptLimit, isLoading: Bool,
        isCurrent: Bool, isNetworkUnavailable: Bool, retryNotBefore: Date?, now: Date
    ) -> Bool {
        isCurrent && !isNetworkUnavailable && (retryNotBefore.map { now >= $0 } ?? true)
            && hasPlayURLBudget(attemptCount: attemptCount, limit: limit, isLoading: isLoading)
    }

    static func isPressureCooldownElapsed(last: Date?, now: Date) -> Bool {
        last.map { now.timeIntervalSince($0) >= 10 * 60 } ?? true
    }

    static func canStartCDNPressureProbe(
        usesAutomaticCDN: Bool, isNetworkUnavailable: Bool, last: Date?, now: Date
    ) -> Bool {
        usesAutomaticCDN && !isNetworkUnavailable && isPressureCooldownElapsed(last: last, now: now)
    }

    // A live playback lease can replace a host-only probe already in flight.
    static func canStartCDNProbe(isRunning: Bool, runningUsesPlaybackURLs: Bool, hasPlaybackURLs: Bool) -> Bool {
        !isRunning || (!runningUsesPlaybackURLs && hasPlaybackURLs)
    }

    static func canProbeAfterFirstFrame(
        usesAutomaticCDN: Bool, hasPlaybackURLs: Bool, hasVerifiedHint: Bool,
        isHintDegraded: Bool, isRefreshDue: @autoclosure () -> Bool
    ) -> Bool {
        usesAutomaticCDN && hasPlaybackURLs
            && (!hasVerifiedHint || isHintDegraded || isRefreshDue())
    }
}

nonisolated struct VideoDetailPlaybackRecoveryCoordinator: Sendable, Equatable {
    private struct FailureSignature: Hashable, Sendable {
        let selectedVariantID: String?
        let failedVariantID: String
        let recoveryAttemptCount: Int
        let reasonKey: String
        init(_ input: VideoDetailPlaybackRecoveryInput) {
            selectedVariantID = input.selectedVariantID
            failedVariantID = input.failedVariantID
            recoveryAttemptCount = input.recoveryAttemptCount
            if let reason = input.reason {
                reasonKey = [
                    reason.category.rawValue, reason.layer.rawValue, reason.statusCode.map(String.init) ?? "-",
                ].joined(separator: ":")
            } else {
                let normalized = input.message.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(
                    in: .whitespacesAndNewlines)
                reasonKey = "message:\(normalized.prefix(96))"
            }
        }
    }
    private var handledFailureSignatures = Set<FailureSignature>()
    mutating func reset() { handledFailureSignatures.removeAll() }
    mutating func receiveFailure(_ input: VideoDetailPlaybackRecoveryInput) -> VideoDetailPlaybackRecoveryDecision {
        if input.isPlaybackInvalidatedForNavigation { return ignored(.navigationInvalidated) }
        if input.hasPendingNavigationInterruption { return ignored(.navigationInterrupted) }
        if input.selectedVariantID != input.failedVariantID { return ignored(.staleVariant) }
        if let audioDecision = Self.externalAudioRecoveryDecision(
            message: input.message, reason: input.reason, failedVariantID: input.failedVariantID,
            selectedVariantID: input.selectedVariantID,
            isPlaybackInvalidatedForNavigation: input.isPlaybackInvalidatedForNavigation,
            canRequestBoundedPlayURLRefresh: false)
        {
            return audioDecision
        }
        if input.reason?.category == .cancelled { return ignored(.cancelled) }
        guard handledFailureSignatures.insert(FailureSignature(input)).inserted else {
            return ignored(.duplicateFailure)
        }
        let shouldRefreshCDN = Self.shouldRefreshCDN(for: input.reason)
        let canReloadPlayURL = SharedPlaybackRefreshPolicy.hasPlayURLBudget(
            attemptCount: input.recoveryAttemptCount, limit: input.maxRecoveryReloadAttempts,
            isLoading: input.playURLIsLoading)
        let prefersReload = Self.prefersPlayURLReload(message: input.message, reason: input.reason)
        let requiresReload = Self.requiresPlayURLReload(input.reason)
        if prefersReload || requiresReload, input.playURLIsLoading { return ignored(.playURLReloadInFlight) }
        if prefersReload || requiresReload, canReloadPlayURL {
            return handled(.reloadPlayURL, shouldRefreshCDN: shouldRefreshCDN)
        }
        if Self.shouldRetrySameVariantOnAlternateCDN(input.reason), input.recoveryAttemptCount == 0, canReloadPlayURL {
            return handled(.reloadPlayURL, shouldRefreshCDN: shouldRefreshCDN)
        }
        if input.hasFallbackVariant { return handled(.switchVariant, shouldRefreshCDN: shouldRefreshCDN) }
        return handled(canReloadPlayURL ? .reloadPlayURL : .exhausted, shouldRefreshCDN: shouldRefreshCDN)
    }
    /// Call before selecting video fallbacks. A reload still requires a token from the caller's refresh owner.
    static func externalAudioRecoveryDecision(
        message: String,
        reason: HLSBridgeFailureReason?,
        failedVariantID: String,
        selectedVariantID: String?,
        isPlaybackInvalidatedForNavigation: Bool,
        canRequestBoundedPlayURLRefresh: @autoclosure () -> Bool
    ) -> VideoDetailPlaybackRecoveryDecision? {
        guard reason?.category == .externalAudioExhausted
            || message == DASHAudioRecovery.exhausted
            || reason?.underlyingDescription == DASHAudioRecovery.exhausted
        else { return nil }

        let action: VideoDetailPlaybackRecoveryAction
        if isPlaybackInvalidatedForNavigation {
            action = .ignore(.navigationInvalidated)
        } else if selectedVariantID != failedVariantID {
            action = .ignore(.staleVariant)
        } else {
            action = canRequestBoundedPlayURLRefresh() ? .reloadPlayURL : .exhausted
        }
        return VideoDetailPlaybackRecoveryDecision(
            action: action, shouldMarkFailedVariant: false, shouldRefreshCDN: false)
    }
    static func shouldRefreshCDN(for reason: HLSBridgeFailureReason?) -> Bool {
        guard let reason else { return true }
        guard reason.layer != .local, reason.layer != .avPlayerItem else { return false }
        return switch reason.category {
        case .cancelled, .authDenied, .urlExpired, .openFailureUnknownTrack: false
        default: true
        }
    }
    static func canReuseDeclaredRouteForContext(
        capturedScope: PlaybackSourceContextScope?,
        currentScope: PlaybackSourceContextScope
    ) -> Bool {
        guard let capturedScope else { return false }
        return capturedScope == currentScope
    }
    static func allowsSameRepresentationRouteRetry(
        reason: HLSBridgeFailureReason?,
        hasAttemptedBefore: Bool,
        usesAutomaticCDNSelection: Bool,
        isVideoMode: Bool,
        isOffline: Bool,
        isLiveStream: Bool,
        isMPVEngine: Bool,
        hasPresentedPlayback: Bool
    ) -> Bool {
        guard usesAutomaticCDNSelection,
              !hasAttemptedBefore,
              isVideoMode,
              !isOffline,
              !isLiveStream,
              isMPVEngine,
              !hasPresentedPlayback,
              let reason
        else { return false }
        return reason.layer == .stream && reason.category == .openFailureUnknownTrack
    }
    static func prefersPlayURLReload(message: String, reason: HLSBridgeFailureReason?) -> Bool {
        if let category = reason?.category, category == .authDenied || category == .urlExpired { return true }
        return message.contains("播放地址已过期") || message.contains("重新获取播放地址")
    }
    static func requiresPlayURLReload(_ reason: HLSBridgeFailureReason?) -> Bool {
        guard let category = reason?.category else { return false }
        return category == .authDenied || category == .urlExpired || category == .rateLimited
    }
    private static func shouldRetrySameVariantOnAlternateCDN(_ reason: HLSBridgeFailureReason?) -> Bool {
        guard let category = reason?.category else { return false }
        return switch category {
        case .serverUnavailable, .timeout, .network, .invalidResponse: true
        default: false
        }
    }
    private func ignored(_ reason: VideoDetailPlaybackRecoveryIgnoreReason) -> VideoDetailPlaybackRecoveryDecision {
        VideoDetailPlaybackRecoveryDecision(
            action: .ignore(reason), shouldMarkFailedVariant: false, shouldRefreshCDN: false)
    }
    private func handled(_ action: VideoDetailPlaybackRecoveryAction, shouldRefreshCDN: Bool)
        -> VideoDetailPlaybackRecoveryDecision
    {
        VideoDetailPlaybackRecoveryDecision(
            action: action, shouldMarkFailedVariant: true, shouldRefreshCDN: shouldRefreshCDN)
    }
}

nonisolated enum PlaybackFallbackVariantSelector {
    static func selectAlternateVariant(
        for failedVariant: PlayVariant,
        failedVariantIDs: Set<String>,
        sortedVariants: () -> [PlayVariant]
    ) -> PlayVariant? {
        if failedVariant.dynamicRange.isHDR {
            let sdrCandidates = sortedVariants().filter {
                $0.isPlayable && $0.id != failedVariant.id && !failedVariantIDs.contains($0.id)
                    && $0.dynamicRange == .sdr && !$0.isProgressiveFastStart
            }
            for quality in [116, 112, 80, 120, 74, 64, 32] {
                if let variant = sdrCandidates.first(where: { $0.quality == quality }) { return variant }
            }
            if let fallback = sdrCandidates.first
                ?? sortedVariants().first(where: {
                    $0.isPlayable && $0.id != failedVariant.id && !failedVariantIDs.contains($0.id) && $0.dynamicRange == .sdr
                })
            {
                return fallback
            }
        }
        let candidates = sortedVariants().filter {
            $0.isPlayable && $0.id != failedVariant.id && !failedVariantIDs.contains($0.id)
        }
        guard !candidates.isEmpty else { return nil }
        let lowerOrEqual = candidates.filter { $0.quality <= failedVariant.quality }
        return lowerOrEqual.first { !$0.isProgressiveFastStart } ?? lowerOrEqual.first ?? candidates.first {
            !$0.isProgressiveFastStart
        } ?? candidates.first
    }
}
