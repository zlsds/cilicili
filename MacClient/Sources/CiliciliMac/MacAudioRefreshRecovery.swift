import Foundation

extension MacDeclaredPlaybackPlan {
    /// Exact signed URLs from confirmed probes or bounded attempted native audio opens, scoped to one media owner.
    /// A fresh URL on the same host is allowed. Do not retain a second codec shortcut.
    func excludingFailedAudioForRecovery(_ excluded: Set<URL>, matching requested: MacRenditionKey) -> Self? {
        guard MacRenditionKey(variant) == requested, expectsExternalAudio else { return nil }
        let runnable = audioCandidates.filter { !excluded.contains($0) }
        guard !runnable.isEmpty else { return nil }
        return .init(scope: scope, credentialVersion: credentialVersion, accountMID: accountMID,
            videoCandidates: videoCandidates, audioCandidates: runnable,
            knownFailedAudioCandidates: knownFailedAudioCandidates,
            audioProbePrefixBytes: audioProbePrefixBytes, requiresHardwareDecode: requiresHardwareDecode,
            variant: variant, redirectTrapContext: nil, manualManifest: manualManifest,
            audioCompatibilityFallbackStreamIDs: audioCompatibilityFallbackStreamIDs.filter { !excluded.contains($0.key) })
    }

    var usesAudioCompatibilityFallback: Bool { !audioCompatibilityFallbackStreamIDs.isEmpty }

    /// The candidate is always one actual server-declared audio spec. The exact
    /// video plan, signed routes, geometry, HDR and every selected video field survive.
    func replacingRecoveryAudio(stream: DASHStream, candidates: MPVDeclaredAudioCandidatePlanner.Plan,
        excluded: Set<URL>, compatibility: Bool) -> Self? {
        guard expectsExternalAudio, let id=stream.id else{return nil}
        let declared=Set([URL(string:stream.baseURL)].compactMap{$0}+stream.backupPlayURLs)
        let runnable=candidates.runnableURLs.filter{declared.contains($0) && !excluded.contains($0) && DASHAudioRecovery.accepts($0)}
        guard let url=runnable.first else{return nil}
        let precheck=MPVAudioStartupPrecheck.initializationProbeLimit(selectedStream:stream,advertised:[stream],runnableURLs:runnable)
        let replacement=variant.replacingAudio(stream:stream,url:url)
        guard MacRenditionKey(replacement)==MacRenditionKey(variant) else{return nil}
        return .init(scope:scope,credentialVersion:credentialVersion,accountMID:accountMID,
            videoCandidates:videoCandidates,audioCandidates:runnable,
            knownFailedAudioCandidates:candidates.knownFailedURLs.filter{declared.contains($0)},
            audioProbePrefixBytes:precheck,requiresHardwareDecode:requiresHardwareDecode,variant:replacement,
            redirectTrapContext:nil,manualManifest:manualManifest,
            audioCompatibilityFallbackStreamIDs:compatibility ? Dictionary(uniqueKeysWithValues:runnable.map{($0,id)}):[:])
    }

}

nonisolated enum MacAudioRefreshRecoveryBudget {
    static func allows(attempts: Int, isLoading: Bool, current: Bool, automatic: Bool,
                       networkUnavailable: Bool, hasExactRepresentation: Bool) -> Bool {
        automatic && hasExactRepresentation && SharedPlaybackRefreshPolicy.canStartPlayURLRefresh(
            attemptCount: attempts, limit: 1, isLoading: isLoading, isCurrent: current,
            isNetworkUnavailable: networkUnavailable, retryNotBefore: nil, now: Date())
    }
}

/// One alternate spec only, after the authoritative fresh same-spec plan has
/// exhausted all admitted signed URLs. Unattempted/ambiguous URLs never count.
nonisolated enum MacAudioCompatibilityRecoveryBudget {
    static func allows(freshAttempts:Int,compatibilityAttempts:Int,current:Bool,automatic:Bool,
        networkUnavailable:Bool,runnable:[URL],attemptedFailures:Set<URL>,knownFailed:[URL])->Bool {
        freshAttempts==1 && compatibilityAttempts==0 && current && automatic && !networkUnavailable
            && (!runnable.isEmpty || !knownFailed.isEmpty) && Set(runnable).isSubset(of:attemptedFailures)
    }
}

/// This records verified decoded input for a declared track, not audible output.
nonisolated struct MacObservedAudioSpec: Equatable,Sendable {
    let streamID:Int?
    let codec:String?
    let bitrate:Int?
    let compatibility:Bool
    var label:String {
        [streamID.map{"ID \($0)"},codec,bitrate.map{"\($0 / 1000) kbps"},compatibility ? "兼容音轨":nil]
            .compactMap{$0}.joined(separator:" · ")
    }
    init(stream:DASHStream,compatibility:Bool){streamID=stream.id;codec=stream.codecs;bitrate=stream.bandwidth;self.compatibility=compatibility}
}

/// One in-memory snapshot. No signed URL or custom-host value enters diagnostics.
nonisolated struct MacAudioRecoveryCDNConfiguration: Equatable, Sendable {
    let mode: String
    let customHost: String?
    let protocolFamily: String

    static func current(defaults: UserDefaults = .standard) -> Self {
        .init(mode: defaults.string(forKey: "cc.bili.playback.cdnPreference.v1") ?? PlaybackCDNPreference.automatic.rawValue,
              customHost: defaults.string(forKey: PlaybackCDNPreference.customHostStorageKey),
              protocolFamily: defaults.string(forKey: "cc.bili.playback.networkAddressFamilyPreference.v1") ?? PlaybackNetworkAddressFamilyPreference.automatic.rawValue)
    }

    var isAutomatic: Bool { mode == PlaybackCDNPreference.automatic.rawValue }
    func permits(_ actual: Self) -> Bool { isAutomatic && self == actual }
}

nonisolated enum MacAudioRefreshFailureEvidence {
    static func isConfirmedProbeFailure(_ disposition: MPVAudioStartupPrecheck.ProbeDisposition) -> Bool {
        switch disposition {
        case .httpFailure, .transportFailure: return true
        case .playable, .unconfirmed: return false
        }
    }

    static func eligibleFailures(_ failures: Set<URL>, declared: [URL]) -> Set<URL> {
        failures.intersection(declared)
    }

    /// Include a native URL only after its actual attach/load command was attempted.
    /// endBeforeAudioReady is ambiguous (video could have failed) unless a prior
    /// actual audio failure already recorded this URL.
    static func nativeAttemptFailed(_ url: String, attempted: Set<String>, reason: String) -> Bool {
        attempted.contains(url) && reason != "endBeforeAudioReady"
    }
}
