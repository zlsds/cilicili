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
}

nonisolated enum MacAudioRefreshRecoveryBudget {
    static func allows(attempts: Int, isLoading: Bool, current: Bool, automatic: Bool,
                       networkUnavailable: Bool, hasExactRepresentation: Bool) -> Bool {
        automatic && hasExactRepresentation && SharedPlaybackRefreshPolicy.canStartPlayURLRefresh(
            attemptCount: attempts, limit: 1, isLoading: isLoading, isCurrent: current,
            isNetworkUnavailable: networkUnavailable, retryNotBefore: nil, now: Date())
    }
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
