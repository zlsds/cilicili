import Foundation

/// Retained only in memory on the initial plan. A replacement plan deliberately
/// has no context, so the early shortcut cannot cycle across representations.
struct MacRedirectTrapContext: Sendable {
    let data: PlayURLData
    let codec: VideoCodecPreference
    let isCellularNetwork: Bool
    var probeEvidence: SharedPlaybackCDNLiveProbeOwner.Evidence = .empty
    let createdAt = Date()
}

extension MacDeclaredPlaybackPlan {
    @MainActor func sameQualityCleanRedirectAlternative(
        health: @escaping (String, PlaybackCDNRouteHealthScope) -> PlaybackCDNRouteHealthSummary = {
            PlaybackCDNRouteHealthStore.shared.summary(host: $0, scope: $1)
        },
        now: Date = Date(),
        currentScope: PlaybackCDNRouteHealthScope = .current(),
        currentCodec: VideoCodecPreference = .stored(),
        isAutomaticSelection: Bool = SharedDeclaredPlaybackNetworkSelection.current().isAutomatic
    ) -> MacDeclaredPlaybackPlan? {
        guard let context = redirectTrapContext, scope == currentScope, !scope.isUnknown,
              now.timeIntervalSince(context.createdAt) >= 0,
              now.timeIntervalSince(context.createdAt) <= 30,
              context.codec == currentCodec,
              // A manual signed route must never be replaced by automatic recovery.
              isAutomaticSelection, networkSelection.isAutomatic,
              variant.dynamicRange == .sdr, expectsExternalAudio,
              variant.audioURL != nil, !audioCandidates.isEmpty || !knownFailedAudioCandidates.isEmpty
        else { return nil }

        let rendition = HLSVideoRenditionSelection.codecFallbackRenditions(
            startupVariant: variant, playURLData: context.data, codecPreference: context.codec,
            limit: 1, allowsHDRStartupFallback: false
        ) {
            { stream in
                MPVDeclaredAutoRoutePlan.resolve(primary: URL(string: stream.baseURL), backups: stream.backupPlayURLs,
                    requestedPreference: .automatic, hint: context.probeEvidence.hint, scope: scope,
                    liveFailedHosts: context.probeEvidence.failedHosts, healthSummary: health, isCellularNetwork: context.isCellularNetwork).primaryURL
            }
        }.first
        guard let alternate = HLSVideoRenditionSelection.codecFallbackVariant(startupVariant: variant, rendition: rendition),
              alternate.id != variant.id, alternate.quality == variant.quality,
              alternate.dynamicRange == variant.dynamicRange,
              alternate.audioURL == variant.audioURL, alternate.audioStream == variant.audioStream,
              let stream = alternate.videoStream,
              let url = alternate.videoURL, !url.isPCDNOrMCDNURL,
              BiliDeclaredMediaPolicy.acceptsRelay(url),
              stream.backupPlayURLs.contains(url) || URL(string: stream.baseURL) == url,
              let host = url.host else { return nil }

        let summary = health(host, scope)
        guard !summary.isDegraded, summary.recentFailures == 0 else { return nil }
        let route = MPVDeclaredAutoRoutePlan.resolve(primary: URL(string: stream.baseURL), backups: stream.backupPlayURLs,
            requestedPreference: .automatic, hint: context.probeEvidence.hint, scope: scope,
            liveFailedHosts: context.probeEvidence.failedHosts, healthSummary: health, isCellularNetwork: context.isCellularNetwork)
        guard route.orderedURLs.contains(url) else { return nil }
        let candidates = ([url] + route.orderedURLs).removingDuplicates().filter(BiliDeclaredMediaPolicy.acceptsRelay)
        guard candidates.first == url else { return nil }

        return MacDeclaredPlaybackPlan(scope: scope, credentialVersion: credentialVersion, accountMID: accountMID,
            videoCandidates: Array(candidates.prefix(3)), audioCandidates: audioCandidates,
            knownFailedAudioCandidates: knownFailedAudioCandidates, audioProbePrefixBytes: audioProbePrefixBytes,
            requiresHardwareDecode: requiresHardwareDecode, variant: alternate, redirectTrapContext: nil,
            manualManifest: manualManifest,audioCompatibilityFallbackStreamIDs:audioCompatibilityFallbackStreamIDs,
            audioContinuitySettings:audioContinuitySettings,networkSelection:networkSelection,streamSource:streamSource)
    }
}
