import Foundation
import OSLog
import QuartzCore
import SwiftUI

enum VideoDetailPlayURLLoadMode {
    case normal, playbackRecovery
    var startMessage: String { self == .normal ? "start" : "start recovery" }
    var allowsStartupCache: Bool { self == .normal }
    var allowsNetworkFailureCacheFallback: Bool { self == .normal }
}

private typealias VideoDetailPlayURLFallback = (data: PlayURLData, source: String)

struct VideoDetailPlayURLNotice: View {
    @Environment(\.appThemeTintColor) private var appTintColor
    @ObservedObject var placeholderStore: VideoDetailPlayerPlaceholderRenderStore
    let retry: () -> Void
    var body: some View {
        if placeholderStore.selectedPlayVariant == nil {
            switch placeholderStore.playURLState {
            case .failed(let message):
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                        Text("播放地址加载失败")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                    retryButton(title: "重试加载播放地址", systemImage: "arrow.clockwise")
                }
                .padding(13)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    VideoDetailTheme.secondarySurface,
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            case .idle where placeholderStore.isDetailLoaded:
                retryButton(title: "加载播放地址", systemImage: "play.rectangle")
            default: EmptyView()
            }
        } else if placeholderStore.selectedPlayVariant?.isPlayable == false {
            Label("当前清晰度档位暂不可播放", systemImage: "lock.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    VideoDetailTheme.secondarySurface,
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }
    private func retryButton(title: String, systemImage: String) -> some View {
        Button(action: retry) {
            Label(title, systemImage: systemImage)
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 32)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .tint(appTintColor)
        .frame(minHeight: 44)
    }
}

extension VideoDetailViewModel {
    private static var coldStartPackageWarmupPlayerCreationWait: TimeInterval { 0.08 }
    private static var cachedPlayURLStartupPackageWarmupPlayerCreationWait: TimeInterval { 0.16 }
    private static var historyResumeWarmupPlayerCreationWait: TimeInterval {
        ResourceLoadingExperiment.resumeWarmupWait(
            normalBudget: PlaybackEnvironment.current.shouldPreferConservativePlayback ? 0.18 : 0.12)
    }
    var effectiveStartupPlayURLLoadTimeoutNanoseconds: UInt64 {
        PlaybackEnvironment.current.shouldPreferConservativePlayback ? 8_000_000_000 : 6_500_000_000
    }
    var playURLRecoveryTimeoutNanoseconds: UInt64 {
        PlaybackEnvironment.current.shouldPreferConservativePlayback ? 8_000_000_000 : 6_500_000_000
    }
    var playURLFullRecoveryTimeoutNanoseconds: UInt64 {
        PlaybackEnvironment.current.shouldPreferConservativePlayback ? 10_000_000_000 : 8_500_000_000
    }
    func retryPlayURL() async {
        guard !isPlaybackTerminatedForNavigation else { return }
        isPlaybackInvalidatedForNavigation = false
        noDeclaredCandidatesAttemptOwner.resetForExplicitUserRetry()
        await loadPlayURL()
    }
    func loadPlayURLIfNeeded() async {
        guard !isPlaybackTerminatedForNavigation, !isPlaybackInvalidatedForNavigation, selectedPlayVariant == nil,
            !playURLState.isLoading
        else { return }
        await loadPlayURL()
    }
    func schedulePlayURLLoadIfNeeded() {
        guard !isPlaybackInvalidatedForNavigation, selectedPlayVariant == nil, !playURLState.isLoading else { return }
        trackBackgroundTask(Task(priority: .userInitiated) { [weak self] in await self?.loadPlayURLIfNeeded() })
    }
    @MainActor private static let startupHistoryGateElapsedMap =
        NSMapTable<VideoDetailViewModel, NSNumber>.weakToStrongObjects()
    @MainActor static func recordStartupHistoryGateElapsed(_ milliseconds: Int, for viewModel: VideoDetailViewModel) {
        startupHistoryGateElapsedMap.setObject(NSNumber(value: milliseconds), forKey: viewModel)
    }
    @MainActor static func takeStartupHistoryGateElapsed(for viewModel: VideoDetailViewModel) -> Int? {
        guard let value = startupHistoryGateElapsedMap.object(forKey: viewModel)?.intValue else { return nil }
        startupHistoryGateElapsedMap.removeObject(forKey: viewModel)
        return value
    }
    @MainActor static func clearStartupHistoryGateElapsed(for viewModel: VideoDetailViewModel) {
        startupHistoryGateElapsedMap.removeObject(forKey: viewModel)
    }
    func isPlayablePlayURLData(_ data: PlayURLData) -> Bool { playVariants(from: data).contains(where: \.isPlayable) }
    func diagnosticToken(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "-" : String(trimmed.map { $0.isWhitespace || $0 == "|" ? "_" : $0 })
    }
    func loadPlayURL(mode: VideoDetailPlayURLLoadMode = .normal, skipsHistoryRedirect: Bool = false) async {
        #if DEBUG
            let relatedClickContext = PlayerMetricsLog.takeRelatedCandidateClickContext(
                bvid: detail.bvid, cid: selectedCID)
            let startupTraceID = relatedClickContext?.traceID ?? String(UUID().uuidString.prefix(8)).lowercased()
        #else
            let startupTraceID = ""
            let relatedClickContext: PlayerMetricsLog.RelatedCandidateClickContext? = nil
        #endif
        await loadPlayURL(
            mode: mode, startupTraceID: startupTraceID, relatedClickContext: relatedClickContext,
            skipsHistoryRedirect: skipsHistoryRedirect)
    }
    private func loadPlayURL(
        mode: VideoDetailPlayURLLoadMode, startupTraceID: String,
        relatedClickContext: PlayerMetricsLog.RelatedCandidateClickContext? = nil,
        skipsHistoryRedirect: Bool = false
    ) async {
        guard !isPlaybackInvalidatedForNavigation else { return }
        let traceSuffix = startupTraceID.isEmpty ? "" : " traceID=\(startupTraceID)"
        let signpostState = PlayerMetricsLog.beginSignpostedInterval(
            "VideoDetailPlayURL", message: "bvid=\(detail.bvid) cid=\(selectedCID ?? 0) mode=\(mode)\(traceSuffix)")
        var signpostMessage = "bvid=\(detail.bvid) loading\(traceSuffix)"
        defer { PlayerMetricsLog.endSignpostedInterval("VideoDetailPlayURL", signpostState, message: signpostMessage) }
        playURLState = .loading
        let now = CACurrentMediaTime()
        if !skipsHistoryRedirect && (playURLLoadStartTime != nil || playbackStartupRelease == .firstFrame) {
            detailLoadStartTime = now
            detailLoadElapsedMilliseconds = nil
        }
        playURLLoadStartTime = now
        playURLElapsedMilliseconds = nil
        Self.clearStartupHistoryGateElapsed(for: self)
        lastPlayURLSource = nil
        #if DEBUG
            PlayerMetricsLog.beginStartupTrace(metricsID: detail.bvid, traceID: startupTraceID)
            PlayerMetricsLog.recordStartupTraceEvent(
                metricsID: detail.bvid, event: "playURLStart",
                fields: ["cid": String(selectedCID ?? 0), "mode": mode.startMessage])
            let startMessage = "\(mode.startMessage) traceID=\(startupTraceID)"
        #else
            let startMessage = mode.startMessage
        #endif
        if mode == .playbackRecovery { cancelStartupPlayURLTask() }
        PlayerMetricsLog.record(.playURLStart, metricsID: detail.bvid, title: detail.title, message: startMessage)
        guard let cid = selectedCID else {
            resetPlayURLStateForFailure("没有找到视频 CID，无法请求播放地址")
            signpostMessage = "bvid=\(detail.bvid) missing cid"
            return
        }
        if !didSelectPlayVariantManually,
           let offlineEntry = OfflineVideoCacheStore.shared.completedEntry(bvid: detail.bvid, cid: cid),
           let offlineVariant = OfflineVideoCacheStore.shared.resolveOfflinePlayVariant(for: offlineEntry)
        {
            currentPlayURLData = nil
            currentPlayURLContextScope = nil
            clearVideoListenAudioVariants()
            playVariants = [offlineVariant]
            selectedPlayVariant = offlineVariant
            lastPlayURLSource = "offline"
            playURLElapsedMilliseconds = elapsedMilliseconds(since: playURLLoadStartTime) ?? 0
            failedPlayVariantIDs.removeAll()
            let resumeTime = consumePendingPlaybackHistoryResumeTime(for: cid)
                ?? (offlineEntry.lastPlaybackPosition > 0.25 ? offlineEntry.lastPlaybackPosition : nil)
            applyPlayerForLoadedPlayURL(resumeTime: resumeTime)
            playURLState = .loaded
            PlayerMetricsLog.record(
                .playURLLoaded, metricsID: detail.bvid, title: detail.title,
                message: "source=offline q=\(offlineVariant.quality)")
            signpostMessage = "bvid=\(detail.bvid) offline"
            return
        }
        let pageNumber = selectedPageNumber
        #if DEBUG
            var relatedPrefetchState: String?
            if let relatedClickContext {
                relatedPrefetchState = await VideoPreloadCenter.shared.relatedRowPlayURLPrefetchStateAtClick(
                    bvid: detail.bvid, cid: cid, page: pageNumber, preferredQuality: adaptiveStartupPreferredQuality,
                    relatedTraceID: relatedClickContext.traceID, clickAt: relatedClickContext.clickedAt,
                    stateBeforePreload: relatedClickContext.state, relatedPreloadSource: relatedClickContext.source)
                PlayerMetricsLog.record(
                    .startupScheduler, metricsID: detail.bvid, title: detail.title,
                    message:
                        "relatedPrefetchAtClick \(relatedPrefetchState ?? "unknown") funnel=\(PlayerMetricsLog.relatedPrefetchFunnelSummary())"
                )
            }
            PlayerMetricsLog.recordStartupTraceEvent(
                metricsID: detail.bvid, event: "foregroundLookup",
                fields: [
                    "candidate": "\(detail.bvid):\(cid)",
                    "candidateTraceSource": relatedClickContext?.source ?? "other",
                    "candidateRequestedQuality": String(relatedClickContext?.requestedQuality ?? 0),
                    "candidateRequestedCodecPolicy": relatedClickContext?.requestedCodec ?? "unknown",
                    "prefetchStateAtClick": relatedPrefetchState.flatMap { Self.traceField("stateAtClick", in: $0) }
                        ?? "unknown",
                ])
        #endif
        var deferredPlayableFallback: VideoDetailPlayURLFallback?
        let preferredQuality = adaptiveStartupPreferredQuality
        let targetPreferredQuality = targetPlaybackPreferredQuality
        let cdnPreference = libraryStore.effectivePlaybackCDNPreference
        let preloadScopeToken = await VideoPreloadCenter.shared.currentScopeToken(
            accountScope: playbackAccountScope, cdnPreference: cdnPreference)
        do {
            trackBackgroundTask(
                Task(priority: .utility) {
                    await VideoPreloadCenter.shared.updatePlaybackPreferences(
                        preferredQuality: preferredQuality, targetPreferredQuality: targetPreferredQuality,
                        cdnPreference: cdnPreference)
                })
            if let cachedMessage = await resolveCachedPlayURLForStartup(
                cid: cid, page: pageNumber, mode: mode, scopeToken: preloadScopeToken,
                deferredFallback: &deferredPlayableFallback)
            {
                signpostMessage = cachedMessage
                return
            }
            #if DEBUG
                let state =
                    relatedPrefetchState.flatMap {
                        RelatedPrefetchClickState(rawValue: Self.traceField("stateAtClick", in: $0) ?? "")
                    } ?? .unknown
                let reason = relatedPrefetchState.flatMap { Self.traceField("missReason", in: $0) }
                PlayerMetricsLog.recordStartupTraceEvent(
                    metricsID: detail.bvid, event: "foregroundMiss",
                    fields: [
                        "consumeResult": RelatedPrefetchDiagnostics.consumeResult(
                            cacheSource: nil, stateAtClick: state, missReason: reason
                        ).rawValue, "missReason": reason ?? "unknown",
                        "candidateTraceSource": relatedClickContext?.source ?? "other",
                    ])
            #endif
            let resolved = try await startupPlayURLForDefaultQualityWithOwnerScope(
                bvid: detail.bvid, cid: cid, page: pageNumber)
            let data = resolved.data
            guard isPlayablePlayURLData(data) else {
                if isMPVAutoDeclaredMode, !isCodecFilteredOutInMPVAutoMode(data) {
                    signpostMessage = await handleMPVNoDeclaredCandidatesDuringLoad(
                        cid: cid, page: pageNumber, mode: mode, startupTraceID: startupTraceID,
                        relatedClickContext: relatedClickContext, skipsHistoryRedirect: skipsHistoryRedirect)
                    return
                }
                throw BiliAPIError.emptyPlayURL
            }
            playURLElapsedMilliseconds = elapsedMilliseconds(since: playURLLoadStartTime)
            let historyGateStart = CACurrentMediaTime()
            let redirected = await prepareHistoryResumeBeforeApplyingPlayURL(
                data, cid: cid, allowsCIDRedirect: !skipsHistoryRedirect)
            let historyGateElapsedMs = max(0, Int(((CACurrentMediaTime() - historyGateStart) * 1_000).rounded()))
            if redirected {
                signpostMessage = "bvid=\(detail.bvid) history cid"
                await loadPlayURL(
                    mode: mode, startupTraceID: startupTraceID, relatedClickContext: relatedClickContext,
                    skipsHistoryRedirect: true)
                return
            }
            if historyGateElapsedMs > 0 {
                Self.recordStartupHistoryGateElapsed(historyGateElapsedMs, for: self)
            }
            signpostMessage = await applyNetworkPlayURLData(
                data, cid: cid, page: pageNumber, capturedContextScope: resolved.ownerScope,
                scopeToken: preloadScopeToken)
        } catch {
            signpostMessage = await handlePlayURLLoadingError(
                error, cid: cid, page: pageNumber, mode: mode, scopeToken: preloadScopeToken,
                deferredPlayableFallback: deferredPlayableFallback)
        }
    }
    #if DEBUG
        private static func traceField(_ key: String, in summary: String) -> String? {
            summary.split(separator: " ").first { $0.hasPrefix("\(key)=") }.map { String($0.dropFirst(key.count + 1)) }
        }
    #endif
    private func resolveCachedPlayURLForStartup(
        cid: Int, page: Int?, mode: VideoDetailPlayURLLoadMode, scopeToken: VideoPreloadCenter.ScopeToken,
        deferredFallback: inout VideoDetailPlayURLFallback?
    ) async -> String? {
        guard playbackOptions.usesStartupCaches, mode.allowsStartupCache else { return nil }
        let bvid = detail.bvid
        let quality = adaptiveStartupPreferredQuality
        let lookup = await VideoPreloadCenter.shared.startupPlayURLCacheLookup(
            for: bvid, cid: cid, page: page, preferredQuality: quality,
            maximumPendingWait: PlaybackEnvironment.current.preferredPlayURLStartupGrace,
            scopeToken: scopeToken)
        startupTapCacheDisposition=lookup.pendingOrCached == nil ? "miss" : (
            startupTapIntent.map { StartupTapWarmProvenance.disposition(lookup.warmProvenance,tapAt:$0.at) } ?? "unknown")
        if let pendingData = lookup.pendingOrCached,
            let msg = await resolveStartupCachedPlayURLCandidate(
                pendingData, cid: cid, page: page, mode: mode, cacheKind: "PendingCache",
                fallbackSource: "pendingCacheFallbackAfterNetworkFailure", loadedSource: "pendingCache",
                loadedSignpost: "bvid=\(bvid) pending cache", deferredFallback: &deferredFallback)
        {
            return msg
        }
        startupTapCacheDisposition="cacheOther"
        if let playableData = lookup.playable,
            let msg = await resolveStartupCachedPlayURLCandidate(
                playableData, cid: cid, page: page, mode: mode, cacheKind: "PlayableCache",
                fallbackSource: "playableCacheFallbackAfterNetworkFailure", loadedSource: "playableCache",
                loadedSignpost: "bvid=\(bvid) playable cache", deferredFallback: &deferredFallback)
        {
            return msg
        }
        startupTapCacheDisposition="cacheOther"
        if let storedData = lookup.stored,
            let msg = await resolveStartupCachedPlayURLCandidate(
                storedData, cid: cid, page: page, mode: mode, cacheKind: "Cache",
                fallbackSource: "cacheFallbackAfterNetworkFailure", loadedSource: "cache",
                loadedSignpost: "bvid=\(bvid) cached", deferredFallback: &deferredFallback)
        {
            return msg
        }
        startupTapCacheDisposition="miss"
        return nil
    }
    private func resolveStartupCachedPlayURLCandidate(
        _ data: PlayURLData, cid: Int, page: Int?, mode: VideoDetailPlayURLLoadMode, cacheKind: String,
        fallbackSource: String, loadedSource: String, loadedSignpost: String,
        deferredFallback: inout VideoDetailPlayURLFallback?
    ) async -> String? {
        guard !isPlaybackInvalidatedForNavigation else { return "bvid=\(detail.bvid) invalidated" }
        let needsStartupRefetch = shouldRefetchForStartupQuality(data)
        if needsStartupRefetch || !hasRequestedPlayableVariant(in: playVariants(from: data)) {
            if mode.allowsNetworkFailureCacheFallback, isPlayablePlayURLData(data),
                (deferredFallback?.data.highestPlayableQuality ?? -1) < data.highestPlayableQuality
            {
                deferredFallback = (data, fallbackSource)
            }
            let bypassKind = needsStartupRefetch ? cacheKind : "\(cacheKind)TargetMiss"
            PlayerMetricsLog.logger.info(
                "playURL\(bypassKind)Bypass bvid=\(self.detail.bvid, privacy: .public) startupPreferred=\(self.adaptiveStartupPreferredQuality ?? 0, privacy: .public) targetPreferred=\(self.targetPlaybackPreferredQuality ?? 0, privacy: .public) cachedQualities=\(Self.qualitySummary(data.playVariants), privacy: .public)"
            )
            return nil
        }
        if isCurrentPlaybackContext(bvid: detail.bvid, cid: cid, page: page) {
            PlayerMetricsLog.record(
                .playURLLoaded, metricsID: detail.bvid, title: detail.title,
                message: playURLLoadedMessage(source: loadedSource, data: data))
            await applyPlayURLData(data, cid: cid, page: page, source: loadedSource)
        }
        #if DEBUG
            let variantCount = String(data.playVariants.filter(\.isPlayable).count)
            let reqQ = String(adaptiveStartupPreferredQuality ?? 0)
            PlayerMetricsLog.recordStartupTraceEvent(
                metricsID: detail.bvid,
                event: loadedSource == "pendingCache" ? "foregroundJoinedPending" : "foregroundCacheHit",
                fields: [
                    "consumeResult": RelatedPrefetchDiagnostics.consumeResult(
                        cacheSource: loadedSource, stateAtClick: .unknown, missReason: nil
                    ).rawValue, "source": loadedSource, "q": reqQ, "variantCount": variantCount,
                ])
            PlayerMetricsLog.recordStartupTraceEvent(
                metricsID: detail.bvid, event: "playURLResolved",
                fields: ["source": loadedSource, "variantCount": variantCount, "requestedQuality": reqQ])
        #endif
        if let trace = await VideoPreloadCenter.shared.takeRelatedEarlyPlayURLPrefetchTrace(for: detail.bvid) {
            PlayerMetricsLog.record(
                .startupScheduler, metricsID: detail.bvid, title: detail.title,
                message: RelatedPlaybackEarlyPlayURLPrefetchPolicy.diagnosticMessage(
                    event: "consumed", targetBVID: detail.bvid, disposition: trace.disposition,
                    leadMilliseconds: trace.leadMilliseconds()))
        }
        return loadedSignpost
    }
    private func applyNetworkPlayURLData(
        _ data: PlayURLData, cid: Int, page: Int?, capturedContextScope: PlaybackSourceContextScope? = nil,
        scopeToken: VideoPreloadCenter.ScopeToken
    ) async -> String {
        let bvid = detail.bvid
        guard !Task.isCancelled else { return "bvid=\(bvid) cancelled" }
        guard isCurrentPlaybackContext(bvid: bvid, cid: cid, page: page) else { return "bvid=\(bvid) invalidated" }
        let preferredQuality = adaptiveStartupPreferredQuality
        let targetPreferredQuality = targetPlaybackPreferredQuality
        let cdnPreference = libraryStore.effectivePlaybackCDNPreference
        trackBackgroundTask(
            Task(priority: .utility) {
                await VideoPreloadCenter.shared.store(
                    data, bvid: bvid, cid: cid, page: page, preferredQuality: preferredQuality,
                    targetPreferredQuality: targetPreferredQuality,
                    cdnPreference: cdnPreference, warmsMedia: false, mediaWarmupDelay: 0,
                    scopeToken: scopeToken)
            })
        PlayerMetricsLog.record(
            .playURLLoaded, metricsID: bvid, title: detail.title,
            message: playURLLoadedMessage(source: "network", data: data))
        #if DEBUG
            PlayerMetricsLog.recordStartupTraceEvent(
                metricsID: bvid, event: "playURLResolved",
                fields: [
                    "source": "network", "variantCount": String(data.playVariants.filter(\.isPlayable).count),
                    "q": String(adaptiveStartupPreferredQuality ?? 0),
                ])
        #endif
        await applyPlayURLData(
            data, cid: cid, page: page, source: "network", skipsHistoryResumeCheck: true,
            capturedContextScope: capturedContextScope)
        return "bvid=\(bvid) network"
    }
    func applyPlayURLData(
        _ data: PlayURLData, cid: Int?, page: Int?, source: String = "unknown", skipsHistoryResumeCheck: Bool = false,
        capturedContextScope: PlaybackSourceContextScope? = nil
    ) async {
        let bvid = detail.bvid
        guard isCurrentPlaybackContext(bvid: bvid, cid: cid, page: page) else { return }
        let cachedPlayURLElapsed = elapsedMilliseconds(since: playURLLoadStartTime)
        let applyStageStart = CACurrentMediaTime()
        if !skipsHistoryResumeCheck, let cid {
            playURLElapsedMilliseconds = cachedPlayURLElapsed
            let redirected = await prepareHistoryResumeBeforeApplyingPlayURL(data, cid: cid)
            let historyGateElapsedMs = max(0, Int(((CACurrentMediaTime() - applyStageStart) * 1_000).rounded()))
            if redirected {
                await loadPlayURL()
                return
            }
            if historyGateElapsedMs > 0 {
                Self.recordStartupHistoryGateElapsed(historyGateElapsedMs, for: self)
            }
        }
        guard isCurrentRecoveryLoad else { return }
        let afterHistoryGate = CACurrentMediaTime()
        currentPlayURLData = data
        currentPlayURLContextScope = capturedContextScope
        applyVideoListenAudioVariants(from: data)
        let variants = sortedPlayVariants(playVariants(from: data))
        lastPlayURLSource = source
        if source == "network" { startupTapCacheDisposition="miss" }
        else if source != "pendingCache" && source != "playableCache" && source != "cache" {
            startupTapCacheDisposition="unknown"
        }
        if playURLElapsedMilliseconds == nil {
            playURLElapsedMilliseconds = cachedPlayURLElapsed ?? elapsedMilliseconds(since: playURLLoadStartTime)
        }
        failedPlayVariantIDs.removeAll()
        guard !variants.isEmpty else {
            currentPlayURLData = nil
            currentPlayURLContextScope = nil
            clearVideoListenAudioVariants()
            playVariants = []
            selectedPlayVariant = nil
            if isMPVAutoDeclaredMode, !isCodecFilteredOutInMPVAutoMode(data) {
                let message = MPVNoDeclaredCandidatesError.exhausted.localizedDescription
                playURLState = .failed(message)
                playbackFallbackMessage = message
            } else {
                playURLState = .failed(codecUnavailableMessage())
            }
            return
        }
        let selectedVariant = preferredDefaultVariant(in: variants)
        playVariants = variants
        selectedPlayVariant = selectedVariant
        PlaybackCDNProbeCoordinator.shared.bindPlaybackSource(self)
        logSelectedPlayVariant(selectedVariant, availableVariants: variants, source: source)
        #if DEBUG
            PlayerMetricsLog.record(
                .startupScheduler, metricsID: detail.bvid, title: detail.title,
                message: [
                    "qualitySelection", "source=\(source)", "requestedQ=\(adaptiveStartupPreferredQuality ?? 0)",
                    "targetQ=\(targetPlaybackPreferredQuality ?? 0)", "finalQ=\(selectedVariant?.quality ?? 0)",
                    "codec=\(selectedVariant?.codec ?? "-")",
                ].joined(separator: " "))
            PlayerMetricsLog.recordStartupTraceEvent(
                metricsID: detail.bvid, event: "playbackQualitySelected",
                fields: [
                    "requestedQuality": String(adaptiveStartupPreferredQuality ?? 0),
                    "targetQuality": String(targetPlaybackPreferredQuality ?? 0),
                    "playbackFinalQuality": String(selectedVariant?.quality ?? 0),
                    "playbackFinalCodec": selectedVariant?.codec ?? "unknown",
                ])
        #endif
        let afterVariantSelection = CACurrentMediaTime()
        PlayerMetricsLog.record(
            .manifestStage, metricsID: bvid,
            message:
                "urlPlayerApply historyGate=\(Int((afterHistoryGate - applyStageStart) * 1000))ms variants=\(Int((afterVariantSelection - afterHistoryGate) * 1000))ms source=\(source)"
        )
        guard isCurrentPlaybackContext(bvid: bvid, cid: cid, page: page), !isPlaybackInvalidatedForNavigation else {
            return
        }
        let postStageStart = CACurrentMediaTime()
        let resumeTime = consumePendingPlaybackHistoryResumeTime(for: cid)
        let prefersLocalHLSWarmup = currentPrefersLocalHLSWarmup
        if prefersLocalHLSWarmup {
            await scheduleSelectedStartupPackageWarmupBeforeFirstFrame(
                selectedVariant, targetVariant: selectedVariant, cid: cid, page: page)
        }
        let afterEarlyWarmup = CACurrentMediaTime()
        if prefersLocalHLSWarmup {
            scheduleSelectedStartupPackageWarmupAfterFirstFrame(selectedVariant, cid: cid, page: page)
            await waitForStartupPackageWarmupBeforePlayerCreationIfNeeded(
                selectedVariant, targetVariant: selectedVariant, cid: cid, page: page)
        }
        let afterPrebuildWait = CACurrentMediaTime()
        if prefersLocalHLSWarmup {
            scheduleHistoryResumeWarmupInBackgroundIfNeeded(
                selectedVariant, cid: cid, page: page, resumeTime: resumeTime)
        }
        guard isCurrentRecoveryLoad else { return }
        applyPlayerForLoadedPlayURL(resumeTime: resumeTime)
        let afterPlayerCreate = CACurrentMediaTime()
        PlayerMetricsLog.record(
            .manifestStage, metricsID: detail.bvid,
            message:
                "urlPlayerCreate earlyWarm=\(Int((afterEarlyWarmup - postStageStart) * 1000))ms prebuild=\(Int((afterPrebuildWait - afterEarlyWarmup) * 1000))ms create=\(Int((afterPlayerCreate - afterPrebuildWait) * 1000))ms wall=\(Int((afterPlayerCreate - postStageStart) * 1000))ms hlsWarm=\(prefersLocalHLSWarmup ? "on" : "skip")"
        )
        playURLState = .loaded
        if prefersLocalHLSWarmup {
            warmSelectedVariantAfterFirstFrameIfNeeded(selectedVariant, cid: cid, page: page)
        }
        scheduleAutomaticCDNRecommendationAfterFirstFrameIfNeeded(variant: selectedVariant, cid: cid, page: page)
        rankPlaybackCDNCandidatesAfterFirstFrameIfNeeded(selectedVariant, cid: cid)
        if prefersLocalHLSWarmup {
            scheduleHLSRenditionPrebuildAfterFirstFrameIfNeeded(
                startupVariant: selectedVariant, targetVariant: selectedVariant, cid: cid, page: page)
        }
    }
    private func scheduleSelectedStartupPackageWarmupBeforeFirstFrame(
        _ variant: PlayVariant?, targetVariant: PlayVariant?, cid: Int?, page: Int?
    ) async {
        guard currentPrefersLocalHLSWarmup, !isPlaybackInvalidatedForNavigation, let cid, let variant,
            variant.isPlayable, !variant.isProgressiveFastStart
        else { return }
        let bvid = detail.bvid
        let variantID = variant.id
        let result = await VideoPreloadCenter.shared.prebuildStartupPackageAndWait(
            variant: variant, targetVariant: targetVariant, bvid: bvid, cid: cid, page: page,
            durationHint: detail.duration.map(TimeInterval.init),
            cdnPreference: libraryStore.effectivePlaybackCDNPreference, timeout: 0)
        if let trace = await VideoPreloadCenter.shared.takeRelatedStartupPackageWarmupTrace(for: bvid) {
            PlayerMetricsLog.record(
                .manifestStage, metricsID: bvid, title: detail.title,
                message: RelatedPlaybackStartupPackageWarmupPolicy.diagnosticMessage(
                    event: "consumed", targetBVID: bvid, result: trace.disposition.rawValue,
                    packageState: result.rawValue, leadMilliseconds: trace.leadMilliseconds()))
        }
        guard !Task.isCancelled, !isPlaybackInvalidatedForNavigation, detail.bvid == bvid, selectedCID == cid,
            selectedPlayVariant?.id == variantID
        else { return }
        PlayerMetricsLog.record(
            .manifestStage, metricsID: bvid, title: detail.title,
            message: "startupWarmEarly=\(result.rawValue) q\(variant.quality)")
    }
    private func scheduleSelectedStartupPackageWarmupAfterFirstFrame(_ variant: PlayVariant?, cid: Int?, page: Int?) {
        guard currentPrefersLocalHLSWarmup, !isPlaybackInvalidatedForNavigation, let cid, let variant,
            variant.isPlayable, !variant.isProgressiveFastStart
        else { return }
        let bvid = detail.bvid
        let variantID = variant.id
        trackBackgroundTask(
            Task(priority: .utility) { [weak self, variant] in
                guard let self, await self.waitForFirstFrameOrFailure(), !Task.isCancelled,
                    !self.isPlaybackInvalidatedForNavigation, self.detail.bvid == bvid, self.selectedCID == cid,
                    self.selectedPlayVariant?.id == variantID
                else { return }
                await VideoPreloadCenter.shared.warmVariant(variant, bvid: bvid, cid: cid, page: page, delay: 0.2)
            })
    }
    private func scheduleHistoryResumeWarmupInBackgroundIfNeeded(
        _ selectedVariant: PlayVariant?, cid: Int?, page: Int?, resumeTime: TimeInterval?
    ) {
        guard currentPrefersLocalHLSWarmup, stablePlayerViewModel == nil, !isPlaybackInvalidatedForNavigation,
            let cid, let selectedVariant, selectedVariant.isPlayable, !selectedVariant.isProgressiveFastStart,
            let resumeTime, resumeTime > 0.25
        else { return }
        let bvid = detail.bvid
        let selectedVariantID = selectedVariant.id
        let startedAt = CACurrentMediaTime()
        let budget = Self.historyResumeWarmupPlayerCreationWait
        Task { @MainActor [weak self, selectedVariant] in
            let didWarm = await VideoPreloadCenter.shared.warmVariantAroundSeek(
                selectedVariant, bvid: bvid, cid: cid, page: page, playbackTime: resumeTime, timeout: budget)
            guard let self, !self.isPlaybackInvalidatedForNavigation, self.detail.bvid == bvid, self.selectedCID == cid,
                self.selectedPlayVariant?.id == selectedVariantID
            else { return }
            let elapsedMs = Int(PlayerMetricsLog.elapsedMilliseconds(since: startedAt).rounded())
            let budgetMs = Int((budget * 1000).rounded())
            PlayerMetricsLog.record(
                .manifestStage, metricsID: bvid, title: self.detail.title,
                message:
                    "historyResumeWarm=\(didWarm ? "hit" : "timeout") mode=background target=\(String(format: "%.2fs", resumeTime)) \(elapsedMs)ms budget=\(budgetMs)ms q\(selectedVariant.quality)"
            )
            guard ResourceLoadingExperiment.isFeatureEnabled(.resumePacketWarmup) else { return }
            ResourceLoadingDiagnostics.shared.record(
                didWarm ? .resumeWarmupHit : .resumeWarmupTimeout, durationMilliseconds: elapsedMs,
                details: ["budget": "\(budgetMs)ms", "quality": "q\(selectedVariant.quality)"])
        }
    }
    private func waitForStartupPackageWarmupBeforePlayerCreationIfNeeded(
        _ selectedVariant: PlayVariant?, targetVariant: PlayVariant?, cid: Int?, page: Int?
    ) async {
        guard currentPrefersLocalHLSWarmup, stablePlayerViewModel == nil, !isPlaybackInvalidatedForNavigation,
            let cid, let selectedVariant, selectedVariant.isPlayable
        else { return }
        let bvid = detail.bvid
        let selectedVariantID = selectedVariant.id
        let startedAt = CACurrentMediaTime()
        let normalBudget =
            lastPlayURLSource?.localizedCaseInsensitiveContains("cache") == true
            ? Self.cachedPlayURLStartupPackageWarmupPlayerCreationWait : Self.coldStartPackageWarmupPlayerCreationWait
        let timeout = AVPlayerStartupPathOptimizationExperiment.playerCreationWarmupWait(normalBudget: normalBudget)
        let result = await VideoPreloadCenter.shared.prebuildStartupPackageAndWait(
            variant: selectedVariant, targetVariant: targetVariant, bvid: bvid, cid: cid, page: page,
            durationHint: detail.duration.map(TimeInterval.init),
            cdnPreference: libraryStore.effectivePlaybackCDNPreference, timeout: timeout)
        let elapsedMs = Int(PlayerMetricsLog.elapsedMilliseconds(since: startedAt).rounded())
        guard !isPlaybackInvalidatedForNavigation, detail.bvid == bvid, selectedCID == cid,
            selectedPlayVariant?.id == selectedVariantID
        else { return }
        let codec = selectedVariant.codec?.replacingOccurrences(of: " ", with: "_") ?? "-"
        PlayerMetricsLog.record(
            .manifestStage, metricsID: bvid,
            message:
                "startupWarmWait=\(result.rawValue) mode=immediateCreate \(elapsedMs)ms budget=\(Int((timeout * 1000).rounded()))ms codec=\(codec)"
        )
    }
    static func playbackProbeURLs(for variant: PlayVariant?) -> [URL] {
        guard let variant else { return [] }
        var urls = [variant.videoURL, variant.audioURL].compactMap { $0 }
        for stream in [variant.videoStream, variant.audioStream].compactMap({ $0 }) {
            if let base = URL(string: stream.baseURL) { urls.append(base) }
            urls += stream.backupPlayURLs
        }
        var seen = Set<String>()
        return urls.filter { seen.insert($0.absoluteString).inserted }
    }
    private func scheduleAutomaticCDNRecommendationAfterFirstFrameIfNeeded(variant: PlayVariant?, cid: Int?, page: Int?)
    {
        guard libraryStore.playbackCDNPreference == .automatic, let cid, let variant,
            !isPlaybackInvalidatedForNavigation
        else { return }
        guard let scope = currentPlayURLContextScope, scope == currentPlaybackSourceContextScope() else { return }
        let generation = startupPlayURLGeneration
        let quality = variant.quality
        let bvid = detail.bvid
        trackBackgroundTask(
            Task(priority: .utility) { [weak self] in
                guard let self, await self.waitForFirstFrameOrFailure(), !Task.isCancelled,
                    !self.isPlaybackInvalidatedForNavigation, self.detail.bvid == bvid, self.selectedCID == cid,
                    self.selectedPageNumber == page, self.libraryStore.playbackCDNPreference == .automatic,
                    self.startupPlayURLGeneration == generation, self.selectedPlayVariant?.quality == quality,
                    self.currentPlayURLContextScope == scope, self.currentPlaybackSourceContextScope() == scope
                else { return }
                PlayerMetricsLog.signpostEvent(
                    "VideoDetailCDNRecommendation", message: "postFirstFrame bvid=\(bvid) cid=\(cid)")
                PlaybackCDNProbeCoordinator.shared.refreshAfterSuccessfulPlaybackIfNeeded(
                    libraryStore: self.libraryStore, owner: self)
            })
    }
    private func playURLLoadedMessage(source: String, data: PlayURLData, note: String? = nil, error: Error? = nil)
        -> String
    {
        let playable = playVariants(from: data).filter(\.isPlayable)
        var parts = [
            "source=\(diagnosticToken(source))", "variants=\(playable.count)",
            "qualities=\(Self.qualitySummary(playable))",
            "cdn=\(diagnosticToken(libraryStore.effectivePlaybackCDNPreference.rawValue))",
            "forceHardware=\(libraryStore.forceHardwareDecodeEnabled ? "true" : "false")",
        ]
        if let note, !note.isEmpty { parts.append("note=\(diagnosticToken(note))") }
        if let error { parts.append("error=\(diagnosticToken(error.localizedDescription))") }
        return parts.joined(separator: " ")
    }
    func codecUnavailableMessage() -> String {
        if libraryStore.forceHardwareDecodeEnabled { return "当前视频没有可播放的硬解或单流播放地址，可切换编码后重试。" }
        return libraryStore.videoCodecPreference.forcedUnavailableMessage ?? "当前视频没有可硬解的播放地址，可稍后重试或调整播放设置。"
    }
    private func resetPlayURLStateForFailure(_ message: String) {
        pendingVideoListenPlaybackIntent = nil
        currentPlayURLData = nil
        currentPlayURLContextScope = nil
        clearVideoListenAudioVariants()
        playVariants = []
        selectedPlayVariant = nil
        playURLElapsedMilliseconds = elapsedMilliseconds(since: playURLLoadStartTime)
        playURLState = .failed(message)
        rememberOfflinePlayURLFailure()
    }
    private func isCodecFilteredOutInMPVAutoMode(_ data: PlayURLData) -> Bool {
        guard libraryStore.forceHardwareDecodeEnabled
            || libraryStore.videoCodecPreference.forcedUnavailableMessage != nil
        else { return false }
        let declaredUnfiltered = MPVDeclaredAutoVariantBuilder.playVariants(
            from: data,
            hint: libraryStore.automaticPlaybackCDNHostHint(),
            scope: .current(),
            codecPreference: .auto,
            requiresHardwareDecode: false,
            prefersBackupAudioURL: libraryStore.prefersBackupAudioURL,
            avoidedAudioHosts: libraryStore.liveFailedRealProbeHosts(),
            liveHealthyUPOSRescueHosts: libraryStore.liveHealthyUPOSRescueHosts())
        return declaredUnfiltered.contains(where: \.isPlayable)
    }
    private func handleMPVNoDeclaredCandidatesDuringLoad(
        cid: Int, page: Int?, mode: VideoDetailPlayURLLoadMode, startupTraceID: String,
        relatedClickContext: PlayerMetricsLog.RelatedCandidateClickContext?,
        skipsHistoryRedirect: Bool
    ) async -> String {
        let bvid = detail.bvid
        let initialKey = syncNoDeclaredCandidatesAttemptKey(cid: cid)
        let outcome = await MPVNoDeclaredCandidatesRefreshExecutor.execute(
            owner: noDeclaredCandidatesAttemptOwner,
            key: initialKey,
            currentKey: { [self] in self.currentNoDeclaredCandidatesAttemptKey(cid: cid) },
            invalidateCaches: { [self] in
                await PlayURLCache.shared.invalidate(bvid: bvid)
                await VideoPreloadCenter.shared.invalidatePlayURLCache(for: bvid)
                await self.api.clearCachedPlayURLFailures(bvid: bvid)
                self.cancelStartupPlayURLTask()
            },
            fetch: { [self] () async throws -> (data: PlayURLData, ownerScope: PlaybackSourceContextScope?, scopeToken: VideoPreloadCenter.ScopeToken) in
                let refreshScopeToken = await VideoPreloadCenter.shared.currentScopeToken(
                    accountScope: self.playbackAccountScope,
                    cdnPreference: self.libraryStore.effectivePlaybackCDNPreference)
                var ownerScope: PlaybackSourceContextScope?
                let refreshedData = try await self.fetchPlayURLWithTimeout(
                    timeout: self.playURLRecoveryTimeoutNanoseconds
                ) { [self] in
                    let resolved = try await self.startupPlayURLWithOwnerScope(
                        bvid: bvid, cid: cid, page: page)
                    ownerScope = resolved.ownerScope
                    return resolved.data
                }
                return (refreshedData, ownerScope, refreshScopeToken)
            },
            isPlayable: { [self] payload in self.isPlayablePlayURLData(payload.data) })

        switch outcome {
        case .refreshed(let payload, let consumedKey):
            guard !Task.isCancelled, !isPlaybackInvalidatedForNavigation,
                  isCurrentPlaybackContext(bvid: bvid, cid: cid, page: page),
                  noDeclaredCandidatesAttemptOwner.activeKey == consumedKey,
                  currentNoDeclaredCandidatesAttemptKey(cid: cid) == consumedKey
            else {
                return "bvid=\(bvid) noDeclaredCandidates stale"
            }
            playURLElapsedMilliseconds = elapsedMilliseconds(since: playURLLoadStartTime)
            let historyGateStart = CACurrentMediaTime()
            let redirected = await prepareHistoryResumeBeforeApplyingPlayURL(
                payload.data, cid: cid, allowsCIDRedirect: !skipsHistoryRedirect)
            let historyGateElapsedMs = max(0, Int(((CACurrentMediaTime() - historyGateStart) * 1_000).rounded()))
            if redirected {
                await loadPlayURL(
                    mode: mode, startupTraceID: startupTraceID, relatedClickContext: relatedClickContext,
                    skipsHistoryRedirect: true)
                return "bvid=\(bvid) history cid"
            }
            if historyGateElapsedMs > 0 {
                Self.recordStartupHistoryGateElapsed(historyGateElapsedMs, for: self)
            }
            guard !Task.isCancelled, !isPlaybackInvalidatedForNavigation,
                  isCurrentPlaybackContext(bvid: bvid, cid: cid, page: page),
                  noDeclaredCandidatesAttemptOwner.activeKey == consumedKey,
                  currentNoDeclaredCandidatesAttemptKey(cid: cid) == consumedKey
            else {
                return "bvid=\(bvid) noDeclaredCandidates stale"
            }
            return await applyNetworkPlayURLData(
                payload.data, cid: cid, page: page, capturedContextScope: payload.ownerScope,
                scopeToken: payload.scopeToken)
        case .exhausted(let terminalError):
            PlayerMetricsLog.record(
                .manifestStage, metricsID: bvid, title: detail.title,
                message: "noDeclaredCandidates state=exhausted cid=\(cid)")
            resetPlayURLStateForFailure(terminalError.localizedDescription)
            playbackFallbackMessage = terminalError.localizedDescription
            return "bvid=\(bvid) noDeclaredCandidates exhausted"
        case .cancelled:
            return "bvid=\(bvid) noDeclaredCandidates cancelled"
        case .failed(let refreshError):
            if case BiliAPIError.api(let code, _) = refreshError, code == -351 || code == -352 {
                playbackFallbackMessage = "播放接口被临时限制，请稍后重试"
            }
            resetPlayURLStateForFailure(refreshError.localizedDescription)
            return "bvid=\(bvid) noDeclaredCandidates failed \(refreshError.localizedDescription)"
        }
    }
    private func handlePlayURLLoadingError(
        _ error: Error, cid: Int, page: Int?, mode: VideoDetailPlayURLLoadMode,
        scopeToken: VideoPreloadCenter.ScopeToken,
        deferredPlayableFallback: VideoDetailPlayURLFallback?
    ) async -> String {
        if Task.isCancelled || Self.isExpectedPlayURLCancellation(error) { return "bvid=\(detail.bvid) cancelled" }
        guard !isPlaybackInvalidatedForNavigation else { return "bvid=\(detail.bvid) invalidated" }
        if let noCandidatesError = error as? MPVNoDeclaredCandidatesError {
            if noCandidatesError == .cancelled { return "bvid=\(detail.bvid) noDeclaredCandidates cancelled" }
            resetPlayURLStateForFailure(noCandidatesError.localizedDescription)
            playbackFallbackMessage = noCandidatesError.localizedDescription
            return "bvid=\(detail.bvid) noDeclaredCandidates exhausted"
        }
        if mode.allowsNetworkFailureCacheFallback {
            if let fallback = deferredPlayableFallback {
                return await applyPlayableFallbackPlayURLData(
                    fallback.data, error: error, cid: cid, page: page, source: fallback.source,
                    note: "networkFailureDeferredCache",
                    signpostMessage: "bvid=\(detail.bvid) deferred cache after failure")
            }
            if let stale = await VideoPreloadCenter.shared.cachedPlayablePlayURL(
                for: detail.bvid, cid: cid, page: page, preferredQuality: nil, scopeToken: scopeToken),
                isPlayablePlayURLData(stale)
            {
                return await applyPlayableFallbackPlayURLData(
                    stale, error: error, cid: cid, page: page, source: "stalePlayableCacheAfterNetworkFailure",
                    note: "networkFailureStaleCache", playbackFallbackMessage: "播放地址接口临时失败，已使用上次可播放线路",
                    signpostMessage: "bvid=\(detail.bvid) stale playable cache after failure")
            }
            if let memory = await api.cachedPlayablePlayURLFallback(bvid: detail.bvid, cid: cid),
                isPlayablePlayURLData(memory)
            {
                return await applyPlayableFallbackPlayURLData(
                    memory, error: error, cid: cid, page: page, source: "memoryPlayableCacheAfterNetworkFailure",
                    note: "networkFailureMemoryCache", playbackFallbackMessage: "播放地址接口临时失败，已使用内存可播放线路",
                    signpostMessage: "bvid=\(detail.bvid) memory playable cache after failure")
            }
        }
        if await recoverPlayURLAfterFailure(error, cid: cid, page: page) {
            return "bvid=\(detail.bvid) recovered after failure"
        }
        let showsCodecUnavailable: Bool = {
            guard
                libraryStore.forceHardwareDecodeEnabled
                    || libraryStore.videoCodecPreference.forcedUnavailableMessage != nil,
                let apiError = error as? BiliAPIError
            else { return false }
            switch apiError {
            case .emptyPlayURL, .unsupportedHardwarePlayback: return true
            default: return false
            }
        }()
        resetPlayURLStateForFailure(showsCodecUnavailable ? codecUnavailableMessage() : error.localizedDescription)
        return "bvid=\(detail.bvid) failed \(error.localizedDescription)"
    }
    private func applyPlayableFallbackPlayURLData(
        _ data: PlayURLData, error: Error, cid: Int, page: Int?, source: String, note: String,
        playbackFallbackMessage message: String? = nil, signpostMessage: String
    ) async -> String {
        guard isCurrentPlaybackContext(bvid: detail.bvid, cid: cid, page: page) else {
            return "bvid=\(detail.bvid) fallback aborted"
        }
        cancelStartupPlayURLTask()
        PlayerMetricsLog.record(
            .playURLLoaded, metricsID: detail.bvid, title: detail.title,
            message: playURLLoadedMessage(source: source, data: data, note: note, error: error))
        await applyPlayURLData(data, cid: cid, page: page, source: source)
        if let message { playbackFallbackMessage = message }
        return signpostMessage
    }
    private func recoverPlayURLAfterFailure(_ error: Error, cid: Int, page: Int?) async -> Bool {
        guard !isPlaybackInvalidatedForNavigation, selectedCID == cid else { return false }
        if isMPVAutoDeclaredMode,
           noDeclaredCandidatesAttemptOwner.hasSpent(for: currentNoDeclaredCandidatesAttemptKey(cid: cid))
        {
            return false
        }
        let message = error.localizedDescription
        if case BiliAPIError.api(let code, _) = error, code == -351 {
            PlayerMetricsLog.record(
                .network, metricsID: detail.bvid, title: detail.title,
                message: "skip immediate retry after rate limit \(message)")
            playbackFallbackMessage = "播放接口被临时限制，请稍后重试"
            return false
        }
        PlayerMetricsLog.record(
            .network, metricsID: detail.bvid, title: detail.title, message: "retry after failure \(message)")
        await PlayURLCache.shared.invalidate(bvid: detail.bvid)
        await VideoPreloadCenter.shared.invalidatePlayURLCache(for: detail.bvid)
        await api.clearCachedPlayURLFailures(bvid: detail.bvid)
        cancelStartupPlayURLTask()
        guard !isPlaybackInvalidatedForNavigation, selectedCID == cid else { return false }
        do {
            let startupRecoveryScopeToken = await VideoPreloadCenter.shared.currentScopeToken(
                accountScope: playbackAccountScope, cdnPreference: libraryStore.effectivePlaybackCDNPreference)
            let startupData: PlayURLData
            var startupOwnerScope: PlaybackSourceContextScope?
            do {
                startupData = try await fetchPlayURLWithTimeout(timeout: playURLRecoveryTimeoutNanoseconds) { [self] in
                    let resolved = try await startupPlayURLWithOwnerScope(bvid: detail.bvid, cid: cid, page: page)
                    startupOwnerScope = resolved.ownerScope
                    return resolved.data
                }
            } catch {
                if let timeoutError = error as? VideoDetailLoadTimeoutError, case .playURL = timeoutError {
                    cancelStartupPlayURLTask()
                }
                throw error
            }
            if await applyRecoveredPlayURLData(
                startupData, cid: cid, page: page, source: "startupRecovery",
                capturedContextScope: startupOwnerScope, scopeToken: startupRecoveryScopeToken)
            {
                return true
            }
            if isMPVAutoDeclaredMode, !isPlayablePlayURLData(startupData),
               !isCodecFilteredOutInMPVAutoMode(startupData)
            {
                _ = noDeclaredCandidatesAttemptOwner.consumeRefresh(
                    for: currentNoDeclaredCandidatesAttemptKey(cid: cid))
                return false
            }
        } catch {
            guard !Task.isCancelled else { return false }
            PlayerMetricsLog.record(
                .failed, metricsID: detail.bvid, title: detail.title,
                message: "startupPlayURLRecovery failed \(error.localizedDescription)")
        }
        guard !isPlaybackInvalidatedForNavigation, selectedCID == cid else { return false }
        await api.clearCachedPlayURLFailures(bvid: detail.bvid)
        cancelStartupPlayURLTask()
        do {
            let fullRecoveryScopeToken = await VideoPreloadCenter.shared.currentScopeToken(
                accountScope: playbackAccountScope, cdnPreference: libraryStore.effectivePlaybackCDNPreference)
            let fullScope = currentPlaybackSourceContextScope()
            let fullData = try await fetchPlayURLWithTimeout(timeout: playURLFullRecoveryTimeoutNanoseconds) { [self] in
                if detail.isPGCEpisode {
                    do {
                        return try await api.fetchPgcPlayURL(
                            bvid: detail.bvid, cid: cid, seasonID: detail.pgcSeasonID, epID: detail.pgcEpisodeID,
                            preferredQuality: adaptiveStartupPreferredQuality)
                    } catch { guard !Task.isCancelled else { throw error } }
                }
                return try await api.fetchPlayURL(
                    bvid: detail.bvid, cid: cid, page: page, preferredQuality: adaptiveStartupPreferredQuality)
            }
            if await applyRecoveredPlayURLData(
                fullData, cid: cid, page: page, source: "networkRecovery", capturedContextScope: fullScope,
                scopeToken: fullRecoveryScopeToken)
            {
                return true
            }
            throw BiliAPIError.emptyPlayURL
        } catch {
            guard !Task.isCancelled else { return false }
            PlayerMetricsLog.record(
                .failed, metricsID: detail.bvid, title: detail.title,
                message: "playURLRecovery failed \(error.localizedDescription)")
            return false
        }
    }
    private func applyRecoveredPlayURLData(
        _ data: PlayURLData, cid: Int, page: Int?, source: String,
        capturedContextScope: PlaybackSourceContextScope? = nil,
        scopeToken: VideoPreloadCenter.ScopeToken
    ) async -> Bool {
        guard isPlayablePlayURLData(data), isCurrentPlaybackContext(bvid: detail.bvid, cid: cid, page: page) else {
            return false
        }
        let bvid = detail.bvid
        let preferredQuality = adaptiveStartupPreferredQuality
        let targetPreferredQuality = targetPlaybackPreferredQuality
        let cdnPreference = libraryStore.effectivePlaybackCDNPreference
        trackBackgroundTask(
            Task(priority: .utility) {
                await VideoPreloadCenter.shared.store(
                    data, bvid: bvid, cid: cid, page: page, preferredQuality: preferredQuality,
                    targetPreferredQuality: targetPreferredQuality,
                    cdnPreference: cdnPreference, warmsMedia: false, mediaWarmupDelay: 0,
                    scopeToken: scopeToken)
            })
        PlayerMetricsLog.record(
            .playURLLoaded, metricsID: detail.bvid, title: detail.title,
            message: playURLLoadedMessage(source: source, data: data, note: "recovered"))
        await applyPlayURLData(
            data, cid: cid, page: page, source: source, capturedContextScope: capturedContextScope)
        return selectedPlayVariant?.isPlayable == true || playURLState == .loaded
    }
    func startupPlayURLForDefaultQuality(bvid: String, cid: Int, page: Int?) async throws -> PlayURLData {
        try await startupPlayURLForDefaultQualityWithOwnerScope(bvid: bvid, cid: cid, page: page).data
    }
    func startupPlayURLForDefaultQualityWithOwnerScope(bvid: String, cid: Int, page: Int?)
        async throws -> (data: PlayURLData, ownerScope: PlaybackSourceContextScope?)
    {
        do {
            var ownerScope: PlaybackSourceContextScope?
            let data = try await fetchPlayURLWithTimeout(timeout: effectiveStartupPlayURLLoadTimeoutNanoseconds) { [self] in
                let resolved = try await startupPlayURLWithOwnerScope(bvid: bvid, cid: cid, page: page)
                ownerScope = resolved.ownerScope
                return resolved.data
            }
            return (data, ownerScope)
        } catch {
            if let timeoutError = error as? VideoDetailLoadTimeoutError, case .playURL = timeoutError {
                cancelStartupPlayURLTask()
            }
            throw error
        }
    }
    func fetchStartupPlayURL(bvid: String, cid: Int, page: Int?, requestLease: StartupPlayURLRequestLease? = nil)
        async throws -> PlayURLData
    {
        if detail.isPGCEpisode {
            do {
                return try await api.fetchPgcPlayURL(
                    bvid: bvid, cid: cid, seasonID: detail.pgcSeasonID, epID: detail.pgcEpisodeID,
                    preferredQuality: adaptiveStartupPreferredQuality)
            } catch { guard !Task.isCancelled else { throw error } }
        }
        return try await api.fetchStartupPlayURL(
            bvid: bvid, cid: cid, page: page, preferredQuality: adaptiveStartupPreferredQuality,
            requestLease: requestLease, requestSource: .foreground)
    }
    func fetchPlayURLWithTimeout(
        timeout: UInt64, operation: @escaping @MainActor @Sendable () async throws -> PlayURLData
    ) async throws -> PlayURLData {
        try Task.checkCancellation()
        let operationTask = Task(priority: .userInitiated) {
            try await operation()
        }
        return try await withTaskCancellationHandler {
            do {
                return try await HLSCachePendingWaiter.value(of: operationTask, timeout: timeout)
            } catch HLSCachePendingWaiter.Timeout.timedOut {
                operationTask.cancel()
                throw VideoDetailLoadTimeoutError.playURL
            } catch {
                operationTask.cancel()
                throw error
            }
        } onCancel: {
            operationTask.cancel()
        }
    }
    func cancelStartupPlayURLTask() {
        startupPlayURLRequestLease?.invalidate()
        startupPlayURLTask?.cancel()
        startupPlayURLTask = nil
        startupPlayURLTaskKey = nil
        startupPlayURLTaskOwnerScope = nil
        startupPlayURLRequestLease = nil
        advanceStartupPlayURLGeneration()
    }
    func startupPlayURL(bvid: String, cid: Int, page: Int?) async throws -> PlayURLData {
        try await startupPlayURLWithOwnerScope(bvid: bvid, cid: cid, page: page).data
    }
    func startupPlayURLWithOwnerScope(bvid: String, cid: Int, page: Int?)
        async throws -> (data: PlayURLData, ownerScope: PlaybackSourceContextScope?)
    {
        let requestedScope = currentPlaybackSourceContextScope()
        let key = StartupPlayURLScopePolicy.taskKey(
            bvid: bvid,
            cid: cid,
            page: page,
            preferredQuality: adaptiveStartupPreferredQuality,
            cachePlatform: libraryStore.playbackStreamSourcePreference.cachePlatform,
            scope: requestedScope)
        if startupPlayURLTaskKey == key, let startupPlayURLTask,
           let provenOwner = StartupPlayURLScopePolicy.provenJoinOwnerScope(
               existingTaskKey: startupPlayURLTaskKey,
               existingOwnerScope: startupPlayURLTaskOwnerScope,
               requestedKey: key,
               requestedScope: requestedScope)
        {
            let data = try await waitForStartupPlayURLTask(startupPlayURLTask, requestLease: startupPlayURLRequestLease)
            guard isCurrentPlaybackContext(bvid: bvid, cid: cid, page: page),
                StartupPlayURLFeedbackEligibility.allows(startupPlayURLRequestLease)
            else { throw CancellationError() }
            return (data, provenOwner)
        }
        startupPlayURLRequestLease?.invalidate()
        startupPlayURLTask?.cancel()
        let startupGeneration = advanceStartupPlayURLGeneration()
        let requestLease = StartupPlayURLRequestLease()
        let ownerScope = requestedScope
        let task = Task(priority: .userInitiated) { [weak self] in
            guard let self, self.isCurrentPlaybackContext(bvid: bvid, cid: cid, page: page),
                self.startupPlayURLGeneration == startupGeneration, requestLease.isActive
            else { throw CancellationError() }
            let data = try await self.fetchStartupPlayURL(bvid: bvid, cid: cid, page: page, requestLease: requestLease)
            try Task.checkCancellation()
            guard self.isCurrentPlaybackContext(bvid: bvid, cid: cid, page: page),
                self.startupPlayURLGeneration == startupGeneration, requestLease.isActive
            else { throw CancellationError() }
            return data
        }
        startupPlayURLTask = task
        startupPlayURLTaskKey = key
        startupPlayURLTaskOwnerScope = ownerScope
        startupPlayURLRequestLease = requestLease
        defer {
            if startupPlayURLTaskKey == key, startupPlayURLGeneration == startupGeneration {
                startupPlayURLTask = nil
                startupPlayURLTaskKey = nil
                startupPlayURLTaskOwnerScope = nil
                startupPlayURLRequestLease = nil
            }
        }
        let data = try await waitForStartupPlayURLTask(task, requestLease: requestLease)
        guard isCurrentPlaybackContext(bvid: bvid, cid: cid, page: page), startupPlayURLGeneration == startupGeneration,
            requestLease.isActive
        else { throw CancellationError() }
        return (data, ownerScope)
    }
    private func waitForStartupPlayURLTask(_ task: Task<PlayURLData, Error>, requestLease: StartupPlayURLRequestLease?)
        async throws -> PlayURLData
    {
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            requestLease?.invalidate()
            task.cancel()
        }
    }
    nonisolated static func isExpectedPlayURLCancellation(_ error: Error) -> Bool {
        if error is CancellationError || (error as? URLError)?.code == .cancelled { return true }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }
}
