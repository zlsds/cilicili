import Foundation
import OSLog
import UIKit

nonisolated enum HLSVideoRenditionPlanner {
    static func progressiveFallbackVariant(
        startupVariant: PlayVariant, playURLData: PlayURLData?, cdnPreference: PlaybackCDNPreference,
        codecPreference: VideoCodecPreference, declaredAutoHint: MPVDeclaredAutoHostHint? = nil,
        avoidedAudioHosts: Set<String> = [],
        liveHealthyUPOSRescueHosts: [String] = [],
        regionalPreference: PlaybackCDNRegionalPreference = .automatic
    ) -> PlayVariant? {
        HLSVideoRenditionSelection.progressiveFallbackVariant(
            startupVariant: startupVariant, playURLData: playURLData
        ) { playURLData in
            if let declaredAutoHint, cdnPreference == .automatic {
                return MPVDeclaredAutoVariantBuilder.playVariants(
                    from: playURLData,
                    hint: declaredAutoHint,
                    scope: .current(),
                    codecPreference: codecPreference,
                    requiresHardwareDecode: false,
                    prefersBackupAudioURL: PlaybackAudioURLPolicy.stored(),
                    avoidedAudioHosts: avoidedAudioHosts,
                    liveHealthyUPOSRescueHosts: liveHealthyUPOSRescueHosts,
                    regionalPreference: regionalPreference)
            }
            return playURLData.playVariants(
                cdnPreference: cdnPreference, codecPreference: codecPreference, requiresHardwareDecode: false)
        }
    }
    static func codecFallbackVariant(
        startupVariant: PlayVariant, playURLData: PlayURLData?, cdnPreference: PlaybackCDNPreference,
        codecPreference: VideoCodecPreference, allowsHDRStartupFallback: Bool = false,
        declaredAutoHint: MPVDeclaredAutoHostHint? = nil,
        liveFailedHosts: Set<String> = [],
        liveHealthyUPOSRescueHosts: [String] = [],
        regionalPreference: PlaybackCDNRegionalPreference = .automatic
    ) -> PlayVariant? {
        HLSVideoRenditionSelection.codecFallbackVariant(
            startupVariant: startupVariant,
            rendition: codecFallbackRenditions(
                startupVariant: startupVariant, playURLData: playURLData, cdnPreference: cdnPreference,
                codecPreference: codecPreference, limit: 1, allowsHDRStartupFallback: allowsHDRStartupFallback,
                declaredAutoHint: declaredAutoHint,
                liveFailedHosts: liveFailedHosts,
                liveHealthyUPOSRescueHosts: liveHealthyUPOSRescueHosts,
                regionalPreference: regionalPreference
            ).first)
    }
    static func codecFallbackRenditions(
        startupVariant: PlayVariant, playURLData: PlayURLData?, cdnPreference: PlaybackCDNPreference,
        codecPreference: VideoCodecPreference, limit: Int, allowsHDRStartupFallback: Bool = false,
        declaredAutoHint: MPVDeclaredAutoHostHint? = nil,
        liveFailedHosts: Set<String> = [],
        liveHealthyUPOSRescueHosts: [String] = [],
        regionalPreference: PlaybackCDNRegionalPreference = .automatic
    ) -> [PlayerVideoRenditionSource] {
        HLSVideoRenditionSelection.codecFallbackRenditions(
            startupVariant: startupVariant, playURLData: playURLData, codecPreference: codecPreference,
            limit: limit, allowsHDRStartupFallback: allowsHDRStartupFallback
        ) {
            let scope = PlaybackCDNRouteHealthScope.current()
            return { stream in
                if let declaredAutoHint, cdnPreference == .automatic {
                    return MPVDeclaredAutoRoutePlan.resolve(
                        primary: URL(string: stream.baseURL),
                        backups: stream.backupPlayURLs,
                        requestedPreference: .automatic,
                        hint: declaredAutoHint,
                        scope: scope,
                        liveFailedHosts: liveFailedHosts,
                        liveHealthyUPOSRescueHosts: liveHealthyUPOSRescueHosts,
                        regionalPreference: regionalPreference).primaryURL
                }
                return stream.playURL(cdnPreference: cdnPreference)
            }
        }
    }
}

struct VideoDetailPlaybackQualityMenuItem: Identifiable, Equatable {
    let variant: PlayVariant
    let title: String
    let subtitle: String?
    let systemImage: String
    let isDisabled: Bool
    var id: String { variant.id }
}

enum VideoDetailPlaybackQualityMenuBuilder {
    static func inlineQualityButtonTitle(selectedPlayVariant: PlayVariant?) -> String {
        selectedPlayVariant?.compactAccessoryTitle ?? "清晰度"
    }
    static func accessoryQualityButtonTitle(selectedPlayVariant: PlayVariant?, isSwitchingPlayQuality: Bool) -> String {
        isSwitchingPlayQuality ? "切换中" : (selectedPlayVariant?.compactAccessoryTitle ?? "清晰度")
    }
    static func makeQualityMenuItems(
        playVariants: [PlayVariant], selectedPlayVariant: PlayVariant?, pendingPlayVariantID: String?,
        isSwitchingPlayQuality: Bool
    ) -> [VideoDetailPlaybackQualityMenuItem] {
        var seenQualities = Set<Int>()
        let compactVariants = playVariants.filter { seenQualities.insert($0.quality).inserted }
        return compactVariants.map { variant in
            let isPending =
                pendingPlayVariantID.map { pendingID in
                    pendingID == variant.id || playVariants.first { $0.id == pendingID }?.quality == variant.quality
                } ?? false
            let systemImage: String =
                if !variant.isPlayable { "lock.fill" } else if isPending {
                    "arrow.triangle.2.circlepath"
                } else if selectedPlayVariant?.quality == variant.quality { "largecircle.fill.circle" } else {
                    "circle"
                }
            return VideoDetailPlaybackQualityMenuItem(
                variant: variant, title: variant.qualityMenuTitle,
                subtitle: routeSubtitle(for: variant, selectedPlayVariant: selectedPlayVariant),
                systemImage: systemImage, isDisabled: !variant.isPlayable || isSwitchingPlayQuality)
        }
    }
    private static func routeSubtitle(for menuVariant: PlayVariant, selectedPlayVariant: PlayVariant?) -> String? {
        if menuVariant.isAvailabilityPending {
            let details = menuVariant.subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
            return details.isEmpty ? "DASH" : "\(details) · DASH"
        }
        let isSelectedQuality = selectedPlayVariant?.quality == menuVariant.quality
        let routeVariant = isSelectedQuality ? (selectedPlayVariant ?? menuVariant) : menuVariant
        let isFallback = isSelectedQuality && selectedPlayVariant?.id != menuVariant.id
        guard routeVariant.isPlayable else { return nil }
        if routeVariant.isProgressiveFastStart { return isFallback ? "单流兜底" : "单流" }
        guard let videoStream = routeVariant.videoStream else { return "DASH" }
        if !videoStream.isHardwareDecodingCompatibleVideo { return isFallback ? "软解兜底" : "软解 DASH" }
        return switch videoStream.videoCodecFamily {
        case .h264: isFallback ? "H.264 兜底" : "H.264 DASH"
        case .hevc: isFallback ? "HEVC 兜底" : "硬解 DASH"
        case .av1: isFallback ? "AV1 兜底" : "AV1 DASH"
        case .unknown: isFallback ? "编码兜底" : "硬解 DASH"
        }
    }
}

extension VideoDetailViewModel {
    var hlsRenditionPrebuildLimit: Int {
        let environment = PlaybackEnvironment.current
        guard !environment.shouldPreferConservativePlayback else { return 0 }
        return switch environment.networkClass {
        case .wifi: 2
        case .unknown: 1
        case .cellular, .constrained: 0
        }
    }
    func scheduleHLSRenditionPrebuildAfterFirstFrameIfNeeded(
        startupVariant: PlayVariant?, targetVariant: PlayVariant?, cid: Int?, page: Int?
    ) {
        cancelHLSRenditionPrebuildTask(advancesGeneration: false)
        hlsRenditionPrebuildGeneration += 1
        let prebuildGeneration = hlsRenditionPrebuildGeneration
        let limit = hlsRenditionPrebuildLimit
        guard !isMacReferenceRoute,currentPrefersLocalHLSWarmup, playbackContentMode == .video, !isPlaybackInvalidatedForNavigation,
            let cid, let startupVariant, let startupAudioURL = startupVariant.audioURL, limit > 0
        else { return }
        let pool = sortedPlayVariants(playVariants).filter {
            $0.isPlayable && $0.id != startupVariant.id && $0.audioURL == startupAudioURL
                && $0.videoStream?.isHardwareDecodingCompatibleVideo == true && $0.videoURL != nil
        }
        guard !pool.isEmpty else { return }
        var candidates = [PlayVariant]()
        var seen = Set<String>()
        func append(_ variant: PlayVariant?) {
            if candidates.count < limit, let variant, seen.insert(variant.id).inserted { candidates.append(variant) }
        }
        append(pool.first { $0.id == targetVariant?.id })
        let targetQuality = targetVariant?.quality ?? startupVariant.quality
        for quality in [targetQuality, 112, 80, 64, 32] { append(pool.first { $0.quality == quality }) }
        pool.forEach(append)
        guard !candidates.isEmpty else { return }
        let bvid = detail.bvid
        PlayerMetricsLog.record(
            .manifestStage, metricsID: bvid, title: detail.title,
            message: "prebuildQueued=\(Self.hlsQualitySummary(candidates.map(\.quality)))")
        hlsRenditionPrebuildTask = Task(priority: .utility) { [weak self, candidates] in
            guard let self else { return }
            defer {
                if self.hlsRenditionPrebuildGeneration == prebuildGeneration { self.hlsRenditionPrebuildTask = nil }
            }
            let canContinue = {
                !Task.isCancelled && !self.isPlaybackInvalidatedForNavigation && self.detail.bvid == bvid
                    && self.selectedCID == cid && self.stablePlayerViewModel?.isBuffering != true
                    && self.hlsRenditionPrebuildGeneration == prebuildGeneration
            }
            guard canContinue(), await self.waitForFirstFrameOrFailure(), canContinue() else { return }
            try? await Task.sleep(nanoseconds: Self.hlsRenditionPrebuildDelayNanoseconds)
            guard canContinue(), self.stablePlayerViewModel != nil else { return }
            let playbackTime = self.currentPlaybackResumeTime()
            for (index, candidate) in candidates.enumerated() {
                guard canContinue() else { break }
                if index > 0 {
                    try? await Task.sleep(nanoseconds: Self.hlsRenditionPrebuildStepNanoseconds)
                    guard canContinue() else { break }
                }
                let didWarm =
                    playbackTime > 0.25
                    ? await VideoPreloadCenter.shared.warmVariantAroundSeek(
                        candidate, bvid: bvid, cid: cid, page: page, playbackTime: playbackTime,
                        timeout: Self.hlsRenditionPrebuildTimeout)
                    : await VideoPreloadCenter.shared.warmVariantAndWaitCached(
                        candidate, bvid: bvid, cid: cid, page: page, delay: 0, timeout: Self.hlsRenditionPrebuildTimeout
                    )
                guard !Task.isCancelled, !self.isPlaybackInvalidatedForNavigation,
                    self.hlsRenditionPrebuildGeneration == prebuildGeneration
                else { break }
                PlayerMetricsLog.record(
                    .manifestStage, metricsID: self.detail.bvid, title: self.detail.title,
                    message: "prebuild q\(candidate.quality)=\(didWarm ? "ready" : "skip")")
            }
        }
    }
    func cancelHLSRenditionPrebuildTask(advancesGeneration: Bool = true) {
        hlsRenditionPrebuildTask?.cancel()
        hlsRenditionPrebuildTask = nil
        if advancesGeneration { hlsRenditionPrebuildGeneration += 1 }
    }
    func recordHLSVideoVariantPlan(startupVariant: PlayVariant, alternateVideoRenditions: [PlayerVideoRenditionSource])
    {
        guard !alternateVideoRenditions.isEmpty else { return }
        let qualities = [startupVariant.quality] + alternateVideoRenditions.map(\.quality)
        PlayerMetricsLog.record(
            .manifestStage, metricsID: detail.bvid, title: detail.title,
            message: "plannedDetailVideo=\(Self.hlsQualitySummary(qualities))")
    }
    nonisolated static func hlsQualitySummary(_ qualities: [Int]) -> String {
        var seen = Set<Int>()
        let unique = qualities.filter { seen.insert($0).inserted }
        return unique.isEmpty ? "-" : unique.map { "q\($0)" }.joined(separator: "/")
    }
    func handleBufferingPressure(_ count: Int, reason: String? = nil) {
        let resolvedReason = reason ?? stablePlayerViewModel?.lastBufferingPressureReason ?? "rebuffer"
        guard !isPlaybackInvalidatedForNavigation,
            PlaybackBufferingAccountingPolicy.shouldTriggerPressure(
                count: count, reason: resolvedReason, isAppInBackground: UIApplication.shared.applicationState == .background),
            count != lastBufferingCDNRefreshCount
        else { return }
        lastBufferingCDNRefreshCount = count
        let (bvid, cid, page, title) = (detail.bvid, selectedCID, selectedPageNumber, detail.title)
        let previousPreference = libraryStore.effectivePlaybackCDNPreference
        guard libraryStore.playbackCDNPreference == .automatic else { return }
        PlayerMetricsLog.record(
            .network, metricsID: bvid, title: title,
            message: "bufferingPressure count=\(count) reason=\(resolvedReason) cdnRefresh=requested cdnAvoid=unattributed")
        PlaybackCDNProbeCoordinator.shared.refreshForPlaybackPressure(libraryStore: libraryStore, owner: self)
        cancelBufferingCDNRefreshTask(advancesGeneration: false)
        bufferingCDNRefreshGeneration += 1
        let refreshGeneration = bufferingCDNRefreshGeneration
        bufferingCDNRefreshTask = Task { @MainActor [weak self, previousPreference] in
            defer {
                if self?.bufferingCDNRefreshGeneration == refreshGeneration { self?.bufferingCDNRefreshTask = nil }
            }
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard let self, self.isCurrentPlaybackContext(bvid: bvid, cid: cid, page: page),
                self.bufferingCDNRefreshGeneration == refreshGeneration
            else { return }
            let updatedPreference = self.libraryStore.effectivePlaybackCDNPreference
            if updatedPreference != previousPreference {
                PlayerMetricsLog.record(
                    .network, metricsID: bvid, title: title,
                    message:
                        "bufferingPressure cdnPreference \(previousPreference.rawValue)->\(updatedPreference.rawValue)")
            }
        }
    }
    func cancelBufferingCDNRefreshTask(advancesGeneration: Bool = true) {
        bufferingCDNRefreshTask?.cancel()
        bufferingCDNRefreshTask = nil
        if advancesGeneration { bufferingCDNRefreshGeneration += 1 }
    }
    func rankPlaybackCDNCandidatesAfterFirstFrameIfNeeded(_ variant: PlayVariant?, cid: Int?) {
        guard !isMacReferenceRoute,!isPlaybackInvalidatedForNavigation, libraryStore.playbackCDNPreference == .automatic,
            !PlaybackEnvironment.current.shouldPreferConservativePlayback, let cid, let variant, variant.isPlayable,
            variant.videoStream?.backupPlayURLs.isEmpty == false || variant.audioStream?.backupPlayURLs.isEmpty == false
        else { return }
        let (bvid, variantID) = (detail.bvid, variant.id)
        trackBackgroundTask(
            Task(priority: .utility) { [weak self, variant] in
                guard let self, await self.waitForFirstFrameOrFailure() else { return }
                let isCurrent = {
                    !Task.isCancelled && !self.isPlaybackInvalidatedForNavigation && self.detail.bvid == bvid
                        && self.selectedCID == cid && self.selectedPlayVariant?.id == variantID
                }
                guard isCurrent() else { return }
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                guard isCurrent() else { return }
                let cdnPreference = self.libraryStore.effectivePlaybackCDNPreference
                let headers = BiliHLSManifestBuilder.httpHeaders(referer: "https://www.bilibili.com/video/\(bvid)")
                await PlayerMetricsLog.withSignpostedInterval(
                    "VideoDetailCDNRanking", message: "bvid=\(bvid) q=\(variant.quality)"
                ) {
                    await PlaybackStartupURLProbeService.rankVariantCandidates(
                        for: variant, cdnPreference: cdnPreference, headers: headers)
                }
            })
    }
    func warmSelectedVariantAfterFirstFrameIfNeeded(_ variant: PlayVariant?, cid: Int?, page: Int?) {
        guard !isMacReferenceRoute,currentPrefersLocalHLSWarmup, !isPlaybackInvalidatedForNavigation, let cid, let variant,
            !variant.isProgressiveFastStart
        else { return }
        let (bvid, variantID) = (detail.bvid, variant.id)
        trackBackgroundTask(
            Task(priority: .utility) { [weak self, variant] in
                guard let self, await self.waitForFirstFrameOrFailure(), !Task.isCancelled,
                    !self.isPlaybackInvalidatedForNavigation, self.detail.bvid == bvid, self.selectedCID == cid,
                    self.selectedPlayVariant?.id == variantID
                else { return }
                await VideoPreloadCenter.shared.warmVariant(variant, bvid: bvid, cid: cid, page: page, delay: 0.25)
            })
    }
    func schedulePgcPlaybackSigningKeyWarmup() {
        guard detail.isPGCEpisode, playbackOptions.usesStartupCaches, !isPlaybackInvalidatedForNavigation else {
            return
        }
        trackBackgroundTask(
            Task(priority: .userInitiated) { [api] in
                if !Task.isCancelled { await api.prewarmPlaybackSigningKeys(priority: URLSessionTask.highPriority) }
            })
    }
    func scheduleDetailAndPlaybackPreloadIfMissingCID(priority: TaskPriority = .utility) {
        guard playbackOptions.usesStartupCaches, !detail.isPGCEpisode, !isPlaybackInvalidatedForNavigation,
            selectedCID == nil, !detail.bvid.isEmpty
        else { return }
        let (seedDetail, preferredQuality, targetPreferredQuality, cdnPreference) = (
            detail, adaptiveStartupPreferredQuality, targetPlaybackPreferredQuality,
            libraryStore.effectivePlaybackCDNPreference
        )
        trackBackgroundTask(
            Task(priority: priority) { [api] in
                guard !Task.isCancelled else { return }
                await VideoPreloadCenter.shared.prioritizePlayback(for: seedDetail)
                guard !Task.isCancelled else { return }
                await VideoPreloadCenter.shared.preloadDetailAndPlayback(
                    seedDetail, api: api, preferredQuality: preferredQuality,
                    targetPreferredQuality: targetPreferredQuality, cdnPreference: cdnPreference, warmsMedia: true,
                    mediaWarmupDelay: 0.15, priority: priority)
            })
    }
    func videoCodecFamily(_ variant: PlayVariant) -> String? {
        if let codecid = variant.videoStream?.codecid {
            switch codecid {
            case 7: return "avc"
            case 12: return "hevc"
            case 13: return "av1"
            default: break
            }
        }
        let codec = (variant.videoStream?.codecs ?? variant.codec ?? "").lowercased()
        if codec.contains("avc1") || codec.contains("avc3") { return "avc" }
        if codec.contains("hvc1") || codec.contains("hev1") || codec.contains("dvh1") || codec.contains("dvhe") {
            return "hevc"
        }
        if codec.contains("av01") { return "av1" }
        return nil
    }
    func playerIdentity(for variant: PlayVariant) -> String {
        let audioIdentity =
            playbackContentMode == .audioOnly ? (resolvedVideoListenAudioVariant?.id ?? "audio-missing") : "video-audio"
        return "\(selectedCID ?? 0)-\(variant.id)-\(playbackContentMode.rawValue)-\(audioIdentity)"
    }
    var selectedPageNumber: Int? {
        guard let selectedCID, let page = detail.pages?.first(where: { $0.cid == selectedCID })?.page, page > 1 else {
            return nil
        }
        return page
    }
    func allowsWebpageFallback(bvid: String, cid: Int) -> Bool {
        SharedStartupWebpageIdentity.resolve(
            bvid: bvid, cid: cid, authoritativeBVID: detail.bvid, pages: detail.pages) != nil
    }
    var selectedPage: VideoPage? {
        guard let selectedCID else { return detail.pages?.first }
        return detail.pages?.first(where: { $0.cid == selectedCID }) ?? detail.pages?.first
    }
    var targetPlaybackPreferredQuality: Int? {
        SharedPlaybackQualityPreference.target(preferred: libraryStore.preferredVideoQuality,
            cellular: libraryStore.cellularPreferredVideoQuality, networkClass: PlaybackEnvironment.current.networkClass)
    }
    var adaptiveStartupPreferredQuality: Int? { currentEvictedRenditionIntent?.quality ?? targetPlaybackPreferredQuality }
    func playVariants(from data: PlayURLData) -> [PlayVariant] {
        let usesDeclaredAutomaticMPV = libraryStore.playbackEnginePreference == .mpv
            && libraryStore.playbackCDNPreference == .automatic
        return SharedPlaybackVariantSelection.variants(
            from: data, usesDeclaredAutomaticMPV: usesDeclaredAutomaticMPV,
            cdnPreference: usesDeclaredAutomaticMPV ? .automatic : libraryStore.effectivePlaybackCDNPreference,
            codecPreference: libraryStore.videoCodecPreference,
            requiresHardwareDecode: libraryStore.forceHardwareDecodeEnabled,
            prefersBackupAudioURL: libraryStore.prefersBackupAudioURL,
            hint: usesDeclaredAutomaticMPV ? libraryStore.automaticPlaybackCDNHostHint() : .none, scope: .current(),
            avoidedAudioHosts: usesDeclaredAutomaticMPV ? libraryStore.liveFailedRealProbeHosts() : [],
            liveHealthyUPOSRescueHosts: usesDeclaredAutomaticMPV ? libraryStore.liveHealthyUPOSRescueHosts() : [],
            regionalPreference: usesDeclaredAutomaticMPV ? libraryStore.currentRegionalCDNPreference:.automatic)
    }
    func shouldRefetchForPreferredQuality(_ data: PlayURLData) -> Bool {
        guard let preferredQuality = targetPlaybackPreferredQuality else { return false }
        let variants = playVariants(from: data)
        if variants.contains(where: { $0.satisfiesPreferredQuality(preferredQuality) }) { return false }
        let playable = variants.filter(\.isPlayable)
        if preferredQuality > (playable.map(\.quality).max() ?? 0), !playable.isEmpty,
            playable.allSatisfy(\.isProgressiveFastStart)
        {
            return true
        }
        return data.shouldRefetchForPreferredQuality(preferredQuality)
    }
    func shouldRefetchForStartupQuality(_ data: PlayURLData) -> Bool {
        !playVariants(from: data).contains(where: \.isPlayable)
    }
    func logSelectedPlayVariant(_ variant: PlayVariant?, availableVariants: [PlayVariant], source: String) {
        let selectedFPS = variant.flatMap { DASHStream.displayFrameRate(from: $0.frameRate) } ?? "-"
        PlayerMetricsLog.logger.info(
            "selectedVariant source=\(source, privacy: .public) bvid=\(self.detail.bvid, privacy: .public) preferred=\(self.libraryStore.effectivePreferredVideoQuality ?? 0, privacy: .public) selectedQ=\(variant?.quality ?? 0, privacy: .public) selectedTitle=\(variant?.title ?? "-", privacy: .public) codec=\(variant?.codec ?? "-", privacy: .public) fps=\(selectedFPS, privacy: .public) bandwidth=\(variant?.bandwidth ?? 0, privacy: .public) progressive=\((variant?.isProgressiveFastStart ?? false), privacy: .public) conservative=\(PlaybackEnvironment.current.shouldPreferConservativePlayback, privacy: .public) available=\(Self.qualitySummary(availableVariants), privacy: .public)"
        )
    }
    func variantFrameRate(_ variant: PlayVariant) -> Double {
        SharedPlaybackVariantSelection.variantFrameRate(variant)
    }
    var requestedPlaybackQuality: Int? {
        currentEvictedRenditionIntent?.quality
            ?? (didSelectPlayVariantManually ? manuallySelectedPlayVariantQuality : targetPlaybackPreferredQuality)
    }
    func hasRequestedPlayableVariant(in variants: [PlayVariant]) -> Bool {
        guard let requestedPlaybackQuality else { return true }
        return variants.contains { $0.satisfiesPreferredQuality(requestedPlaybackQuality) }
    }
    func preferredDefaultVariant(in variants: [PlayVariant], preferredQuality: Int? = nil) -> PlayVariant? {
        if preferredQuality == nil, let intent = currentEvictedRenditionIntent,
           let exact = variants.first(where: intent.matchesRendition) { return exact }
        return SharedPlaybackVariantSelection.preferredDefaultVariant(in: variants,
            requestedQuality: preferredQuality ?? requestedPlaybackQuality,
            shouldPreferEfficientVideo: PlaybackEnvironment.current.shouldPreferConservativePlayback)
    }
    nonisolated static func preferredPlayableVariant(in sortedPlayableVariants: [PlayVariant], preferredQuality: Int)
        -> PlayVariant?
    {
        SharedPlaybackVariantSelection.preferredPlayableVariant(in: sortedPlayableVariants, preferredQuality: preferredQuality)
    }
    func variant(_ candidate: PlayVariant, isBetterThan current: PlayVariant) -> Bool {
        SharedPlaybackVariantSelection.variant(candidate, isBetterThan: current)
    }
    func sortedPlayVariants(_ variants: [PlayVariant]) -> [PlayVariant] {
        SharedPlaybackVariantSelection.sortedPlayVariants(variants,
            shouldPreferEfficientVideo: PlaybackEnvironment.current.shouldPreferConservativePlayback)
    }
    nonisolated static func qualitySummary(_ variants: [PlayVariant]) -> String {
        let summary = variants.filter(\.isPlayable).map { "\($0.quality)\($0.isProgressiveFastStart ? "p" : "d")" }
            .joined(separator: ",")
        return summary.isEmpty ? "-" : summary
    }
    func cancelPlayVariantSwitchTask() {
        playVariantSwitchTask?.cancel()
        playVariantSwitchTask = nil
        playVariantSwitchToken = nil
        pendingPlayVariantID = nil
        isSwitchingPlayQuality = false
    }
    var currentPrefersLocalHLSWarmup: Bool {
        stablePlayerViewModel?.prefersLocalHLSWarmup ?? (libraryStore.playbackEnginePreference != .mpv)
    }
    nonisolated static func shouldWarmVariantBeforeManualSwitch(
        isAudioOnly: Bool,
        prefersLocalHLSWarmup: Bool
    ) -> Bool {
        !isAudioOnly && prefersLocalHLSWarmup
    }
    nonisolated static func resolveManualSwitchShouldResumePlayback(
        initialIntent: Bool,
        currentIntent: Bool,
        usesCurrentIntentOnly: Bool
    ) -> Bool {
        usesCurrentIntentOnly ? currentIntent : (initialIntent || currentIntent)
    }
    func selectPlayVariant(_ variant: PlayVariant, usesCurrentIntentOnly: Bool = false) {
        guard !isPlaybackInvalidatedForNavigation else { return }
        if isMacReferenceRoute {
            selectMacReferenceRendition(variant)
            return
        }
        guard variant.isPlayable else {
            if variant.isAvailabilityPending { resolveAdvertisedPlayVariant(variant) }
            return
        }
        guard selectedPlayVariant?.id != variant.id else { return }
        let initialResumeTime = currentPlaybackResumeTime()
        let initialShouldResumePlayback = currentPlaybackIntent()
        let initialPlaybackRate = stablePlayerViewModel?.playbackRate ?? .x10
        let cid = selectedCID
        let token = beginManualPlayVariantSelection(for: variant)
        if switchPlayVariantInPlaceIfPossible(variant) {
            clearPlayVariantSwitchIfCurrent(token)
            return
        }
        playVariantSwitchToken = token
        isSwitchingPlayQuality = true
        pendingPlayVariantID = variant.id
        let (bvid, page, variantID) = (detail.bvid, selectedPageNumber, variant.id)
        let capturedContextScope = currentPlaybackSourceContextScope()
        let prefersLocalHLSWarmup = currentPrefersLocalHLSWarmup
        playVariantSwitchTask = Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            defer { self.clearPlayVariantSwitchIfCurrent(token) }
            let didWarmVariant: Bool
            if !Self.shouldWarmVariantBeforeManualSwitch(
                isAudioOnly: self.playbackContentMode == .audioOnly,
                prefersLocalHLSWarmup: prefersLocalHLSWarmup)
            {
                didWarmVariant = true
            } else if let cid {
                didWarmVariant = await VideoPreloadCenter.shared.warmVariantAndWaitCached(
                    variant, bvid: bvid, cid: cid, page: page, timeout: Self.qualitySwitchWarmupTimeout)
            } else {
                didWarmVariant = await VideoPreloadCenter.shared.warmVariantAndWait(
                    variant, bvid: bvid, timeout: Self.qualitySwitchWarmupTimeout)
            }
            if !didWarmVariant {
                PlayerMetricsLog.record(
                    .qualitySupplement, metricsID: bvid, title: self.detail.title,
                    message: "manualQuality warmTimeoutContinue q\(variant.quality)")
            }
            guard !Task.isCancelled, !self.isPlaybackInvalidatedForNavigation,
                self.isCurrentPlaybackContext(bvid: bvid, cid: cid, page: page),
                self.currentPlaybackSourceContextScope() == capturedContextScope,
                self.playVariantSwitchToken == token,
                self.pendingPlayVariantID == variantID
            else { return }
            let resumeTime = max(initialResumeTime, self.currentPlaybackResumeTime())
            let shouldResumePlayback = Self.resolveManualSwitchShouldResumePlayback(
                initialIntent: initialShouldResumePlayback,
                currentIntent: self.currentPlaybackIntent(),
                usesCurrentIntentOnly: usesCurrentIntentOnly)
            let playbackRate = self.stablePlayerViewModel?.playbackRate ?? initialPlaybackRate
            self.selectedPlayVariant = variant
            self.playbackFallbackMessage = nil
            self.updateStablePlayerViewModelIfNeeded(
                resumeTimeOverride: resumeTime, shouldResumePlayback: shouldResumePlayback,
                playbackRateOverride: playbackRate, preservesPreviousPlayerUntilFirstFrame: true,
                usesSeamlessPlaybackHandoff: self.playbackContentMode == .audioOnly && shouldResumePlayback)
        }
    }
    /// The existing Mac exact-advertised rendition executor is the only
    /// provider in reference mode. The platform adapter preserves actual
    /// visible media position/intent/rate without a new legacy startup API.
    private func selectMacReferenceRendition(_ variant:PlayVariant) {
        guard let requested=MacRenditionKey(variant),let original=activeMacReferencePlan else{
            transientFeedbackToast=VideoDetailTransientToast(message:"参考后端当前无法切换此清晰度")
            return
        }
        guard requested != MacRenditionKey(original.variant) else{return}
        guard !isSwitchingPlayQuality,let receipt=macReferenceReceipt,receipt.isCurrentScope(),
              let catalog=receipt.catalogIfCurrent,let player=stablePlayerViewModel,
              player.hasPresentedPlayback,!player.isUserSeeking,player.speedBoostModel.phase == .idle,
              let context=player.referencePlaybackContext,context.owns(ownerID:player.referencePlaybackOwnerID),
              let manifest=original.manualManifest,manifest.bvid==detail.bvid,manifest.cid==selectedCID,
              manifest.options(plan:original).contains(requested) else{
            transientFeedbackToast=VideoDetailTransientToast(message:"参考后端当前无法切换此清晰度")
            return
        }
        // Same explicit manual rendition intent as Desktop: no queued
        // automatic history seek may race this native replacement.
        receipt.historyCoordinator.invalidate()
        cancelPlayVariantSwitchTask()
        let token=UUID(),owner=player.referencePlaybackOwnerID
        playVariantSwitchToken=token;isSwitchingPlayQuality=true;pendingPlayVariantID=variant.id
        let current:@MainActor @Sendable ()->Bool = {[weak self,weak player] in
            guard let self,let player,!Task.isCancelled,!self.isPlaybackInvalidatedForNavigation,
                  self.playVariantSwitchToken==token,self.stablePlayerViewModel===player,
                  self.macReferenceReceipt===receipt,self.activeMacReferencePlan?.variant==original.variant,
                  self.activeMacReferencePlan?.videoCandidates==original.videoCandidates,
                  self.activeMacReferencePlan?.audioCandidates==original.audioCandidates,
                  self.detail.bvid==receipt.movie.bvid,self.selectedCID==receipt.cid,
                  player.hasPresentedPlayback,!player.isUserSeeking,player.speedBoostModel.phase == .idle,
                  context.owns(ownerID:owner),receipt.isCurrentScope() else{return false}
            return true
        }
        playVariantSwitchTask=Task(priority:.userInitiated){[weak self,weak player] in
            guard let self,let player else{return}
            defer{self.clearPlayVariantSwitchIfCurrent(token)}
            do{
                // No decoded continuity receipt is synthesized. The native
                // context may expose one in a later actual verified handoff.
                let next=try await catalog.exactManualPlan(movie:receipt.movie,cid:receipt.cid,
                    original:original,requested:requested,retainedAudio:nil,ownerIsCurrent:current)
                try Task.checkCancellation()
                guard current(),receipt.canAdoptRecoveredPlan(next),
                      MacRenditionKey(next.variant)==requested,
                      let nextManifest=next.manualManifest else{throw CatalogError.changedScope}
                let position=self.currentPlaybackResumeTime()
                if receipt.enginePreference == .avPlayer,
                   !player.canPrepareReferenceManualAVPlan(next,position:position) {
                    // The actual old native item remains valid and owned.
                    // An incompatible explicit AV rendition is not authority
                    // to silently downgrade or choose a different engine.
                    throw PlayerEngineError.unsupportedMedia
                }
                let intent=self.currentPlaybackIntent()
                let rate=player.playbackRate
                guard context.adoptManualPlan(next,ownerID:owner) else{throw CatalogError.changedScope}
                if let intent=self.startupTapIntent {
                    StartupTapMeasurementLedger.shared.invalidate(intent,reason:"manualRendition")
                    self.clearStartupDiagnosticsLaunchBinding()
                }
                self.activeMacReferencePlan=next
                self.currentPlayURLData=nextManifest.data
                self.currentPlayURLContextScope=self.currentPlaybackSourceContextScope()
                self.selectedPlayVariant=next.variant
                self.didSelectPlayVariantManually=true
                self.manuallySelectedPlayVariantQuality=next.variant.quality
                self.playbackFallbackMessage=nil
                self.updateStablePlayerViewModelIfNeeded(resumeTimeOverride:position,
                    shouldResumePlayback:intent,playbackRateOverride:rate,preservesPreviousPlayerUntilFirstFrame:true)
                self.scheduleMacReferenceRenditionOptions(next,receipt:receipt)
            }catch{
                guard current() else{return}
                self.transientFeedbackToast=VideoDetailTransientToast(message:error.localizedDescription)
            }
        }
    }
    /// The Mac menu computes options only when needed. The iOS menu's
    /// render snapshot needs a list; prepare that same common result after
    /// the real first frame, never on confirmed-demand critical path.
    func scheduleMacReferenceRenditionOptions(_ plan:MacDeclaredPlaybackPlan,receipt:MobileMacReferencePlaybackReceipt) {
        guard let manifest=plan.manualManifest else{return}
        trackBackgroundTask(Task(priority:.utility){[weak self] in
            guard let self else{return}
            if self.stablePlayerViewModel?.wantsAutoplay==true {
                let release=await self.waitForPlaybackStartupReleaseBounded(acceptsFailure:true,
                    timeoutNanoseconds:MacStartupSidecarGate.deadlineNanoseconds)
                if release == .firstFrame {
                    try? await Task.sleep(nanoseconds:150_000_000)
                }
            }
            guard !Task.isCancelled,!self.isPlaybackInvalidatedForNavigation,
                  self.macReferenceReceipt===receipt,receipt.isCurrentScope(),
                  self.activeMacReferencePlan?.variant==plan.variant else{return}
            let options=manifest.optionVariants(plan:plan).map(\.variant)
            guard self.macReferenceReceipt===receipt,receipt.isCurrentScope(),
                  self.activeMacReferencePlan?.variant==plan.variant else{return}
            self.playVariants=options.isEmpty ? [plan.variant] : options
        })
    }
    private func beginManualPlayVariantSelection(for variant: PlayVariant) -> UUID {
        didSelectPlayVariantManually = true
        manuallySelectedPlayVariantQuality = variant.quality
        failedPlayVariantIDs.removeAll()
        sameRepresentationRouteRetryBudget.resetForExplicitUserChange()
        chainFailedVideoURLMemory.clear()
        noDeclaredCandidatesAttemptOwner.invalidate()
        playbackRecoveryAttemptCount = 0
        playbackRecoveryCoordinator.reset()
        lastBufferingCDNRefreshCount = 0
        cancelPlayVariantSwitchTask()
        return UUID()
    }
    private func resolveAdvertisedPlayVariant(_ variant: PlayVariant) {
        guard let cid = selectedCID else { return }
        cancelPlayVariantSwitchTask()
        let token = UUID()
        playVariantSwitchToken = token
        isSwitchingPlayQuality = true
        pendingPlayVariantID = variant.id
        let (bvid, page, requestedQuality) = (detail.bvid, selectedPageNumber, variant.quality)
        let capturedContextScope = currentPlaybackSourceContextScope()
        playVariantSwitchTask = Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            defer { self.clearPlayVariantSwitchIfCurrent(token) }
            do {
                let requestedData = try await self.fetchPlayURLWithTimeout(
                    timeout: self.playURLFullRecoveryTimeoutNanoseconds
                ) { [self] in
                    try await self.fetchPlayURLForManualQuality(
                        bvid: bvid, cid: cid, page: page, requestedQuality: requestedQuality)
                }
                guard !Task.isCancelled, !self.isPlaybackInvalidatedForNavigation,
                    self.isCurrentPlaybackContext(bvid: bvid, cid: cid, page: page),
                    self.currentPlaybackSourceContextScope() == capturedContextScope,
                    self.playVariantSwitchToken == token, self.pendingPlayVariantID == variant.id
                else { return }
                let mergedData: PlayURLData
                if self.currentPlayURLContextScope == capturedContextScope, let existing = self.currentPlayURLData {
                    mergedData = existing.mergingPlayableStreams(from: requestedData)
                } else {
                    mergedData = requestedData
                }
                let mergedVariants = self.sortedPlayVariants(self.playVariants(from: mergedData))
                guard
                    let resolvedVariant = mergedVariants.first(where: {
                        $0.quality == requestedQuality && $0.isPlayable
                    })
                else {
                    self.playbackFallbackMessage = "该清晰度当前账号或设备不可用"
                    PlayerMetricsLog.record(
                        .qualitySupplement, metricsID: bvid, title: self.detail.title,
                        message: "manualAvailability unavailable q\(requestedQuality)")
                    return
                }
                self.currentPlayURLData = mergedData
                self.currentPlayURLContextScope = capturedContextScope
                self.applyVideoListenAudioVariants(from: mergedData)
                self.playVariants = mergedVariants
                PlayerMetricsLog.record(
                    .qualitySupplement, metricsID: bvid, title: self.detail.title,
                    message: "manualAvailability resolved q\(requestedQuality)")
                self.clearPlayVariantSwitchIfCurrent(token)
                self.selectPlayVariant(resolvedVariant)
            } catch {
                guard !Task.isCancelled, !self.isPlaybackInvalidatedForNavigation,
                    self.isCurrentPlaybackContext(bvid: bvid, cid: cid, page: page),
                    self.playVariantSwitchToken == token
                else { return }
                self.playbackFallbackMessage = "清晰度加载失败，请稍后重试"
                PlayerMetricsLog.record(
                    .qualitySupplement, metricsID: bvid, title: self.detail.title,
                    message: "manualAvailability failed q\(requestedQuality) error=\(error.localizedDescription)")
            }
        }
    }
    func switchPlayVariantInPlaceIfPossible(_ variant: PlayVariant) -> Bool {
        if playbackContentMode == .audioOnly, let playerViewModel = stablePlayerViewModel,
            selectedPlayVariant?.audioURL == variant.audioURL, selectedPlayVariant?.audioStream == variant.audioStream
        {
            selectedPlayVariant = variant
            stablePlayerIdentity = playerIdentity(for: variant)
            playbackFallbackMessage = nil
            observePlaybackErrors(playerViewModel, variant: variant)
            logSelectedPlayVariant(variant, availableVariants: playVariants, source: "audioOnlyQualitySelection")
            return true
        }
        guard let playerViewModel = stablePlayerViewModel, playerViewModel.engineDiagnostics.hlsVideoVariantCount > 1,
            playerViewModel.preferVideoRenditionInCurrentItem(variant)
        else { return false }
        selectedPlayVariant = variant
        stablePlayerIdentity = playerIdentity(for: variant)
        playbackFallbackMessage = nil
        observePlaybackErrors(playerViewModel, variant: variant)
        logSelectedPlayVariant(variant, availableVariants: playVariants, source: "manualInPlaceQuality")
        PlayerMetricsLog.record(
            .qualitySupplement, metricsID: detail.bvid, title: detail.title,
            message: "manualInPlaceQuality q\(variant.quality)")
        return true
    }
    func clearPlayVariantSwitchIfCurrent(_ token: UUID) {
        guard playVariantSwitchToken == token else { return }
        playVariantSwitchTask = nil
        playVariantSwitchToken = nil
        pendingPlayVariantID = nil
        isSwitchingPlayQuality = false
    }
    private func fetchPlayURLForManualQuality(bvid: String, cid: Int, page: Int?, requestedQuality: Int) async throws
        -> PlayURLData
    {
        var lastError: Error?
        if detail.isPGCEpisode {
            do {
                return try await api.fetchPgcPlayURL(
                    bvid: bvid, cid: cid, seasonID: detail.pgcSeasonID, epID: detail.pgcEpisodeID,
                    preferredQuality: requestedQuality)
            } catch {
                guard !Task.isCancelled else { throw error }
                lastError = error
            }
        }
        let canUseWebpage = allowsWebpageFallback(bvid: bvid, cid: cid)
        do {
            return try await api.fetchPlayURL(
                bvid: bvid, cid: cid, page: page, preferredQuality: requestedQuality,
                allowsWebpageFallback: canUseWebpage)
        } catch {
            guard !Task.isCancelled else { throw error }
            lastError = error
        }
        do {
            return try await api.fetchPiliPlusStyleStartupPlayURL(
                bvid: bvid, cid: cid, requestedQuality: requestedQuality)
        } catch {
            guard !Task.isCancelled else { throw error }
            lastError = error
        }
        guard canUseWebpage else { throw lastError ?? BiliAPIError.emptyPlayURL }
        do {
            return try await api.fetchWebPagePlayURL(
                bvid: bvid, cid: cid, page: page, preferredQuality: requestedQuality,
                allowsWebpageFallback: canUseWebpage)
        } catch {
            guard !Task.isCancelled else { throw error }
            throw lastError ?? error
        }
    }
}
