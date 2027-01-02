import Foundation

/// One selection policy compiled by the native mobile and desktop targets.
/// Request acquisition and platform-specific admission remain outside this policy.
nonisolated enum SharedPlaybackVariantSelection {
    /// Resolve preference once per response, outside immutable request/cache
    /// ownership. Observed health can change without invalidating that owner.
    static func effectiveRegionalPreference(in data:PlayURLData,configured:PlaybackCDNRegionalPreference,
        scope:PlaybackCDNRouteHealthScope,
        learned:((PlaybackCDNRouteHealthScope)->PlaybackCDNRegionalPreference)?=nil,
        zone:((PlaybackCDNRouteHealthScope)->BiliFirstPartyZoneProfile?)?=nil)->PlaybackCDNRegionalPreference {
        guard configured.isAutomatic else{return configured}
        func hasRegion(_ raw:String)->Bool {
            URL(string:raw).flatMap(PlaybackCDNRegionalPreference.DeclaredRegion.parse) != nil
        }
        let streams=(data.dash?.video ?? [])+(data.dash?.audio ?? [])
        if streams.contains(where:{ hasRegion($0.baseURL) || $0.backupPlayURLs.contains(where:{
            PlaybackCDNRegionalPreference.DeclaredRegion.parse($0) != nil
        }) }) || (data.durl ?? []).contains(where:{ hasRegion($0.url) || ($0.backupURL ?? []).contains(where:hasRegion) }) {
            // A manual region has already returned above. First-party
            // egress metadata is a weak affinity only; if absent, retain
            // corroborated observed route labels or neutral ordering.
            let profile:BiliFirstPartyZoneProfile?
            if let zone {profile=zone(scope)}
            else {profile=BiliFirstPartyZoneLookup.shared.automaticProfileAndSchedule(scope:scope)}
            if let profile,let affinity=PlaybackCDNRegionalPreference.automaticFromZone(profile){return affinity}
            return learned?(scope) ?? PlaybackCDNRouteHealthStore.shared.learnedRegionalPreference(scope:scope)
        }
        return configured
    }
    static func variants(from data: PlayURLData, usesDeclaredAutomaticMPV: Bool,
        cdnPreference: PlaybackCDNPreference, codecPreference: VideoCodecPreference,
        requiresHardwareDecode: Bool, prefersBackupAudioURL: Bool,
        hint: MPVDeclaredAutoHostHint = .none, scope: PlaybackCDNRouteHealthScope,
        avoidedAudioHosts: Set<String> = [], liveHealthyUPOSRescueHosts: [String] = [],
        health: ((String, PlaybackCDNRouteHealthScope) -> PlaybackCDNRouteHealthSummary)? = nil,
        isCellularNetwork: Bool = CellularBiliTrafficCompatibility.currentState.isCellularNetwork,
        declaredNetwork: SharedDeclaredPlaybackNetworkSelection? = nil,
        regionalPreference:PlaybackCDNRegionalPreference = .automatic,
        effectiveRegionalPreferenceOverride:PlaybackCDNRegionalPreference?=nil) -> [PlayVariant] {
        if usesDeclaredAutomaticMPV {
            return MPVDeclaredAutoVariantBuilder.playVariants(from: data, hint: hint, scope: scope,
                codecPreference: codecPreference, requiresHardwareDecode: requiresHardwareDecode,
                prefersBackupAudioURL: prefersBackupAudioURL, avoidedAudioHosts: avoidedAudioHosts,
                liveHealthyUPOSRescueHosts: liveHealthyUPOSRescueHosts, healthSummary: health,
                isCellularNetwork: isCellularNetwork,
                excludeBiliMCDN: declaredNetwork?.excludeBiliMCDN ?? SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN(),
                regionalPreference:effectiveRegionalPreferenceOverride ?? effectiveRegionalPreference(in:data,
                    configured:declaredNetwork?.regionalPreference ?? regionalPreference,scope:scope),
                allowSameOriginEstgMirrorAcceleration: declaredNetwork?.allowSameOriginEstgMirrorAcceleration
                    ?? SharedDeclaredPlaybackNetworkSelection.allowsSameOriginEstgMirrorAcceleration())
        }
        return data.playVariants(cdnPreference: cdnPreference, codecPreference: codecPreference,
            requiresHardwareDecode: requiresHardwareDecode, prefersBackupAudioURL: prefersBackupAudioURL,
            declaredNetwork: declaredNetwork, isCellularNetwork: isCellularNetwork)
    }
    static func preferredDefaultVariant(in variants: [PlayVariant], requestedQuality: Int?,
        shouldPreferEfficientVideo: Bool) -> PlayVariant? {
        let playableVariants = sortedPlayVariants(variants, shouldPreferEfficientVideo: shouldPreferEfficientVideo)
            .filter(\.isPlayable)
        guard let requestedQuality else { return playableVariants.first ?? variants.first }
        return preferredPlayableVariant(in: playableVariants, preferredQuality: requestedQuality)
    }
    static func variantFrameRate(_ variant: PlayVariant) -> Double {
        if let frameRate = DASHStream.numericFrameRate(from: variant.frameRate) { return frameRate }
        if [116, 74].contains(variant.quality) || variant.title.contains("高帧") || variant.title.contains("60")
            || variant.badge?.contains("高帧") == true || variant.badge?.contains("60") == true
        {
            return 60
        }
        return 0
    }
    static func preferredPlayableVariant(in sortedPlayableVariants: [PlayVariant], preferredQuality: Int)
        -> PlayVariant?
    {
        if let exact = sortedPlayableVariants.first(where: { $0.satisfiesPreferredQuality(preferredQuality) }) {
            return exact
        }
        guard let idx = BiliVideoQuality.supportedQualities.firstIndex(of: preferredQuality) else { return nil }
        for quality in BiliVideoQuality.supportedQualities.dropFirst(idx + 1) {
            if let variant = sortedPlayableVariants.first(where: { $0.quality == quality }) { return variant }
        }
        return nil
    }
    static func variant(_ candidate: PlayVariant, isBetterThan current: PlayVariant) -> Bool {
        if candidate.isProgressiveFastStart != current.isProgressiveFastStart {
            return !candidate.isProgressiveFastStart && current.isProgressiveFastStart
        }
        if candidate.quality != current.quality { return candidate.quality > current.quality }
        let (candidateFPS, currentFPS) = (variantFrameRate(candidate), variantFrameRate(current))
        return candidateFPS != currentFPS
            ? candidateFPS > currentFPS : (candidate.bandwidth ?? 0) > (current.bandwidth ?? 0)
    }
    static func sortedPlayVariants(_ variants: [PlayVariant], shouldPreferEfficientVideo: Bool) -> [PlayVariant] {
        return variants.sorted { lhs, rhs in
            if lhs.isPlayable != rhs.isPlayable { return lhs.isPlayable && !rhs.isPlayable }
            let (lhsFPS, rhsFPS) = (variantFrameRate(lhs), variantFrameRate(rhs))
            if shouldPreferEfficientVideo {
                if lhs.isHardwareDecodingCompatible != rhs.isHardwareDecodingCompatible {
                    return lhs.isHardwareDecodingCompatible && !rhs.isHardwareDecodingCompatible
                }
                if (lhsFPS >= 50) != (rhsFPS >= 50) { return lhsFPS < 50 }
            }
            if lhs.isProgressiveFastStart != rhs.isProgressiveFastStart {
                return !lhs.isProgressiveFastStart && rhs.isProgressiveFastStart
            }
            if lhs.quality != rhs.quality { return lhs.quality > rhs.quality }
            return lhsFPS != rhsFPS ? lhsFPS > rhsFPS : (lhs.bandwidth ?? 0) > (rhs.bandwidth ?? 0)
        }
    }
}

/// Existing persisted mobile preference keys; 0 remains the user-selected automatic sentinel.
/// Reads never rewrite settings, including unknown values from older/newer versions.
nonisolated enum SharedPlaybackQualityPreference {
    static let preferredKey = "cc.bili.playback.preferredVideoQuality.v1"
    static let cellularKey = "cc.bili.playback.cellularPreferredVideoQuality.v1"
    static let defaultPreferred = 112
    static let defaultCellular = 64
    static func normalized(_ quality: Int?) -> Int? {
        guard let quality, BiliVideoQuality.supportedQualities.contains(quality) else { return nil }
        return quality
    }
    static func read(_ key: String, default fallback: Int?, in userDefaults: UserDefaults = .standard) -> Int? {
        guard let stored = userDefaults.object(forKey: key) as? Int else { return fallback }
        return stored == 0 ? nil : normalized(stored)
    }
    static func effective(preferred: Int?, cellular: Int?, networkClass: PlaybackEnvironment.NetworkClass) -> Int? {
        switch networkClass {
        case .cellular, .constrained: cellular ?? preferred
        case .wifi, .unknown: preferred
        }
    }
    static func target(preferred: Int?, cellular: Int?, networkClass: PlaybackEnvironment.NetworkClass) -> Int {
        effective(preferred: preferred, cellular: cellular, networkClass: networkClass) ?? defaultPreferred
    }
    static func storedTarget(in userDefaults: UserDefaults = .standard,
        networkClass: PlaybackEnvironment.NetworkClass) -> Int {
        target(preferred: read(preferredKey, default: defaultPreferred, in: userDefaults),
            cellular: read(cellularKey, default: defaultCellular, in: userDefaults), networkClass: networkClass)
    }
}
