import Foundation

/// Retained only in the current playback owner. Two monotonic user-ordered
/// codec transitions at most; the original creation time is never renewed.
nonisolated struct MacRedirectTrapContext: Sendable {
    let data: PlayURLData
    let codec: VideoCodecPreference
    let isCellularNetwork: Bool
    var probeEvidence: SharedPlaybackCDNLiveProbeOwner.Evidence = .empty
    let createdAt = Date()
    var consumedAlternates = 0
    static let maxAlternates = 2
}

extension MacDeclaredPlaybackPlan {
    @MainActor func sameQualityCleanRedirectAlternative(
        health: @escaping (String, PlaybackCDNRouteHealthScope) -> PlaybackCDNRouteHealthSummary = {
            PlaybackCDNRouteHealthStore.shared.summary(host: $0, scope: $1)
        },
        excludingFailedURLs: Set<URL> = [],
        now: Date = Date(),
        currentScope: PlaybackCDNRouteHealthScope = .current(),
        currentCodec: VideoCodecPreference = .stored(),
        isAutomaticSelection: Bool = SharedDeclaredPlaybackNetworkSelection.current().isAutomatic
    ) -> MacDeclaredPlaybackPlan? {
        guard var context = redirectTrapContext, context.consumedAlternates < MacRedirectTrapContext.maxAlternates,
              scope == currentScope, !scope.isUnknown,
              now.timeIntervalSince(context.createdAt) >= 0,
              now.timeIntervalSince(context.createdAt) <= 30,
              context.codec == currentCodec,
              // A manual signed route must never be replaced by automatic recovery.
              isAutomaticSelection, networkSelection.isAutomatic,
              variant.dynamicRange == .sdr, expectsExternalAudio,
              variant.audioURL != nil, !audioCandidates.isEmpty || !knownFailedAudioCandidates.isEmpty
        else { return nil }

        let avoidedHosts = MPVVideoRedirectHostAvoidance.shared.avoidedHosts(scope: scope, now: now)
        let rendition = HLSVideoRenditionSelection.codecFallbackRenditions(
            startupVariant: variant, playURLData: context.data, codecPreference: context.codec,
            limit: 1, allowsHDRStartupFallback: false
        ) {
            { stream in
                let route = MPVDeclaredAutoRoutePlan.resolve(primary: URL(string: stream.baseURL), backups: stream.backupPlayURLs,
                    requestedPreference: .automatic, hint: context.probeEvidence.hint, scope: scope,
                    liveFailedHosts: context.probeEvidence.failedHosts, healthSummary: health, isCellularNetwork: context.isCellularNetwork,excludeBiliMCDN:networkSelection.excludeBiliMCDN,regionalPreference:networkSelection.regionalPreference)
                return route.orderedURLs.first { url in
                    guard !excludingFailedURLs.contains(url), !url.isPCDNOrMCDNURL,
                          BiliDeclaredMediaPolicy.acceptsRelay(url), let host = url.host,
                          !context.probeEvidence.failedHosts.contains(host.lowercased()) else { return false }
                    let summary = health(host, scope)
                    return !summary.isDegraded && !avoidedHosts.contains(host.lowercased())
                }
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
        guard !summary.isDegraded, !avoidedHosts.contains(host.lowercased()) else { return nil }
        let route = MPVDeclaredAutoRoutePlan.resolve(primary: URL(string: stream.baseURL), backups: stream.backupPlayURLs,
            requestedPreference: .automatic, hint: context.probeEvidence.hint, scope: scope,
            liveFailedHosts: context.probeEvidence.failedHosts, healthSummary: health, isCellularNetwork: context.isCellularNetwork,excludeBiliMCDN:networkSelection.excludeBiliMCDN,regionalPreference:networkSelection.regionalPreference)
        guard route.orderedURLs.contains(url) else { return nil }
        let candidates = ([url] + route.orderedURLs).removingDuplicates().filter {
            BiliDeclaredMediaPolicy.acceptsRelay($0) && !excludingFailedURLs.contains($0) && networkSelection.permitsDeclaredMediaURL($0)
        }
        guard candidates.first == url else { return nil }

        context.consumedAlternates += 1
        return MacDeclaredPlaybackPlan(scope: scope, credentialVersion: credentialVersion, accountMID: accountMID,
            videoCandidates: Array(candidates.prefix(3)), audioCandidates: audioCandidates,
            knownFailedAudioCandidates: knownFailedAudioCandidates, audioProbePrefixBytes: audioProbePrefixBytes,
            requiresHardwareDecode: requiresHardwareDecode, variant: alternate, redirectTrapContext: context.consumedAlternates < MacRedirectTrapContext.maxAlternates ? context : nil,
            manualManifest: manualManifest,audioCompatibilityFallbackStreamIDs:audioCompatibilityFallbackStreamIDs,
            audioContinuitySettings:audioContinuitySettings,networkSelection:networkSelection,streamSource:streamSource,
            confirmedColdAudioCapability:confirmedColdAudioCapability)
    }
}
