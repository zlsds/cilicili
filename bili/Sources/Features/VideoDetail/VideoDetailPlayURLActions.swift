import Foundation
import OSLog
import QuartzCore
import SwiftUI

enum PlayURLApplyResult: Equatable {
    case applied, redirected, failed, discarded
}

private enum PlayURLRecoveryOutcome: Equatable {
    case recovered, discarded, serviceDenied
    case failed(PlayURLLoadOwner)
}

nonisolated struct VideoDetailCacheApplyContext:Equatable,Sendable {
    let playbackScope:PlaybackSourceContextScope
    let preferredQuality:Int?
    let targetQuality:Int?
    let manuallySelected:Bool
    let manuallySelectedQuality:Int?
    let effectiveCDNKey,codecKey,networkProtocolKey:String
    let prefersBackupAudioURL:Bool
    let loadStartedAt:CFTimeInterval?
    func matches(_ receipt: StartupPlayURLCacheReceipt) -> Bool { matches(receipt.scope) }
    func matches(_ scope: VideoPreloadCenter.ScopeToken) -> Bool {
        scope.accountScope == playbackScope.accountScope && scope.networkEpoch == playbackScope.networkGeneration
            && scope.cdnKey == effectiveCDNKey && scope.codecKey == codecKey
            && scope.prefersBackupAudioURL == prefersBackupAudioURL && scope.networkProtocolKey == networkProtocolKey
    }
}
/// Candidate-local passive trace timestamps held strictly in local state until
/// final `await validate()` + non-empty variant commit in `applyPlayURLDataResult`.
nonisolated struct StartupPlayURLCandidateTrace: Equatable, Sendable {
    let source: StartupPlayURLTraceSource
    let rawResultAt: Double?
    let readyPublishedAt: Double?
    let verifiedProofPassAt: Double?
    let httpTrace: BiliPlayURLRequestTraceContext.Snapshot?

    static func fromForegroundPayload(_ payload: ScopedPlayURLPayload, rawResultAt: Double) -> Self {
        let trace = payload.httpTrace
        let resolvedSource: StartupPlayURLTraceSource = switch trace?.coordinatorOrigin {
        case .exactMemory: .cacheReady
        case .pendingJoin: .pending
        case .ownerRequest: .foreground
        case nil: .unknown
        }
        return Self(
            source: resolvedSource,
            rawResultAt: rawResultAt,
            readyPublishedAt: nil,
            verifiedProofPassAt: nil,
            httpTrace: trace)
    }

    func committedFields(tapAt: Double, variantSelectAt: Double, adoptAt: Double) -> [String: String] {
        // `apiObservedOwnerHTTP*` strictly reflect observed owner-task PlayURL HTTP
        // callbacks only (never winning/adopted HTTP identity or full end-to-end RTT).
        // Coordinator origin (`apiTraceSource`, `apiCoordinatorPendingJoin*`) and
        // adoption (`apiVariantSelectMs`, `apiAdoptMs`) remain separate markers.
        var fields: [String: String] = [
            "apiTraceSource": source.rawValue,
            "apiRawResultMs": StartupTapMeasurementLedger.formatTraceOffset(rawResultAt, since: tapAt),
            "apiVerifiedProofPassMs": StartupTapMeasurementLedger.formatTraceOffset(verifiedProofPassAt, since: tapAt),
            "apiObservedOwnerHTTPResumeMs": StartupTapMeasurementLedger.formatTraceOffset(
                httpTrace?.singleObservedOwnerHTTPResumeAt, since: tapAt),
            "apiObservedOwnerHTTPFinishMs": StartupTapMeasurementLedger.formatTraceOffset(
                httpTrace?.singleObservedOwnerHTTPFinishAt, since: tapAt),
            "apiObservedOwnerHTTPCount": httpTrace.map { String($0.matchedRequestCount) } ?? "unknown",
            "apiObservedOwnerDecodeStartMs":StartupTapMeasurementLedger.formatTraceOffset(httpTrace?.singleOwnerDecodeStartAt,since:tapAt),
            "apiObservedOwnerDecodeFinishMs":StartupTapMeasurementLedger.formatTraceOffset(httpTrace?.singleOwnerDecodeFinishAt,since:tapAt),
            "apiObservedOwnerDecodeReturnedMs":StartupTapMeasurementLedger.formatTraceOffset(httpTrace?.singleOwnerDecodeReturnedAt,since:tapAt),
            "apiObservedOwnerWBISelectionMs":StartupTapMeasurementLedger.formatTraceOffset(httpTrace?.singleOwnerWBISelectionAt,since:tapAt),
            "apiObservedOwnerCoordinatorPublishMs":StartupTapMeasurementLedger.formatTraceOffset(httpTrace?.singleOwnerCoordinatorPublishAt,since:tapAt),
            "apiObservedOwnerCoordinatorResumeMs":StartupTapMeasurementLedger.formatTraceOffset(httpTrace?.singleOwnerCoordinatorResumeAt,since:tapAt),
            "apiObservedOwnerHTTPEnvelopeStartMs": (httpTrace?.matchedRequestCount ?? 0) > 1
                ? StartupTapMeasurementLedger.formatTraceOffset(httpTrace?.envelopeStartAt, since: tapAt)
                : "unknown",
            "apiObservedOwnerHTTPEnvelopeEndMs": (httpTrace?.matchedRequestCount ?? 0) > 1
                ? StartupTapMeasurementLedger.formatTraceOffset(httpTrace?.envelopeEndAt, since: tapAt)
                : "unknown",
            "apiCoordinatorPendingJoinBeginMs": httpTrace?.coordinatorOrigin == .pendingJoin
                ? StartupTapMeasurementLedger.formatTraceOffset(httpTrace?.coordinatorPendingJoinBeginAt, since: tapAt)
                : "unknown",
            "apiCoordinatorPendingJoinEndMs": httpTrace?.coordinatorOrigin == .pendingJoin
                ? StartupTapMeasurementLedger.formatTraceOffset(httpTrace?.coordinatorPendingJoinEndAt, since: tapAt)
                : "unknown",
            "apiVariantSelectMs": StartupTapMeasurementLedger.formatTraceOffset(variantSelectAt, since: tapAt),
            "apiAdoptMs": StartupTapMeasurementLedger.formatTraceOffset(adoptAt, since: tapAt),
        ]
        if let publishedAt = readyPublishedAt, publishedAt.isFinite, tapAt.isFinite {
            if publishedAt >= tapAt {
                fields["apiReadyPublishMs"] = StartupTapMeasurementLedger.formatTraceOffset(publishedAt, since: tapAt)
                fields["apiReadyPublishRelation"] = "postTap"
            } else {
                fields["apiReadyPublishMs"] = "unknown"
                fields["apiReadyPublishRelation"] = "preTap"
            }
        } else {
            fields["apiReadyPublishMs"] = "unknown"
            fields["apiReadyPublishRelation"] = "unknown"
        }
        return fields
    }

    static func fallbackFields(tapAt: Double, variantSelectAt: Double, adoptAt: Double) -> [String: String] {
        Self(source: .unknown, rawResultAt: nil, readyPublishedAt: nil, verifiedProofPassAt: nil, httpTrace: nil)
            .committedFields(tapAt: tapAt, variantSelectAt: variantSelectAt, adoptAt: adoptAt)
    }
}

nonisolated struct ScopedPlayURLPayload: Sendable {
    let data: PlayURLData
    let owner: PlayURLLoadOwner
    let scopeToken: VideoPreloadCenter.ScopeToken
    var httpTrace: BiliPlayURLRequestTraceContext.Snapshot? = nil
    var foregroundTransportOwnerID: UUID? = nil
}
nonisolated struct StartupPlayURLRequest: Sendable {
    let task: Task<PlayURLData, Error>
    let key: String
    let owner: PlayURLLoadOwner
    let lease: StartupPlayURLRequestLease
    var traceContext: BiliPlayURLRequestTraceContext? = nil
    func cancel() { lease.invalidate(); task.cancel() }
}
// A resolution belongs to its initiating load, not whichever same-CID load is live when it returns.
nonisolated struct PlayURLLoadOwner: Equatable, Sendable {
    let bvid: String
    let cid: Int
    let page: Int?
    let context: VideoDetailCacheApplyContext
    let generation: Int
    let loadID: UInt64
    let entryIntent: PlaybackLoadEntryIntent
    init(bvid: String, cid: Int, page: Int?, context: VideoDetailCacheApplyContext,
        generation: Int, loadID: UInt64 = 0, entryIntent: PlaybackLoadEntryIntent = .newOpen) {
        self.bvid = bvid; self.cid = cid; self.page = page
        self.context = context; self.generation = generation; self.loadID = loadID; self.entryIntent = entryIntent
    }
    func replacingGeneration(_ generation: Int) -> Self {
        .init(bvid: bvid, cid: cid, page: page, context: context, generation: generation, loadID: loadID, entryIntent: entryIntent)
    }
    func matches(bvid: String, cid: Int?, page: Int?, context: VideoDetailCacheApplyContext, generation: Int) -> Bool {
        self.bvid == bvid && self.cid == cid && self.page == page
            && self.context == context && self.generation == generation
    }
}
nonisolated struct MobileAuthoritativeDemandScope: Equatable, Sendable {
    let playback: PlaybackSourceContextScope
    let requestedQuality: Int?
    let credentialVersion: Int
}
typealias MobileAuthoritativeDemandOwner = SharedAuthoritativeDemandOwner<MobileAuthoritativeDemandScope>

nonisolated struct VideoDetailCachePlaybackOwner:Sendable {
    let receipt:StartupPlayURLCacheReceipt
    let context:VideoDetailCacheApplyContext
}
private typealias VideoDetailPlayURLFallback = (owner:VideoDetailCachePlaybackOwner,source:String,highestPlayableQuality:Int)

/// Records only a structural target miss within one uninterrupted cache lookup
/// turn. Route health or options can change a playable projection, but cannot
/// invent a missing DASH representation. Do not memoize a route-dependent miss,
/// a proof-bearing fallback, or a candidate that could improve the retained fallback.
nonisolated struct StartupCacheQualityMissMemo<Receipt: Hashable & Sendable> {
    private var targetByReceipt: [Receipt: Int] = [:]

    func contains(_ receipt: Receipt, target: Int?, reusable: Bool) -> Bool {
        guard reusable, let target else { return false }
        return targetByReceipt[receipt] == target
    }

    mutating func record(_ receipt: Receipt, target: Int?, data: PlayURLData,
        reusable: Bool, allowsDeferredFallback: Bool, retainedQuality: Int?) {
        guard reusable, let target, target > 0, data.verifiedStartupFallback == nil,
              data.durl?.isEmpty != false, let video = data.dash?.video, !video.isEmpty,
              video.allSatisfy({ $0.id != nil && $0.id != target }),
              let highestDeclaredQuality = video.compactMap(\.id).max(),
              !allowsDeferredFallback || (retainedQuality ?? -1) >= highestDeclaredQuality else { return }
        targetByReceipt[receipt] = target
    }

    mutating func clearBeforeSuspension() { targetByReceipt.removeAll() }
}

struct VideoDetailPlayURLNotice: View {
    @Environment(\.appThemeTintColor) private var appTintColor
    @ObservedObject var placeholderStore: VideoDetailPlayerPlaceholderRenderStore
    var allowsRetry=true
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
                    if allowsRetry{retryButton(title: "重试加载播放地址", systemImage: "arrow.clockwise")}
                }
                .padding(13)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    VideoDetailTheme.secondarySurface,
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            case .idle where placeholderStore.isDetailLoaded && allowsRetry:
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
        if isMacReferenceRoute {await reloadMacReferencePlayback();return}
        if let offlineCID=playbackOptions.explicitOfflineCID {
            isPlaybackInvalidatedForNavigation=false
            loadExplicitOfflinePlayback(cid:selectedCID ?? offlineCID);return
        }
        isPlaybackInvalidatedForNavigation = false
        resetPlaybackRecoveryBudgetsForExplicitUserRetry()
        await loadPlayURL()
    }
    func loadPlayURLIfNeeded(authoritativeDemand:MobileAuthoritativeDemandOwner?=nil) async {
        guard !isPlaybackTerminatedForNavigation, !isPlaybackInvalidatedForNavigation, selectedPlayVariant == nil,
            !playURLState.isLoading
        else { return }
        await loadPlayURL(authoritativeDemand:authoritativeDemand)
    }
    func schedulePlayURLLoadIfNeeded(authoritativeDemand:MobileAuthoritativeDemandOwner?=nil) {
        guard !isPlaybackInvalidatedForNavigation, selectedPlayVariant == nil, !playURLState.isLoading else { return }
        trackBackgroundTask(Task(priority: .userInitiated) { [weak self] in
            await self?.loadPlayURLIfNeeded(authoritativeDemand:authoritativeDemand)
        })
    }
    /// Prove the actual content (/view) and playback API contexts agree. They
    /// remain separate adapters, particularly for guest/multi-account policy.
    func currentMobileAuthoritativeDemandScope() -> MobileAuthoritativeDemandScope? {
        guard let version=api.matchingAuthoritativeDemandCredentialVersion() else{return nil}
        return .init(playback:currentPlaybackSourceContextScope(),requestedQuality:adaptiveStartupPreferredQuality,
            credentialVersion:version)
    }
    private func currentMobilePlaybackDemandScope()->MobileAuthoritativeDemandScope? {
        let playback=api.requestSnapshot(purpose:.playback)
        guard playback.isLoggedIn,!playback.guestModeEnabled,playback.isAccountPurposeEnabled else{return nil}
        return .init(playback:currentPlaybackSourceContextScope(),requestedQuality:adaptiveStartupPreferredQuality,
            credentialVersion:playback.playbackCredentialVersion)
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
    func loadPlayURL(entryIntent requestedEntry: PlaybackLoadEntryIntent? = nil,authoritativeDemand:MobileAuthoritativeDemandOwner?=nil) async {
        if let offlineCID=playbackOptions.explicitOfflineCID {
            if playbackOptions.explicitOfflineRetainedRoute != nil,stablePlayerViewModel==nil{return}
            loadExplicitOfflinePlayback(cid:selectedCID ?? offlineCID)
            return
        }
        if isMacReferenceRoute {
            // Real manual/part/return/retry and native recovery use the shared
            // backend entry directly. A stale legacy callback has no authority to
            // replace, mark failed, or restart that current exact owner.
            return
        }
        let entryIntent = requestedEntry ?? (hasEvictedNavigationPage ? .evictedReturn
            : (manuallySelectedPageCID != nil && manuallySelectedPageCID == selectedCID) ? .manualPage : .newOpen)
        #if DEBUG
            let relatedClickContext = PlayerMetricsLog.takeRelatedCandidateClickContext(
                bvid: detail.bvid, cid: selectedCID)
            let startupTraceID = relatedClickContext?.traceID ?? String(UUID().uuidString.prefix(8)).lowercased()
        #else
            let startupTraceID = ""
            let relatedClickContext: PlayerMetricsLog.RelatedCandidateClickContext? = nil
        #endif
        await loadPlayURL(
            entryIntent: entryIntent, startupTraceID: startupTraceID, relatedClickContext: relatedClickContext,
            authoritativeDemand:authoritativeDemand)
    }
    private func loadPlayURL(
        entryIntent: PlaybackLoadEntryIntent, startupTraceID: String,
        relatedClickContext: PlayerMetricsLog.RelatedCandidateClickContext? = nil,
        continuingLoadID: UInt64? = nil,
        authoritativeDemand:MobileAuthoritativeDemandOwner?=nil
    ) async {
        guard !isPlaybackInvalidatedForNavigation, !Task.isCancelled,
              let loadID = playURLLoadCoordinator.begin(entryIntent: entryIntent, continuing: continuingLoadID) else { return }
        // A new logical owner never inherits a cancellable per-load request.
        // API/preload brokers still coalesce independently by exact signed scope.
        if startupPlayURLRequest != nil { cancelStartupPlayURLTask() }
        let traceSuffix = startupTraceID.isEmpty ? "" : " traceID=\(startupTraceID)"
        let signpostState = PlayerMetricsLog.beginSignpostedInterval(
            "VideoDetailPlayURL", message: "bvid=\(detail.bvid) cid=\(selectedCID ?? 0) entry=\(entryIntent)\(traceSuffix)")
        var signpostMessage = "bvid=\(detail.bvid) loading\(traceSuffix)"
        defer { PlayerMetricsLog.endSignpostedInterval("VideoDetailPlayURL", signpostState, message: signpostMessage) }
        playURLState = .loading
        let now = CACurrentMediaTime()
        var foregroundTiming = SharedForegroundPlayURLTiming(startedAt: now)
        if entryIntent.resetsStartupTiming && (playURLLoadStartTime != nil || playbackStartupRelease == .firstFrame) {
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
                fields: ["cid": String(selectedCID ?? 0), "mode": entryIntent.startMessage])
            let startMessage = "\(entryIntent.startMessage) traceID=\(startupTraceID)"
        #else
            let startMessage = entryIntent.startMessage
        #endif
        if entryIntent == .recovery { cancelStartupPlayURLTask() }
        PlayerMetricsLog.record(.playURLStart, metricsID: detail.bvid, title: detail.title, message: startMessage)
        guard let cid = selectedCID else {
            resetPlayURLStateForFailure("没有找到视频 CID，无法请求播放地址")
            signpostMessage = "bvid=\(detail.bvid) missing cid"
            return
        }
        playbackOptions.foregroundLinkReceipt?.bind(owner: startupDiagnosticsOwnerID, loadID: loadID,
            bvid: detail.bvid, cid: cid, entry: entryIntent)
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
            let staleEvictedAccount = hasEvictedNavigationPage && currentEvictedNavigationIntent == nil
            if staleEvictedAccount {
                pendingPlaybackHistoryResumeTime = nil // Also invalidates pendingCloudHistoryIdentity.
                pendingPlaybackHistoryResumeCID = nil
            }
            let resumeTime = staleEvictedAccount ? nil : (consumePendingPlaybackHistoryResumeTime(for: cid)
                ?? (offlineEntry.lastPlaybackPosition > 0.25 ? offlineEntry.lastPlaybackPosition : nil))
            PlayerMetricsLog.record(
                .playURLLoaded, metricsID: detail.bvid, title: detail.title,
                message: "source=offline q=\(offlineVariant.quality)")
            applyPlayerForLoadedPlayURL(resumeTime: resumeTime)
            playURLState = .loaded
            signpostMessage = "bvid=\(detail.bvid) offline"
            return
        }
        let pageNumber = selectedPageNumber
        let loadBVID = detail.bvid
        let cacheLookupGeneration=startupPlayURLGeneration
        let cacheContext = currentCacheApplyContext()
        let rootOwner = PlayURLLoadOwner(bvid: loadBVID, cid: cid, page: pageNumber,
            context: cacheContext, generation: cacheLookupGeneration, loadID: loadID, entryIntent: entryIntent)
        var requestGeneration = cacheLookupGeneration
        func discardStagedHistoryOnAccountChange() {
            guard cacheContext.playbackScope.accountScope != currentPlaybackSourceContextScope().accountScope else { return }
            pendingPlaybackHistoryResumeTime = nil
            pendingPlaybackHistoryResumeCID = nil
            didResolveCloudHistoryResume = false
        }
        func discardIfScopeChanged(_ capturedScope: PlaybackSourceContextScope?, generation: Int) async -> Bool {
            guard let capturedScope,
                  capturedScope != currentPlaybackSourceContextScope() || currentCacheApplyContext() != cacheContext
            else { return false }
            guard playURLLoadCoordinator.owns(loadID, entryIntent: entryIntent), !Task.isCancelled, !isPlaybackInvalidatedForNavigation,
                  playURLLoadStartTime == now, startupPlayURLGeneration == generation,
                  isCurrentRecoveryLoad, isCurrentPlaybackContext(bvid: loadBVID, cid: cid, page: pageNumber)
            else { return true }
            discardStagedHistoryOnAccountChange()
            pendingStartupPlayURLTrace = nil
            signpostMessage = "bvid=\(loadBVID) playback scope changed"
            guard playURLLoadCoordinator.consumeRestart(.scopeChange, for: loadID) else {
                resetPlayURLStateForFailure("播放环境或账号已变更，请重试")
                return true
            }
            await loadPlayURL(entryIntent: entryIntent, startupTraceID: startupTraceID, relatedClickContext: relatedClickContext,
                    continuingLoadID: loadID)
            return true
        }
        func restartIfPageHydrated(_ generation: Int) async -> Bool {
            guard playURLLoadCoordinator.owns(loadID, entryIntent: entryIntent), !Task.isCancelled, !isPlaybackInvalidatedForNavigation,
                  isCurrentRecoveryLoad, playURLLoadStartTime == now, startupPlayURLGeneration == generation,
                  selectedCID == cid, detail.bvid == loadBVID, selectedPageNumber != pageNumber else { return false }
            discardStagedHistoryOnAccountChange()
            guard playURLLoadCoordinator.consumeRestart(.pageHydration, for: loadID) else {
                resetPlayURLStateForFailure("视频分P信息已变更，请重试")
                return true
            }
            await loadPlayURL(entryIntent: entryIntent, startupTraceID: startupTraceID, relatedClickContext: relatedClickContext,
                    continuingLoadID: loadID)
            return true
        }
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
        guard ownsPlayURLLoad(rootOwner) else {
            if !(await restartIfPageHydrated(cacheLookupGeneration)) {
                _ = await discardIfScopeChanged(cacheContext.playbackScope, generation: cacheLookupGeneration)
            }
            return
        }
        let usesStartupCache = playbackOptions.usesStartupCaches && rootOwner.entryIntent.allowsStartupCache
        let pendingGrace = PlaybackEnvironment.current.preferredPlayURLStartupGrace
        let scopeCacheCallAt = CACurrentMediaTime()
        let admission = await VideoPreloadCenter.shared.foregroundStartupCacheAdmission(for:loadBVID,cid:cid,page:pageNumber,
            context:cacheContext,cdnPreference:cdnPreference,usesStartupCache:usesStartupCache,maximumPendingWait:pendingGrace)
        let scopeCacheReturnedAt = CACurrentMediaTime()
        let preloadScopeToken = admission.scope
        foregroundTiming.scopeBegin = admission.scopeEnterAt
        foregroundTiming.scopeEnd = admission.scopeExitAt
        foregroundTiming.cacheBegin = admission.cacheEnterAt
        foregroundTiming.cacheEnd = admission.cacheExitAt
        foregroundTiming.pendingBegin = admission.lookup?.pendingJoinBeginAt
        foregroundTiming.pendingEnd = admission.lookup?.pendingJoinEndAt
        guard ownsPlayURLLoad(rootOwner) else {
            if !(await restartIfPageHydrated(cacheLookupGeneration)) {
                _ = await discardIfScopeChanged(cacheContext.playbackScope, generation: cacheLookupGeneration)
            }
            return
        }
        stagePendingStartupPlayURLTrace(
            bvid: rootOwner.bvid,
            cid: rootOwner.cid,
            loadID: rootOwner.loadID,
            loadStartedAt: rootOwner.context.loadStartedAt,
            playURLGeneration: rootOwner.generation,
            playbackScope: rootOwner.context.playbackScope,
            isCandidateCommit: false
        ) { tapAt in
            // The caller now resumes once for both phases, not twice. The
            // actor-local timestamps are not the old caller-side intervals.
            func offset(_ at: Double?) -> String {
                StartupTapMeasurementLedger.formatTraceOffset(at, since: tapAt)
            }
            return [
                "apiScopeAcquiredMs": offset(scopeCacheReturnedAt),
                "apiScopeAcquiredBasis": "combinedActorReturn",
                "apiScopeCacheCallMs": offset(scopeCacheCallAt),
                "apiScopeActorEnterMs": offset(admission.scopeEnterAt),
                "apiScopeActorExitMs": offset(admission.scopeExitAt),
                "apiCacheActorEnterMs": offset(admission.cacheEnterAt),
                "apiCacheActorExitMs": offset(admission.cacheExitAt),
                "apiScopeCacheReturnedMs": offset(scopeCacheReturnedAt),
                "apiPreloadPendingJoinBeginMs": offset(admission.lookup?.pendingJoinBeginAt),
                "apiPreloadPendingJoinEndMs": offset(admission.lookup?.pendingJoinEndAt),
            ]
        }
        do {
            trackBackgroundTask(
                Task(priority: .utility) {
                    guard cacheContext.matches(preloadScopeToken) else { return }
                    await VideoPreloadCenter.shared.updateOwnedPlaybackPreferences(
                        preferredQuality: preferredQuality, targetPreferredQuality: targetPreferredQuality,
                        scopeToken: preloadScopeToken)
                })
            if let lookup = admission.lookup,
               let cachedMessage = await resolveCachedPlayURLForStartup(
                cid:cid,page:pageNumber,scopeToken:preloadScopeToken,cacheContext:cacheContext,
                loadOwner:rootOwner,deferredFallback:&deferredPlayableFallback,lookup:lookup,
                cacheLookupExitAt:scopeCacheReturnedAt)
            {
                if entryIntent == .newOpen {
                    let readyAt = CACurrentMediaTime()
                    let timing = foregroundTiming
                    Task.detached(priority:.utility) {
                        PlayerMetricsLog.diagnostic("foregroundPlayURLTimingV1 platform=mobile outcome=cachePathReturn " +
                            "metricsID=\(loadBVID) load=\(loadID) cid=\(cid) " + timing.fields(readyAt: readyAt))
                    }
                }
                signpostMessage = cachedMessage
                return
            }
            guard !Task.isCancelled, !isPlaybackInvalidatedForNavigation, isCurrentRecoveryLoad,
                  playURLLoadCoordinator.owns(loadID, entryIntent: entryIntent), playURLLoadStartTime==now,
                  startupPlayURLGeneration==cacheLookupGeneration,
                  isCurrentPlaybackContext(bvid:loadBVID,cid:cid) else {
                signpostMessage="bvid=\(loadBVID) superseded cache load"
                return
            }
            if await restartIfPageHydrated(cacheLookupGeneration) {
                signpostMessage="bvid=\(loadBVID) page hydrated before cold request"
                return
            }
            if await discardIfScopeChanged(cacheContext.playbackScope, generation: cacheLookupGeneration) { return }
            guard ownsPlayURLLoad(rootOwner) else { return }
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
            let resolved:ScopedPlayURLPayload
            foregroundTiming.requestBegin = CACurrentMediaTime()
            if let authoritativeDemand,entryIntent == .newOpen,
               authoritativeDemand.isEligible(identity:.init(bvid:loadBVID,cid:cid,page:pageNumber),
                    scope:currentMobileAuthoritativeDemandScope()) {
                // Cache hit above never consumes this proof or starts a raw request.
                resolved=try await authoritativeDemand.request(current:{
                    (self.selectedCID.map{.init(bvid:self.detail.bvid,cid:$0,page:self.selectedPageNumber)},
                     self.isPlaybackInvalidatedForNavigation ? nil:self.currentMobileAuthoritativeDemandScope())
                },resultScope:{
                    self.isPlaybackInvalidatedForNavigation ? nil:self.currentMobilePlaybackDemandScope()
                },operation:{
                    try await self.requestScopedPlayURL(owner:rootOwner,scopeToken:preloadScopeToken,
                        timeout:self.effectiveStartupPlayURLLoadTimeoutNanoseconds,useDirectDeadline:true,didAdmit:{
                        requestGeneration=$0
                        if foregroundTiming.requestAdmitted == nil { foregroundTiming.requestAdmitted = CACurrentMediaTime() }
                    })
                })
            } else {
                resolved=try await requestScopedPlayURL(owner:rootOwner,scopeToken:preloadScopeToken,
                    timeout:effectiveStartupPlayURLLoadTimeoutNanoseconds,useDirectDeadline:entryIntent == .newOpen,didAdmit:{
                    requestGeneration=$0
                    if foregroundTiming.requestAdmitted == nil { foregroundTiming.requestAdmitted = CACurrentMediaTime() }
                })
            }
            let rawResultAt = CACurrentMediaTime()
            foregroundTiming.resultAt = rawResultAt
            let networkGeneration = resolved.owner.generation
            let networkOwner = resolved.owner
            guard !Task.isCancelled, !isPlaybackInvalidatedForNavigation, isCurrentRecoveryLoad,
                  playURLLoadCoordinator.owns(loadID, entryIntent: entryIntent), playURLLoadStartTime == now,
                  startupPlayURLGeneration == networkGeneration,
                  isCurrentPlaybackContext(bvid: loadBVID, cid: cid) else {
                signpostMessage="bvid=\(loadBVID) superseded network load"
                return
            }
            if await restartIfPageHydrated(networkGeneration) {
                signpostMessage="bvid=\(loadBVID) page hydrated during cold request"
                return
            }
            if await discardIfScopeChanged(networkOwner.context.playbackScope, generation: networkGeneration) { return }
            guard ownsPlayURLLoad(networkOwner) else { return }
            let networkCandidateTrace = StartupPlayURLCandidateTrace.fromForegroundPayload(resolved, rawResultAt: rawResultAt)
            let data = resolved.data
            // Diagnostic-only same-turn reuse of configured variants (final selection in applyPlayURLDataResult re-evaluates fresh).
            let configuredNetworkVariants = playVariants(from: data)
            guard configuredNetworkVariants.contains(where: \.isPlayable) else {
                if isMPVAutoDeclaredMode, !isCodecFilteredOutInMPVAutoMode(data) {
                    signpostMessage = await handleMPVNoDeclaredCandidatesDuringLoad(
                        cid: cid, page: pageNumber, startupTraceID: startupTraceID,
                        relatedClickContext: relatedClickContext, loadOwner: networkOwner, scopeToken: preloadScopeToken,
                        cdnPreference: cdnPreference, discardIfScopeChanged: discardIfScopeChanged,
                        restartIfPageHydrated: restartIfPageHydrated)
                    return
                }
                throw BiliAPIError.emptyPlayURL
            }
            let networkResolvedAt = CACurrentMediaTime()
            if entryIntent == .newOpen {
                let origin = resolved.httpTrace?.coordinatorOrigin?.rawValue ?? "unknown"
                let timing = foregroundTiming
                Task.detached(priority:.utility) {
                    PlayerMetricsLog.diagnostic("foregroundPlayURLTimingV1 platform=mobile outcome=networkReady coordinator=\(origin) " +
                        "metricsID=\(loadBVID) load=\(loadID) cid=\(cid) " + timing.fields(readyAt: networkResolvedAt))
                }
            }
            recordPlayURLResolution(data, bvid: loadBVID, source: "network",
                precomputedConfiguredVariants: configuredNetworkVariants)
            capturePendingStartupAPIReady(
                bvid: loadBVID,
                cid: cid,
                loadStartedAt: now,
                playURLGeneration: networkGeneration,
                source: "network",
                cacheDisposition: "miss",
                at: networkResolvedAt)
            let networkResolvedElapsed = elapsedMilliseconds(since: playURLLoadStartTime)
            let historyGateStart = CACurrentMediaTime()
            let redirected = await prepareHistoryResumeBeforeApplyingPlayURL(
                data, cid: cid, allowsCIDRedirect: entryIntent.allowsHistoryCIDRedirect)
            let historyGateElapsedMs = max(0, Int(((CACurrentMediaTime() - historyGateStart) * 1_000).rounded()))
            guard !Task.isCancelled, !isPlaybackInvalidatedForNavigation, isCurrentRecoveryLoad,
                  playURLLoadCoordinator.owns(loadID, entryIntent: entryIntent), playURLLoadStartTime == now,
                  startupPlayURLGeneration == networkGeneration, detail.bvid == loadBVID else { return }
            if redirected {
                pendingStartupPlayURLTrace = nil
                if restoreOriginalCIDAfterStaleHistoryRedirect(networkOwner) {
                    if !(await restartIfPageHydrated(networkGeneration)) {
                        _ = await discardIfScopeChanged(networkOwner.context.playbackScope, generation: networkGeneration)
                    }
                    return
                }
                recordPlayURLApplyOutcome(.redirected, owner: networkOwner, source: "network")
                signpostMessage = "bvid=\(detail.bvid) history cid"
                await loadPlayURL(entryIntent: .historyContinuation, startupTraceID: startupTraceID, relatedClickContext: relatedClickContext,
                    continuingLoadID: loadID)
                return
            }
            guard selectedCID == cid else { return }
            if await restartIfPageHydrated(networkGeneration) {
                signpostMessage = "bvid=\(loadBVID) page hydrated after history gate"
                return
            }
            if await discardIfScopeChanged(networkOwner.context.playbackScope, generation: networkGeneration) { return }
            guard ownsPlayURLLoad(networkOwner) else { return }
            playURLElapsedMilliseconds = networkResolvedElapsed
            if historyGateElapsedMs > 0 {
                Self.recordStartupHistoryGateElapsed(historyGateElapsedMs, for: self)
            }
            switch await applyNetworkPlayURLData(resolved, cdnPreference: cdnPreference,
                candidateTrace: networkCandidateTrace)
            {
            case .applied:
                signpostMessage = "bvid=\(loadBVID) network applied"
            case .redirected:
                signpostMessage = "bvid=\(loadBVID) history cid"
            case .failed:
                signpostMessage = "bvid=\(loadBVID) network unplayable"
            case .discarded:
                if await restartIfPageHydrated(networkGeneration) {
                    signpostMessage = "bvid=\(loadBVID) network page hydrated"
                } else if !(await discardIfScopeChanged(networkOwner.context.playbackScope, generation: networkGeneration)) {
                    signpostMessage = "bvid=\(loadBVID) network discarded"
                }
            }
        } catch {
            guard !Task.isCancelled, playURLLoadCoordinator.owns(loadID, entryIntent: entryIntent) else {
                signpostMessage = "bvid=\(loadBVID) cancelled"
                return
            }
            guard !isPlaybackInvalidatedForNavigation, isCurrentRecoveryLoad, playURLLoadStartTime == now,
                  startupPlayURLGeneration == requestGeneration, isCurrentPlaybackContext(bvid: loadBVID, cid: cid)
            else { return }
            if SharedFullPlayURLFallbackTransaction.serviceDenial(error) != nil {
                let owner = rootOwner.replacingGeneration(requestGeneration)
                signpostMessage = await retainServiceDenialCachedCandidate(error, owner:owner, scopeToken:preloadScopeToken,
                    deferredPlayableFallback:deferredPlayableFallback)
                    ?? finishServiceDenial(error, owner:owner) ?? "service denied"
                return
            }
            if await restartIfPageHydrated(requestGeneration) {
                signpostMessage = "bvid=\(loadBVID) page hydrated after error"
                return
            }
            if await discardIfScopeChanged(cacheContext.playbackScope, generation: requestGeneration) { return }
            guard !Self.isExpectedPlayURLCancellation(error) else {
                signpostMessage = "bvid=\(loadBVID) cancelled"
                return
            }
            let errorOwner = rootOwner.replacingGeneration(requestGeneration)
            guard ownsPlayURLLoad(errorOwner) else { return }
            signpostMessage = await handlePlayURLLoadingError(
                error,owner:errorOwner,scopeToken:preloadScopeToken,
                cdnPreference: cdnPreference,
                deferredPlayableFallback:deferredPlayableFallback,
                discardIfScopeChanged: discardIfScopeChanged,
                restartIfPageHydrated: restartIfPageHydrated)
        }
    }
    #if DEBUG
        private static func traceField(_ key: String, in summary: String) -> String? {
            summary.split(separator: " ").first { $0.hasPrefix("\(key)=") }.map { String($0.dropFirst(key.count + 1)) }
        }
    #endif
    private func currentCacheApplyContext()->VideoDetailCacheApplyContext {
        .init(playbackScope:currentPlaybackSourceContextScope(),preferredQuality:adaptiveStartupPreferredQuality,
            targetQuality:targetPlaybackPreferredQuality,manuallySelected:didSelectPlayVariantManually,
            manuallySelectedQuality:manuallySelectedPlayVariantQuality,
            effectiveCDNKey:libraryStore.effectivePlaybackCDNPreference.cacheKey,
            codecKey:libraryStore.videoCodecPreference.rawValue,
            networkProtocolKey:PlaybackCDNRouteHealthScope.current().protocolFamily,
            prefersBackupAudioURL:libraryStore.prefersBackupAudioURL,loadStartedAt:playURLLoadStartTime)
    }
    private func ownsPlayURLLoad(_ owner: PlayURLLoadOwner) -> Bool {
        !Task.isCancelled && !isPlaybackInvalidatedForNavigation && isCurrentRecoveryLoad
            && playURLLoadCoordinator.owns(owner.loadID, entryIntent: owner.entryIntent) && owner.matches(bvid: detail.bvid, cid: selectedCID, page: selectedPageNumber,
                context: currentCacheApplyContext(), generation: startupPlayURLGeneration)
    }
    // After commit a navigation resume may have been consumed, changing derived quality.
    // The immutable payload still belongs to the captured cache key, never to a fresh scope.
    private func restoreOriginalCIDAfterStaleHistoryRedirect(_ owner: PlayURLLoadOwner) -> Bool {
        guard !Task.isCancelled, !isPlaybackInvalidatedForNavigation, isCurrentRecoveryLoad,
              playURLLoadCoordinator.owns(owner.loadID, entryIntent: owner.entryIntent), detail.bvid == owner.bvid,
              playURLLoadStartTime == owner.context.loadStartedAt,
              startupPlayURLGeneration == owner.generation,
              currentCacheApplyContext() != owner.context else { return false }
        selectedCID = owner.cid
        pendingPlaybackHistoryResumeTime = nil
        pendingPlaybackHistoryResumeCID = nil
        return true
    }
    private func ownsCommittedPlayURL(_ owner: PlayURLLoadOwner) -> Bool {
        !Task.isCancelled && !isPlaybackInvalidatedForNavigation && playURLLoadCoordinator.owns(owner.loadID, entryIntent: owner.entryIntent)
            && detail.bvid == owner.bvid
            && selectedCID == owner.cid && selectedPageNumber == owner.page
            && playURLLoadStartTime == owner.context.loadStartedAt && startupPlayURLGeneration == owner.generation
            && currentPlaybackSourceContextScope() == owner.context.playbackScope
    }
    private func knownStartupPageMatches(_ identity:StartupPlayURLLookupIdentity)->Bool {
        guard let pages=detail.pages,
              let page=pages.first(where:{$0.cid==identity.cid})?.page,page>0,
              pages.filter({$0.cid==identity.cid}).count==1,
              pages.filter({$0.page==page}).count==1 else{return false}
        return StartupPlayURLLookupIdentity(bvid:detail.bvid,cid:identity.cid,page:page)==identity
    }
    private func liveStartupPageMatches(_ identity:StartupPlayURLLookupIdentity)->Bool {
        isCurrentPlaybackContext(bvid:identity.bvid,cid:identity.cid,page:identity.page)
            && selectedCID==identity.cid && selectedPageNumber==identity.page
    }
    private func verifiedFallbackPageMatches(_ data:PlayURLData,identity:StartupPlayURLLookupIdentity)->Bool {
        guard let proof=data.verifiedStartupFallback,liveStartupPageMatches(identity),
              StartupPlayURLLookupIdentity(bvid:proof.bvid,cid:proof.cid,page:proof.page)==identity else{return false}
        if proof.isCIDBound && data.startupCIDBoundIdentity?.matches(bvid:identity.bvid,cid:identity.cid)==true {
            return true
        }
        // A webpage request with no ?p is Page1, not whichever CID was supplied
        // by a history seed. Unknown metadata cannot certify this page.
        return knownStartupPageMatches(identity)
    }
    private func validCacheOwner(_ owner:VideoDetailCachePlaybackOwner,bvid:String,cid:Int?,page:Int?) async->Bool {
        guard let cid else{return false}
        let identity=StartupPlayURLLookupIdentity(bvid:bvid,cid:cid,page:page)
        guard !Task.isCancelled,owner.context.matches(owner.receipt),currentCacheApplyContext()==owner.context,
              liveStartupPageMatches(identity),owner.receipt.lookupIdentity==identity else{return false}
        guard let data=await VideoPreloadCenter.shared.reopenStartupPlayURL(owner.receipt,expected:identity),
              !Task.isCancelled,currentCacheApplyContext()==owner.context,liveStartupPageMatches(identity) else{return false}
        if data.verifiedStartupFallback != nil{return verifiedFallbackPageMatches(data,identity:identity)}
        // For ordinary history seeds, only isolate the ambiguous nil-page case;
        // known exact page and ordinary verified-CID aliases retain their behavior.
        if identity.page==nil,detail.historyCID==identity.cid,!knownStartupPageMatches(identity),
            data.startupCIDBoundIdentity?.matches(bvid:identity.bvid,cid:identity.cid) != true{return false}
        return true
    }
    private func resolveCachedPlayURLForStartup(
        cid:Int,page:Int?,scopeToken:VideoPreloadCenter.ScopeToken,cacheContext:VideoDetailCacheApplyContext,
        loadOwner: PlayURLLoadOwner, deferredFallback:inout VideoDetailPlayURLFallback?,
        lookup: StartupPlayURLCacheLookup, cacheLookupExitAt: Double
    ) async -> String? {
        // The joint actor result is only a candidate; do not adopt an old
        // owner's cache receipt following navigation, scope or part changes.
        guard ownsPlayURLLoad(loadOwner),cacheContext.matches(scopeToken),
              playbackOptions.usesStartupCaches,loadOwner.entryIntent.allowsStartupCache else{return nil}
        let bvid = detail.bvid
        startupTapCacheDisposition=lookup.pendingOrCached == nil ? "miss" : (
            startupTapIntent.map { StartupTapWarmProvenance.disposition(lookup.warmProvenance,tapAt:$0.at) } ?? "unknown")
        // Keep the existing attempt order, provenance and fallback source. The
        // synchronous admission turn can reject aliases of the exact same receipt
        // without rebuilding their variants. An attempted apply is a suspension
        // boundary, even when it returns discarded, so never carry the memo across it.
        let candidates: [(data: PlayURLData?, receipt: StartupPlayURLCacheReceipt?, kind: String,
            fallbackSource: String, loadedSource: String, signpost: String,
            traceSource: StartupPlayURLTraceSource, publishedAt: Double?)] = [
            (lookup.pendingOrCached, lookup.pendingReceipt, "PendingCache", "pendingCacheFallbackAfterNetworkFailure",
                "pendingCache", "bvid=\(bvid) pending cache",
                lookup.pendingDisposition == "joined" ? .pending : .cacheReady, lookup.pendingPublishedAt),
            (lookup.playable, lookup.playableReceipt, "PlayableCache", "playableCacheFallbackAfterNetworkFailure",
                "playableCache", "bvid=\(bvid) playable cache", .cacheReady, lookup.playablePublishedAt),
            (lookup.stored, lookup.storedReceipt, "Cache", "cacheFallbackAfterNetworkFailure",
                "cache", "bvid=\(bvid) cached", .cacheReady, lookup.storedPublishedAt),
        ]
        var qualityMisses = StartupCacheQualityMissMemo<StartupPlayURLCacheReceipt>()
        for candidate in candidates {
            guard ownsPlayURLLoad(loadOwner) else { return nil }
            if candidate.kind != "PendingCache" { startupTapCacheDisposition = "cacheOther" }
            guard let data = candidate.data, let receipt = candidate.receipt else { continue }
            let owner = VideoDetailCachePlaybackOwner(receipt: receipt, context: cacheContext)
            switch prepareStartupCachedPlayURLCandidate(data, owner: owner, cid: cid, page: page,
                cacheKind: candidate.kind, fallbackSource: candidate.fallbackSource, loadOwner: loadOwner,
                traceSource: candidate.traceSource, readyPublishedAt: candidate.publishedAt,
                rawResultAt: cacheLookupExitAt, deferredFallback: &deferredFallback, qualityMisses: &qualityMisses) {
            case .rejected:
                continue
            case .terminal(let message):
                return message
            case .ready(let candidateTrace):
                qualityMisses.clearBeforeSuspension()
                if let message = await applyStartupCachedPlayURLCandidate(data, owner: owner, cid: cid, page: page,
                    loadedSource: candidate.loadedSource, loadedSignpost: candidate.signpost,
                    loadOwner: loadOwner, candidateTrace: candidateTrace) { return message }
            }
        }
        guard ownsPlayURLLoad(loadOwner) else{return nil}
        startupTapCacheDisposition="miss"
        return nil
    }
    private enum StartupCacheCandidateAdmission {
        case rejected
        case terminal(String)
        case ready(StartupPlayURLCandidateTrace)
    }
    private func prepareStartupCachedPlayURLCandidate(
        _ data:PlayURLData,owner:VideoDetailCachePlaybackOwner,cid:Int,page:Int?,cacheKind:String,
        fallbackSource: String, loadOwner: PlayURLLoadOwner,
        traceSource: StartupPlayURLTraceSource, readyPublishedAt: Double?, rawResultAt: Double,
        deferredFallback: inout VideoDetailPlayURLFallback?,
        qualityMisses: inout StartupCacheQualityMissMemo<StartupPlayURLCacheReceipt>
    ) -> StartupCacheCandidateAdmission {
        guard !isPlaybackInvalidatedForNavigation else { return .terminal("bvid=\(detail.bvid) invalidated") }
        guard ownsPlayURLLoad(loadOwner), owner.context.matches(owner.receipt),currentCacheApplyContext()==owner.context else{return .rejected}
        let requestedQuality = requestedPlaybackQuality
        if qualityMisses.contains(owner.receipt, target: requestedQuality, reusable: owner.receipt.isReusable(at: Date())) {
            return .rejected
        }
        let variants = playVariants(from: data)
        let hasPlayable = variants.contains(where: \.isPlayable)
        let needsStartupRefetch = !hasPlayable
        let exactTarget = requestedQuality.map { target in variants.contains { $0.satisfiesPreferredQuality(target) } } ?? true
        let verifiedFallback: Bool = {
            guard !exactTarget, !didSelectPlayVariantManually, !detail.isPGCEpisode,
                  libraryStore.playbackCDNPreference == .automatic,
                  let q = requestedQuality, let proof = data.verifiedStartupFallback,
                  owner.receipt.exactVerifiedFallback,
                  owner.receipt.lookupIdentity==StartupPlayURLLookupIdentity(bvid:detail.bvid,cid:cid,page:page),
                  verifiedFallbackPageMatches(data,identity:owner.receipt.lookupIdentity),
                  let selected = preferredDefaultVariant(in: variants),
                  proof.permitsCachedFallback(data: data, bvid: detail.bvid, cid: cid, page: page,
                      requestedQuality: q, networkGeneration: owner.receipt.scope.networkEpoch,
                      cachePlatform: BiliAPIClient.playURLCachePlatform(
                          libraryStore.playbackStreamSourcePreference.cachePlatform, requestedQuality: q, isStartup: true),
                      requiresHardwareDecode: libraryStore.forceHardwareDecodeEnabled,
                      prefersBackupAudioURL: libraryStore.prefersBackupAudioURL, selected: selected)
            else { return false }
            return true
        }()
        let verifiedProofPassAt: Double? = verifiedFallback ? CACurrentMediaTime() : nil
        if needsStartupRefetch || (!exactTarget && !verifiedFallback) {
            let allowsDeferredFallback = loadOwner.entryIntent.allowsNetworkFailureCacheFallback
            if allowsDeferredFallback, hasPlayable {
                let highest = data.highestPlayableQuality
                if (deferredFallback?.highestPlayableQuality ?? -1) < highest {
                    deferredFallback=(owner,fallbackSource,highest)
                }
            }
            let bypassKind = needsStartupRefetch ? cacheKind : "\(cacheKind)TargetMiss"
            PlayerMetricsLog.logger.info(
                "playURL\(bypassKind)Bypass bvid=\(self.detail.bvid, privacy: .public) startupPreferred=\(self.adaptiveStartupPreferredQuality ?? 0, privacy: .public) targetPreferred=\(self.targetPlaybackPreferredQuality ?? 0, privacy: .public) cachedQualities=\(Self.qualitySummary(data.playVariants), privacy: .public)"
            )
            if !exactTarget, requestedPlaybackQuality == requestedQuality {
                qualityMisses.record(owner.receipt, target: requestedQuality, data: data,
                    reusable: owner.receipt.isReusable(at: Date()), allowsDeferredFallback: allowsDeferredFallback,
                    retainedQuality: deferredFallback?.highestPlayableQuality)
            }
            return .rejected
        }
        guard isCurrentPlaybackContext(bvid:detail.bvid,cid:cid,page:page) else{return .terminal("bvid=\(detail.bvid) invalidated")}
        return .ready(StartupPlayURLCandidateTrace(
            source: traceSource, rawResultAt: rawResultAt, readyPublishedAt: readyPublishedAt,
            verifiedProofPassAt: verifiedProofPassAt, httpTrace: nil))
    }
    private func applyStartupCachedPlayURLCandidate(
        _ data: PlayURLData, owner: VideoDetailCachePlaybackOwner, cid: Int, page: Int?,
        loadedSource: String, loadedSignpost: String, loadOwner: PlayURLLoadOwner,
        candidateTrace: StartupPlayURLCandidateTrace
    ) async -> String? {
        let applyResult = await applyPlayURLDataResult(data, cid: cid, page: page, source: loadedSource,
            cacheOwner: owner, loadOwner: loadOwner, candidateTrace: candidateTrace)
        if applyResult != .redirected {
            recordPlayURLApplyOutcome(applyResult, owner: loadOwner, source: loadedSource)
        }
        switch applyResult {
        case .redirected:
            return "bvid=\(detail.bvid) history cid"
        case .failed:
            return "bvid=\(detail.bvid) startup cache unplayable"
        case .discarded:
            let stillActiveOwner = !Task.isCancelled && !isPlaybackInvalidatedForNavigation && isCurrentRecoveryLoad
                && playURLLoadCoordinator.owns(loadOwner.loadID, entryIntent: loadOwner.entryIntent)
                && playURLLoadStartTime == loadOwner.context.loadStartedAt
                && startupPlayURLGeneration == loadOwner.generation
                && isCurrentPlaybackContext(bvid: loadOwner.bvid, cid: cid)
            guard stillActiveOwner else {
                return "bvid=\(loadOwner.bvid) superseded cache apply"
            }
            if ownsPlayURLLoad(loadOwner) {
                PlayerMetricsLog.record(.manifestStage,metricsID:detail.bvid,title:detail.title,message:"startupCacheReceipt state=invalidated source=\(loadedSource)")
                startupTapCacheDisposition="miss"
            }
            return nil
        case .applied:
            if loadOwner.entryIntent == .newOpen,!detail.isPGCEpisode,!didSelectPlayVariantManually,
                owner.receipt.lookupIdentity.page==nil,ownsCommittedPlayURL(loadOwner) {
                _=await VideoPreloadCenter.shared.markCommittedStartupCache(owner.receipt)
            }
        }
        if candidateTrace.verifiedProofPassAt != nil, let proof = data.verifiedStartupFallback {
            PlayerMetricsLog.record(.manifestStage, metricsID: detail.bvid,
                message: "startupCacheDecision=verifiedFallbackHit target=\(proof.requestedQuality) selected=\(proof.selectedQuality) source=\(loadedSource)")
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
    private func recordPlayURLResolution(_ data: PlayURLData, bvid: String, source: String,
        note: String? = nil, error: Error? = nil, precomputedConfiguredVariants: [PlayVariant]? = nil) {
        PlayerMetricsLog.record(.playURLLoaded, metricsID: bvid, title: detail.title,
            message: playURLLoadedMessage(source: source, data: data, note: note, error: error,
                precomputedConfiguredVariants: precomputedConfiguredVariants))
        #if DEBUG
            PlayerMetricsLog.recordStartupTraceEvent(metricsID: bvid, event: "playURLResolved",
                fields: ["source": source, "variantCount": String(data.playVariants.filter(\.isPlayable).count),
                    "requestedQuality": String(adaptiveStartupPreferredQuality ?? 0)])
        #endif
    }
    private func recordPlayURLApplyOutcome(_ result: PlayURLApplyResult, owner: PlayURLLoadOwner, source: String) {
        // Outcome is not the URL resolution clock and cannot overwrite a newer attempt's metrics.
        guard playURLLoadCoordinator.owns(owner.loadID, entryIntent: owner.entryIntent), detail.bvid == owner.bvid,
              playURLLoadStartTime == owner.context.loadStartedAt,
              startupPlayURLGeneration == owner.generation else { return }
        PlayerMetricsLog.record(.manifestStage, metricsID: owner.bvid,
            message: "playURLApplyOutcome state=\(result) source=\(source)")
    }
    private func storeVerifiedPlayURLInPreloadCenter(
        _ payload: ScopedPlayURLPayload, cdnPreference: PlaybackCDNPreference
    ) {
        let owner = payload.owner
        guard ownsCommittedPlayURL(owner), owner.context.matches(payload.scopeToken) else { return }
        let retention:StartupReadyRetentionClass = {
            guard owner.entryIntent == .newOpen,!detail.isPGCEpisode,!owner.context.manuallySelected,
                StartupPlayURLLookupIdentity(bvid:owner.bvid,cid:owner.cid,page:owner.page).page==nil,
                let q=owner.context.targetQuality ?? owner.context.preferredQuality,let selected=selectedPlayVariant else{return .other}
            if selected.satisfiesPreferredQuality(q){return .openedStartup}
            if cdnPreference == .automatic,let proof=payload.data.verifiedStartupFallback,
                verifiedFallbackPageMatches(payload.data,identity:.init(bvid:owner.bvid,cid:owner.cid,page:owner.page)),
                proof.permitsCachedFallback(data:payload.data,bvid:owner.bvid,cid:owner.cid,page:owner.page,
                    requestedQuality:q,networkGeneration:payload.scopeToken.networkEpoch,
                    cachePlatform:BiliAPIClient.playURLCachePlatform(libraryStore.playbackStreamSourcePreference.cachePlatform,requestedQuality:q,isStartup:true),
                    requiresHardwareDecode:libraryStore.forceHardwareDecodeEnabled,prefersBackupAudioURL:libraryStore.prefersBackupAudioURL,selected:selected){return .openedStartup}
            return .other
        }()
        // Verified actual application, not the later background actor turn,
        // establishes this foreground cache write's authority order.
        let admissionOrder = SharedStartupCacheWriteOrder.next()
        trackBackgroundTask(Task(priority: .utility) { [weak self] in
            guard let self,self.ownsCommittedPlayURL(owner) else{return}
            await VideoPreloadCenter.shared.store(payload.data, bvid: owner.bvid, cid: owner.cid, page: owner.page,
                preferredQuality: owner.context.preferredQuality, targetPreferredQuality: owner.context.targetQuality,
                cdnPreference: cdnPreference, warmsMedia: false, mediaWarmupDelay: 0, scopeToken: payload.scopeToken,
                retentionClass:retention,admissionOrder:admissionOrder)
        })
    }
    private func applyNetworkPlayURLData(
        _ payload: ScopedPlayURLPayload, cdnPreference: PlaybackCDNPreference,
        candidateTrace: StartupPlayURLCandidateTrace? = nil
    ) async -> PlayURLApplyResult {
        let owner = payload.owner
        guard ownsPlayURLLoad(owner) else { return .discarded }
        let result = await applyPlayURLDataResult(payload.data, cid: owner.cid, page: owner.page, source: "network",
            skipsHistoryResumeCheck: true, capturedContextScope: owner.context.playbackScope, loadOwner: owner,
            candidateTrace: candidateTrace, foregroundTransportOwnerID:payload.foregroundTransportOwnerID)
        if result != .redirected { recordPlayURLApplyOutcome(result, owner: owner, source: "network") }
        if result == .applied { storeVerifiedPlayURLInPreloadCenter(payload, cdnPreference: cdnPreference) }
        return result
    }
    @discardableResult func applyPlayURLDataResult(
        _ data:PlayURLData,cid:Int?,page:Int?,source:String="unknown",skipsHistoryResumeCheck:Bool=false,
        allowsHistoryCIDRedirect: Bool = true, capturedContextScope:PlaybackSourceContextScope?=nil,
        cacheOwner:VideoDetailCachePlaybackOwner?=nil,
        requiredCacheContext:VideoDetailCacheApplyContext?=nil,loadOwner:PlayURLLoadOwner?=nil,
        resolutionNote:String?=nil,resolutionError:Error?=nil,
        candidateTrace: StartupPlayURLCandidateTrace? = nil, foregroundTransportOwnerID: UUID? = nil
    ) async -> PlayURLApplyResult {
        if let loadOwner, !ownsPlayURLLoad(loadOwner) { return .discarded }
        let bvid=detail.bvid
        let applyGeneration=startupPlayURLGeneration
        let applyLoadStartedAt=playURLLoadStartTime
        // Validation must never rebind or mutate a newer load (even for the same CID).
        let stillOwnsLoad: @MainActor () -> Bool = { [self] in
            !Task.isCancelled && !isPlaybackInvalidatedForNavigation && detail.bvid==bvid
                && startupPlayURLGeneration==applyGeneration && playURLLoadStartTime==applyLoadStartedAt
                && isCurrentRecoveryLoad
                && (capturedContextScope == nil || currentPlaybackSourceContextScope() == capturedContextScope)
                && (requiredCacheContext==nil || currentCacheApplyContext()==requiredCacheContext)
                && (cacheOwner==nil || currentCacheApplyContext()==cacheOwner?.context)
                && (loadOwner.map { playURLLoadCoordinator.owns($0.loadID, entryIntent: $0.entryIntent) && currentCacheApplyContext() == $0.context } ?? true)
        }
        let validate: @MainActor () async -> Bool = { [self] in
            guard stillOwnsLoad(),isCurrentPlaybackContext(bvid:bvid,cid:cid,page:page),
                  loadOwner == nil || selectedPageNumber == loadOwner?.page else{return false}
            if let cacheOwner,!(await validCacheOwner(cacheOwner,bvid:bvid,cid:cid,page:page)){return false}
            if cacheOwner==nil,requiredCacheContext != nil,data.verifiedStartupFallback != nil {
                guard let cid,verifiedFallbackPageMatches(data,identity:.init(bvid:bvid,cid:cid,page:page)) else{return false}
            }
            return stillOwnsLoad() && isCurrentPlaybackContext(bvid:bvid,cid:cid,page:page)
                && (loadOwner == nil || selectedPageNumber == loadOwner?.page)
        }
        guard await validate() else{return .discarded}
        var didCommitManifest = false
        defer {
            if !didCommitManifest {
                clearPendingStartupAPIReadyIfMatching(
                    bvid: bvid, cid: cid, loadStartedAt: applyLoadStartedAt, playURLGeneration: applyGeneration)
                clearPendingStartupPlayURLCandidateTraceIfMatching(
                    bvid: bvid, cid: cid, loadID: loadOwner?.loadID, loadStartedAt: applyLoadStartedAt,
                    playURLGeneration: applyGeneration)
            }
        }
        if !skipsHistoryResumeCheck {
            let resolvedAt = CACurrentMediaTime()
            recordPlayURLResolution(data, bvid: bvid, source: source, note: resolutionNote, error: resolutionError)
            if let cid {
                capturePendingStartupAPIReady(
                    bvid: bvid,
                    cid: cid,
                    loadStartedAt: applyLoadStartedAt,
                    playURLGeneration: applyGeneration,
                    source: source,
                    at: resolvedAt)
            }
        }
        let cachedPlayURLElapsed=elapsedMilliseconds(since:playURLLoadStartTime)
        let applyStageStart=CACurrentMediaTime()
        var historyGateElapsedMs=0
        if !skipsHistoryResumeCheck,let cid {
            if let resolutionError,SharedFullPlayURLFallbackTransaction.serviceDenial(resolutionError) != nil,
               !hasLocalServiceDenialHistoryGate(cid:cid) { return .discarded }
            let redirected = await prepareHistoryResumeBeforeApplyingPlayURL(data, cid: cid,
                allowsCIDRedirect: loadOwner?.entryIntent.allowsHistoryCIDRedirect ?? allowsHistoryCIDRedirect)
            historyGateElapsedMs=max(0,Int(((CACurrentMediaTime()-applyStageStart)*1_000).rounded()))
            if redirected {
                pendingStartupPlayURLTrace = nil
                // A scope change invalidates a history redirect as well as the URL.
                if let loadOwner, restoreOriginalCIDAfterStaleHistoryRedirect(loadOwner) { return .discarded }
                guard stillOwnsLoad() else{return .discarded}
                if let loadOwner {
                    recordPlayURLApplyOutcome(.redirected, owner: loadOwner, source: source)
                    await loadPlayURL(entryIntent: .historyContinuation, startupTraceID: "",
                        continuingLoadID: loadOwner.loadID)
                } else {
                    await loadPlayURL(entryIntent: .historyContinuation)
                }
                return .redirected
            }
            guard await validate() else{return .discarded}
        }
        let afterHistoryGate=CACurrentMediaTime()
        // Stage variants locally; no published playback state, probe binding, or
        // resume consumption is allowed before all suspending preparation completes.
        var variants=sortedPlayVariants(playVariants(from:data))
        var selectedVariant=preferredDefaultVariant(in:variants)
        var confirmedFreshAudio=false
        var freshAudioCompatibility=false
        var freshAudioCompatibilityReason="freshExactNotAdvertised"
        if let request=PlaybackRecoveryLoad.request,let previous=request.confirmedAudioExhaustionVariant {
            // Only an actual fresh response can authorize compatibility. Never
            // reinterpret a cached/generic fallback as the requested exact video.
            guard source=="network",isMPVAutoDeclaredMode,
                  request.audioExhaustionScope==currentPlaybackSourceContextScope(),
                  let dash=data.dash,let oldVideo=previous.videoStream,let oldAudio=previous.audioStream else {
                playURLState = .failed(DASHAudioRecovery.exhausted)
                playbackFallbackMessage=DASHAudioRecovery.exhausted
                return .failed
            }
            let video=(dash.video ?? []).filter{
                $0.id==oldVideo.id && $0.codecs?.lowercased()==oldVideo.codecs?.lowercased()
                    && $0.codecid==oldVideo.codecid && $0.width==oldVideo.width && $0.height==oldVideo.height
                    && $0.frameRate==oldVideo.frameRate
            }
            let advertisedAudio=dash.audio ?? []
            let excludeMCDN=libraryStore.excludeBiliMCDN
            let chosenAudio:DASHStream
            let compatibleURL:URL?
            if let exact=MPVAudioCompatibilityPolicy.firstPermittedSameSpecAudio(in:advertisedAudio,matching:oldAudio,
                excludeBiliMCDN:excludeMCDN) {
                chosenAudio=exact;compatibleURL=nil;confirmedFreshAudio=true
            } else if request.audioHasConfirmedExhaustion,let compatible=confirmedAudioCompatibilityCandidate(in:data,excluding:oldAudio,videoHost:previous.videoURL?.host,
                excludedExactURLs:request.audioExhaustionFailedURLs) {
                chosenAudio=compatible.stream;compatibleURL=compatible.url;freshAudioCompatibility=true
                if advertisedAudio.contains(where:{MPVAudioCompatibilityPolicy.sameSpec(oldAudio,$0)}) {
                    freshAudioCompatibilityReason="freshExactNoPermittedDeclaredURL"
                }
            } else {
                playURLState = .failed(DASHAudioRecovery.exhausted)
                playbackFallbackMessage=DASHAudioRecovery.exhausted
                return .failed
            }
            let narrowed=PlayURLData(code:data.code,message:data.message,durl:nil,
                dash:.init(duration:dash.duration,video:video,audio:[chosenAudio]),quality:data.quality,
                acceptQuality:data.acceptQuality,acceptDescription:data.acceptDescription,supportFormats:data.supportFormats,
                lastPlayTime:data.lastPlayTime,lastPlayCID:data.lastPlayCID)
            let declaredAudio=MPVAudioCompatibilityPolicy.permittedDeclaredURLs(for:chosenAudio,excludeBiliMCDN:excludeMCDN)
            guard !video.isEmpty,let exact=playVariants(from:narrowed).first(where:{
                $0.isPlayable && $0.quality==previous.quality && $0.dynamicRange==previous.dynamicRange
                    && $0.videoStream?.videoCodecFamily==oldVideo.videoCodecFamily
            }),let rawURL=compatibleURL ?? exact.audioURL.flatMap({declaredAudio.contains($0) ? $0:nil}) ?? declaredAudio.first,
                declaredAudio.contains(rawURL) else {
                playURLState = .failed(DASHAudioRecovery.exhausted)
                playbackFallbackMessage=DASHAudioRecovery.exhausted
                return .failed
            }
            let selected=exact.replacingAudio(stream:chosenAudio,url:rawURL)
            variants=variants.filter{$0.quality != selected.quality}+[selected]
            variants=sortedPlayVariants(variants)
            selectedVariant=selected
        }
        let afterVariantSelection=CACurrentMediaTime()
        let postStageStart=CACurrentMediaTime()
        let prefersLocalHLSWarmup=currentPrefersLocalHLSWarmup
        if prefersLocalHLSWarmup {
            guard await scheduleSelectedStartupPackageWarmupBeforeFirstFrame(
                selectedVariant,targetVariant:selectedVariant,cid:cid,page:page,cacheOwner:cacheOwner,validate:validate) else{return .discarded}
        }
        let afterEarlyWarmup=CACurrentMediaTime()
        if prefersLocalHLSWarmup {
            guard await waitForStartupPackageWarmupBeforePlayerCreationIfNeeded(
                selectedVariant,targetVariant:selectedVariant,cid:cid,page:page,source:source,cacheOwner:cacheOwner,validate:validate) else{return .discarded}
        }
        let afterPrebuildWait=CACurrentMediaTime()
        guard await validate() else { return .discarded }
        // No await follows until the entire player state and probe lease are
        // committed on MainActor. A rejected transaction leaves prior state intact.
        if let pending = pendingStartupAPIReady,
           pending.bvid != bvid || pending.cid != cid
               || pending.loadStartedAt != applyLoadStartedAt
               || pending.playURLGeneration != applyGeneration
        {
            pendingStartupAPIReady = nil
        }
        if let pending = pendingStartupPlayURLTrace,
           pending.bvid != bvid || pending.cid != cid
               || pending.loadStartedAt != applyLoadStartedAt
               || (loadOwner != nil && pending.loadID != loadOwner?.loadID)
               || pending.playbackScope != currentPlaybackSourceContextScope()
        {
            pendingStartupPlayURLTrace = nil
        }
        if historyGateElapsedMs>0{Self.recordStartupHistoryGateElapsed(historyGateElapsedMs,for:self)}
        let adoptAt = CACurrentMediaTime()
        currentPlayURLData=data
        currentPlayURLContextScope=cacheOwner?.context.playbackScope ?? capturedContextScope
        applyVideoListenAudioVariants(from: data)
        lastPlayURLSource = source
        if source == "network" { startupTapCacheDisposition="miss" }
        else if source != "pendingCache" && source != "playableCache" && source != "cache" {
            startupTapCacheDisposition="unknown"
        }
        if !skipsHistoryResumeCheck, cid != nil { playURLElapsedMilliseconds=cachedPlayURLElapsed }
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
            return .failed
        }
        if let selectedVariant,confirmedFreshAudio || freshAudioCompatibility {
            let key=currentNoDeclaredCandidatesAttemptKey(cid:cid)
            if confirmedFreshAudio {
                noDeclaredCandidatesAttemptOwner.markFreshExactAudio(for:key,scope:currentPlaybackSourceContextScope(),variant:selectedVariant,
                    initialPrevious:PlaybackRecoveryLoad.request?.confirmedAudioExhaustionVariant?.audioStream,
                    initialReceipt:PlaybackRecoveryLoad.request?.audioExhaustionReceipt)
            } else {
                guard let request=PlaybackRecoveryLoad.request,let previous=request.confirmedAudioExhaustionVariant,
                      let receipt=request.audioExhaustionReceipt,
                      noDeclaredCandidatesAttemptOwner.markFreshAudioCompatibility(for:key,scope:currentPlaybackSourceContextScope(),
                        previous:previous,variant:selectedVariant,receipt:receipt) else {
                    playURLState = .failed(DASHAudioRecovery.exhausted)
                    playbackFallbackMessage=DASHAudioRecovery.exhausted
                    return .failed
                }
                recordSelectedAudioCompatibility(selectedVariant,reason:freshAudioCompatibilityReason)
            }
        }
        playVariants = variants
        selectedPlayVariant = selectedVariant
        let traceScope = cacheOwner?.context.playbackScope ?? capturedContextScope ?? currentPlaybackSourceContextScope()
        stagePendingStartupPlayURLTrace(
            bvid: bvid,
            cid: cid,
            loadID: loadOwner?.loadID,
            loadStartedAt: applyLoadStartedAt,
            playURLGeneration: applyGeneration,
            playbackScope: traceScope,
            isCandidateCommit: true
        ) { tapAt in
            if let candidateTrace {
                return candidateTrace.committedFields(tapAt: tapAt, variantSelectAt: afterVariantSelection, adoptAt: adoptAt)
            }
            return StartupPlayURLCandidateTrace.fallbackFields(tapAt: tapAt, variantSelectAt: afterVariantSelection, adoptAt: adoptAt)
        }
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
        PlayerMetricsLog.record(
            .manifestStage, metricsID: bvid,
            message:
                "urlPlayerApply historyGate=\(Int((afterHistoryGate - applyStageStart) * 1000))ms variants=\(Int((afterVariantSelection - afterHistoryGate) * 1000))ms source=\(source)"
        )
        let resumeTime = consumePendingPlaybackHistoryResumeTime(for: cid)
        if prefersLocalHLSWarmup {
            scheduleSelectedStartupPackageWarmupAfterFirstFrame(selectedVariant, cid: cid, page: page)
            scheduleHistoryResumeWarmupInBackgroundIfNeeded(
                selectedVariant, cid: cid, page: page, resumeTime: resumeTime)
        }
        let foregroundGrant: SharedForegroundStartupGrant? = {
            guard let owner = loadOwner, ownsCommittedPlayURL(owner), let cid,
                  let receipt = playbackOptions.foregroundLinkReceipt else { return nil }
            let foreground = !hasEvictedNavigationPage && !isPlaybackInvalidatedForNavigation
                && PlaybackRecoveryLoad.request == nil && playbackOptions.initialSelectedPageCID == cid
                && (resumeTime ?? 0) <= 0.25 && currentPlaybackIntent()
            return receipt.take(owner: startupDiagnosticsOwnerID, loadID: owner.loadID,
                bvid: bvid, cid: cid, entry: owner.entryIntent,
                cacheMiss: source == "network" && cacheOwner == nil, foreground: foreground,
                currentScope: api.foregroundLinkScope(),
                requestedQuality:owner.context.preferredQuality
                    ?? api.requestSnapshot(purpose:.playback).effectivePreferredVideoQuality
                    ?? LibraryStore.defaultPreferredVideoQuality,
                transportOwnerID:foregroundTransportOwnerID,response: data.audioRecoveryLaneOrigin)
        }()
        applyPlayerForLoadedPlayURL(resumeTime:resumeTime, foregroundGrant: foregroundGrant)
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
        didCommitManifest = true
        return .applied
    }
    private func scheduleSelectedStartupPackageWarmupBeforeFirstFrame(
        _ variant: PlayVariant?, targetVariant: PlayVariant?, cid: Int?, page: Int?,
        cacheOwner: VideoDetailCachePlaybackOwner?,validate: @MainActor () async -> Bool
    ) async -> Bool {
        guard currentPrefersLocalHLSWarmup, !isPlaybackInvalidatedForNavigation, let cid, let variant,
            variant.isPlayable, !variant.isProgressiveFastStart
        else { return await validate() }
        let bvid = detail.bvid
        let result:VideoStartupPackageWarmupWaitResult
        if let cacheOwner {
            result=await VideoPreloadCenter.shared.waitForOwnedStartupPackageWarmup(receipt:cacheOwner.receipt,variant:variant,
                bvid:bvid,cid:cid,page:page,preferredQuality:variant.quality,targetPreferredQuality:targetVariant?.quality ?? variant.quality,
                cdnPreference:libraryStore.effectivePlaybackCDNPreference,timeout:0)
        } else {
            result=await VideoPreloadCenter.shared.prebuildStartupPackageAndWait(
                variant:variant,targetVariant:targetVariant,bvid:bvid,cid:cid,page:page,
                durationHint:detail.duration.map(TimeInterval.init),cdnPreference:libraryStore.effectivePlaybackCDNPreference,timeout:0)
        }
        guard await validate() else{return false}
        // A cache transaction must not consume shared warmup trace state
        // before it has committed; the regular cold path keeps its metrics.
        let trace = cacheOwner==nil ? await VideoPreloadCenter.shared.takeRelatedStartupPackageWarmupTrace(for:bvid) : nil
        guard await validate() else{return false}
        if let trace {
            PlayerMetricsLog.record(
                .manifestStage, metricsID: bvid, title: detail.title,
                message: RelatedPlaybackStartupPackageWarmupPolicy.diagnosticMessage(
                    event: "consumed", targetBVID: bvid, result: trace.disposition.rawValue,
                    packageState: result.rawValue, leadMilliseconds: trace.leadMilliseconds()))
        }
        PlayerMetricsLog.record(
            .manifestStage, metricsID: bvid, title: detail.title,
            message: "startupWarmEarly=\(result.rawValue) q\(variant.quality)")
        return true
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
        _ selectedVariant: PlayVariant?, targetVariant: PlayVariant?, cid: Int?, page: Int?, source: String,
        cacheOwner: VideoDetailCachePlaybackOwner?,validate: @MainActor () async -> Bool
    ) async -> Bool {
        guard currentPrefersLocalHLSWarmup, stablePlayerViewModel == nil, !isPlaybackInvalidatedForNavigation,
            let cid, let selectedVariant, selectedVariant.isPlayable
        else { return await validate() }
        let bvid = detail.bvid
        let startedAt = CACurrentMediaTime()
        let normalBudget =
            source.localizedCaseInsensitiveContains("cache")
            ? Self.cachedPlayURLStartupPackageWarmupPlayerCreationWait : Self.coldStartPackageWarmupPlayerCreationWait
        let timeout = AVPlayerStartupPathOptimizationExperiment.playerCreationWarmupWait(normalBudget: normalBudget)
        let result:VideoStartupPackageWarmupWaitResult
        if let cacheOwner {
            result=await VideoPreloadCenter.shared.waitForOwnedStartupPackageWarmup(receipt:cacheOwner.receipt,variant:selectedVariant,
                bvid:bvid,cid:cid,page:page,preferredQuality:selectedVariant.quality,targetPreferredQuality:targetVariant?.quality ?? selectedVariant.quality,
                cdnPreference:libraryStore.effectivePlaybackCDNPreference,timeout:timeout)
        } else {
            result=await VideoPreloadCenter.shared.prebuildStartupPackageAndWait(
                variant:selectedVariant,targetVariant:targetVariant,bvid:bvid,cid:cid,page:page,
                durationHint:detail.duration.map(TimeInterval.init),cdnPreference:libraryStore.effectivePlaybackCDNPreference,timeout:timeout)
        }
        let elapsedMs = Int(PlayerMetricsLog.elapsedMilliseconds(since: startedAt).rounded())
        guard await validate() else{return false}
        let codec = selectedVariant.codec?.replacingOccurrences(of: " ", with: "_") ?? "-"
        PlayerMetricsLog.record(
            .manifestStage, metricsID: bvid,
            message:
                "startupWarmWait=\(result.rawValue) mode=immediateCreate \(elapsedMs)ms budget=\(Int((timeout * 1000).rounded()))ms codec=\(codec)"
        )
        return true
    }
    static func playbackProbeURLs(for variant: PlayVariant?) -> [URL] {
        SharedCDNPlaybackProbeCandidates.urls(for: variant)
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
    private func playURLLoadedMessage(source: String, data: PlayURLData, note: String? = nil, error: Error? = nil,
        precomputedConfiguredVariants: [PlayVariant]? = nil)
        -> String
    {
        let playable = (precomputedConfiguredVariants ?? playVariants(from: data)).filter(\.isPlayable)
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
        cid: Int, page: Int?, startupTraceID: String,
        relatedClickContext: PlayerMetricsLog.RelatedCandidateClickContext?,
        loadOwner: PlayURLLoadOwner, scopeToken: VideoPreloadCenter.ScopeToken,
        cdnPreference: PlaybackCDNPreference,
        discardIfScopeChanged: @MainActor (PlaybackSourceContextScope?, Int) async -> Bool,
        restartIfPageHydrated: @MainActor (Int) async -> Bool
    ) async -> String {
        let bvid = loadOwner.bvid
        guard ownsPlayURLLoad(loadOwner) else { return "bvid=\(bvid) noDeclaredCandidates stale" }
        var expectedGeneration = loadOwner.generation
        let initialKey = syncNoDeclaredCandidatesAttemptKey(cid: cid)
        let outcome = await MPVNoDeclaredCandidatesRefreshExecutor.execute(
            owner: noDeclaredCandidatesAttemptOwner,
            key: initialKey,
            currentKey: { [self] in self.currentNoDeclaredCandidatesAttemptKey(cid: cid) },
            invalidateCaches: { [self] in
                guard ownsPlayURLLoad(loadOwner.replacingGeneration(expectedGeneration)) else { return }
                await PlayURLCache.shared.invalidate(bvid: bvid, cid: cid)
                guard ownsPlayURLLoad(loadOwner.replacingGeneration(expectedGeneration)) else { return }
                await VideoPreloadCenter.shared.invalidatePlayURLCache(for: bvid, cid: cid)
                guard ownsPlayURLLoad(loadOwner.replacingGeneration(expectedGeneration)) else { return }
                await self.api.clearCachedPlayURLFailures(bvid: bvid, cid: cid)
                guard ownsPlayURLLoad(loadOwner.replacingGeneration(expectedGeneration)) else { return }
                self.cancelStartupPlayURLTask()
                expectedGeneration = startupPlayURLGeneration
            },
            fetch: { [self] () async throws -> ScopedPlayURLPayload in
                try await requestScopedPlayURL(owner: loadOwner.replacingGeneration(expectedGeneration),
                    scopeToken: scopeToken, timeout: playURLRecoveryTimeoutNanoseconds,
                    didAdmit: { expectedGeneration = $0 })
            },
            isPlayable: { [self] payload in self.isPlayablePlayURLData(payload.data) })

        switch outcome {
        case .refreshed(let payload, let consumedKey):
            if await restartIfPageHydrated(payload.owner.generation) {
                return "bvid=\(bvid) noDeclaredCandidates page hydrated"
            }
            if await discardIfScopeChanged(payload.owner.context.playbackScope, payload.owner.generation) {
                return "bvid=\(bvid) noDeclaredCandidates scope changed"
            }
            guard ownsPlayURLLoad(payload.owner),
                  noDeclaredCandidatesAttemptOwner.activeKey == consumedKey,
                  currentNoDeclaredCandidatesAttemptKey(cid: cid) == consumedKey
            else {
                return "bvid=\(bvid) noDeclaredCandidates stale"
            }
            let networkResolvedAt = CACurrentMediaTime()
            recordPlayURLResolution(payload.data, bvid: bvid, source: "network")
            capturePendingStartupAPIReady(
                bvid: bvid,
                cid: cid,
                loadStartedAt: payload.owner.context.loadStartedAt,
                playURLGeneration: payload.owner.generation,
                source: "network",
                cacheDisposition: "miss",
                at: networkResolvedAt)
            let networkResolvedElapsed = elapsedMilliseconds(since: playURLLoadStartTime)
            let historyGateStart = CACurrentMediaTime()
            let redirected = await prepareHistoryResumeBeforeApplyingPlayURL(
                payload.data, cid: cid, allowsCIDRedirect: payload.owner.entryIntent.allowsHistoryCIDRedirect)
            let historyGateElapsedMs = max(0, Int(((CACurrentMediaTime() - historyGateStart) * 1_000).rounded()))
            guard !Task.isCancelled, !isPlaybackInvalidatedForNavigation, isCurrentRecoveryLoad,
                  playURLLoadCoordinator.owns(loadOwner.loadID, entryIntent: loadOwner.entryIntent),
                  startupPlayURLGeneration == payload.owner.generation,
                  detail.bvid == bvid, playURLLoadStartTime == loadOwner.context.loadStartedAt
            else {
                return "bvid=\(bvid) noDeclaredCandidates stale"
            }
            if redirected {
                pendingStartupPlayURLTrace = nil
                if restoreOriginalCIDAfterStaleHistoryRedirect(payload.owner) {
                    if !(await restartIfPageHydrated(payload.owner.generation)) {
                        _ = await discardIfScopeChanged(payload.owner.context.playbackScope, payload.owner.generation)
                    }
                    return "bvid=\(bvid) noDeclaredCandidates stale history"
                }
                guard noDeclaredCandidatesAttemptOwner.activeKey == consumedKey else {
                    return "bvid=\(bvid) noDeclaredCandidates stale"
                }
                recordPlayURLApplyOutcome(.redirected, owner: payload.owner, source: "network")
                await loadPlayURL(entryIntent: .historyContinuation, startupTraceID: startupTraceID, relatedClickContext: relatedClickContext,
                    continuingLoadID: loadOwner.loadID)
                return "bvid=\(bvid) history cid"
            }
            if await restartIfPageHydrated(payload.owner.generation) {
                return "bvid=\(bvid) noDeclaredCandidates page hydrated"
            }
            if await discardIfScopeChanged(payload.owner.context.playbackScope, payload.owner.generation) {
                return "bvid=\(bvid) noDeclaredCandidates scope changed"
            }
            guard ownsPlayURLLoad(payload.owner),
                  isCurrentPlaybackContext(bvid: bvid, cid: cid, page: page),
                  currentNoDeclaredCandidatesAttemptKey(cid: cid) == consumedKey
            else {
                return "bvid=\(bvid) noDeclaredCandidates stale"
            }
            playURLElapsedMilliseconds = networkResolvedElapsed
            if historyGateElapsedMs > 0 {
                Self.recordStartupHistoryGateElapsed(historyGateElapsedMs, for: self)
            }
            switch await applyNetworkPlayURLData(payload, cdnPreference: cdnPreference)
            {
            case .applied:
                return "bvid=\(bvid) noDeclaredCandidates applied"
            case .redirected:
                return "bvid=\(bvid) history cid"
            case .failed:
                return "bvid=\(bvid) noDeclaredCandidates unplayable"
            case .discarded:
                if await restartIfPageHydrated(payload.owner.generation) {
                    return "bvid=\(bvid) noDeclaredCandidates page hydrated"
                }
                if await discardIfScopeChanged(payload.owner.context.playbackScope, payload.owner.generation) {
                    return "bvid=\(bvid) noDeclaredCandidates scope changed"
                }
                return "bvid=\(bvid) noDeclaredCandidates discarded"
            }
        case .exhausted(let terminalError):
            if await restartIfPageHydrated(expectedGeneration) {
                return "bvid=\(bvid) noDeclaredCandidates page hydrated"
            }
            if await discardIfScopeChanged(loadOwner.context.playbackScope, expectedGeneration) {
                return "bvid=\(bvid) noDeclaredCandidates scope changed"
            }
            guard ownsPlayURLLoad(loadOwner.replacingGeneration(expectedGeneration)) else { return "bvid=\(bvid) noDeclaredCandidates stale" }
            PlayerMetricsLog.record(
                .manifestStage, metricsID: bvid, title: detail.title,
                message: "noDeclaredCandidates state=exhausted cid=\(cid)")
            resetPlayURLStateForFailure(terminalError.localizedDescription)
            playbackFallbackMessage = terminalError.localizedDescription
            return "bvid=\(bvid) noDeclaredCandidates exhausted"
        case .cancelled:
            if await restartIfPageHydrated(expectedGeneration) {
                return "bvid=\(bvid) noDeclaredCandidates page hydrated"
            }
            _ = await discardIfScopeChanged(loadOwner.context.playbackScope, expectedGeneration)
            return "bvid=\(bvid) noDeclaredCandidates cancelled"
        case .failed(let refreshError):
            if SharedFullPlayURLFallbackTransaction.serviceDenial(refreshError) != nil {
                let owner=loadOwner.replacingGeneration(expectedGeneration)
                return await retainServiceDenialCachedCandidate(refreshError,owner:owner,scopeToken:scopeToken,deferredPlayableFallback:nil)
                    ?? finishServiceDenial(refreshError,owner:owner) ?? "service denied"
            }
            if await restartIfPageHydrated(expectedGeneration) {
                return "bvid=\(bvid) noDeclaredCandidates page hydrated"
            }
            if await discardIfScopeChanged(loadOwner.context.playbackScope, expectedGeneration) {
                return "bvid=\(bvid) noDeclaredCandidates scope changed"
            }
            guard ownsPlayURLLoad(loadOwner.replacingGeneration(expectedGeneration)) else { return "bvid=\(bvid) noDeclaredCandidates stale" }
            resetPlayURLStateForFailure(refreshError.localizedDescription)
            return "bvid=\(bvid) noDeclaredCandidates failed \(refreshError.localizedDescription)"
        }
    }
    private func handlePlayURLLoadingError(
        _ error: Error, owner: PlayURLLoadOwner, scopeToken:VideoPreloadCenter.ScopeToken,
        cdnPreference: PlaybackCDNPreference,
        deferredPlayableFallback:VideoDetailPlayURLFallback?,
        discardIfScopeChanged: @MainActor (PlaybackSourceContextScope?, Int) async -> Bool,
        restartIfPageHydrated: @MainActor (Int) async -> Bool
    ) async -> String {
        let loadBVID = owner.bvid
        let cid = owner.cid, page = owner.page, cacheContext = owner.context
        if Task.isCancelled || Self.isExpectedPlayURLCancellation(error) { return "bvid=\(loadBVID) cancelled" }
        guard ownsPlayURLLoad(owner) else { return "bvid=\(loadBVID) invalidated" }
        if let noCandidatesError = error as? MPVNoDeclaredCandidatesError {
            if noCandidatesError == .cancelled { return "bvid=\(loadBVID) noDeclaredCandidates cancelled" }
            resetPlayURLStateForFailure(noCandidatesError.localizedDescription)
            playbackFallbackMessage = noCandidatesError.localizedDescription
            return "bvid=\(loadBVID) noDeclaredCandidates exhausted"
        }
        if owner.entryIntent.allowsNetworkFailureCacheFallback, ownsPlayURLLoad(owner), cacheContext.matches(scopeToken) {
            if let fallback=deferredPlayableFallback,
               let data=await VideoPreloadCenter.shared.reopenStartupPlayURL(fallback.owner.receipt,
                   expected:.init(bvid:loadBVID,cid:cid,page:page)),isPlayablePlayURLData(data),
               let handled=await applyPlayableFallbackPlayURLData(data,error:error,cid:cid,page:page,source:fallback.source,
                   note:"networkFailureDeferredCache",signpostMessage:"bvid=\(loadBVID) deferred cache after failure",cacheOwner:fallback.owner,loadOwner:owner){return handled}
            if ownsPlayURLLoad(owner),
               let stale=await VideoPreloadCenter.shared.ownedCachedPlayablePlayURL(for:loadBVID,cid:cid,page:page,preferredQuality:nil,scopeToken:scopeToken),isPlayablePlayURLData(stale.data),
               let handled=await applyPlayableFallbackPlayURLData(stale.data,error:error,cid:cid,page:page,source:"stalePlayableCacheAfterNetworkFailure",
                   note:"networkFailureStaleCache",playbackFallbackMessage:"播放地址接口临时失败，已使用上次可播放线路",signpostMessage:"bvid=\(loadBVID) stale playable cache after failure",
                   cacheOwner:.init(receipt:stale.receipt,context:cacheContext),loadOwner:owner){return handled}
            if ownsPlayURLLoad(owner),
               let memory=await api.cachedPlayablePlayURLFallback(bvid:loadBVID,cid:cid),isPlayablePlayURLData(memory),
               let handled=await applyPlayableFallbackPlayURLData(memory,error:error,cid:cid,page:page,source:"memoryPlayableCacheAfterNetworkFailure",
                   note:"networkFailureMemoryCache",playbackFallbackMessage:"播放地址接口临时失败，已使用内存可播放线路",signpostMessage:"bvid=\(loadBVID) memory playable cache after failure",loadOwner:owner){return handled}
        }
        if await restartIfPageHydrated(owner.generation) { return "bvid=\(loadBVID) page hydrated" }
        if await discardIfScopeChanged(owner.context.playbackScope, owner.generation) { return "bvid=\(loadBVID) scope changed" }
        guard ownsPlayURLLoad(owner) else { return "bvid=\(loadBVID) recovery discarded" }
        let terminalOwner: PlayURLLoadOwner
        switch await recoverPlayURLAfterFailure(
            error, owner: owner, scopeToken: scopeToken, cdnPreference: cdnPreference,
            discardIfScopeChanged: discardIfScopeChanged, restartIfPageHydrated: restartIfPageHydrated)
        {
        case .serviceDenied:
            return "bvid=\(loadBVID) service denied during recovery"
        case .recovered:
            return "bvid=\(loadBVID) recovered after failure"
        case .discarded:
            return "bvid=\(loadBVID) recovery discarded"
        case .failed(let failedOwner):
            terminalOwner = failedOwner
        }
        guard ownsPlayURLLoad(terminalOwner) else { return "bvid=\(loadBVID) superseded error" }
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
        return "bvid=\(loadBVID) failed \(error.localizedDescription)"
    }
    private func applyPlayableFallbackPlayURLData(
        _ data: PlayURLData, error: Error, cid: Int, page: Int?, source: String, note: String,
        playbackFallbackMessage message:String?=nil,signpostMessage:String,cacheOwner:VideoDetailCachePlaybackOwner?=nil,
        loadOwner:PlayURLLoadOwner
    ) async -> String? {
        guard ownsPlayURLLoad(loadOwner) else{return nil}
        let applyResult = await applyPlayURLDataResult(data, cid: cid, page: page, source: source,
            cacheOwner: cacheOwner,
            requiredCacheContext: loadOwner.context, loadOwner: loadOwner, resolutionNote: note, resolutionError: error)
        if applyResult != .redirected {
            recordPlayURLApplyOutcome(applyResult, owner: loadOwner, source: source)
        }
        switch applyResult {
        case .applied:
            if let message, ownsCommittedPlayURL(loadOwner) { playbackFallbackMessage = message }
            return signpostMessage
        case .redirected:
            return "bvid=\(detail.bvid) history cid"
        case .failed:
            return "bvid=\(detail.bvid) fallback unplayable"
        case .discarded:
            return nil
        }
    }
    private func hasLocalServiceDenialHistoryGate(cid:Int) -> Bool {
        stablePlayerViewModel != nil || !playbackOptions.resumesPlaybackHistory
            || VideoDetailPlaybackHistorySelectionPolicy.preservesManualPage(
                manuallySelectedCID:manuallySelectedPageCID,currentCID:cid)
    }
    /// Only an existing, entry-intent-permitted receipt may satisfy the same
    /// load after a service denial. Skip the history gate (it can request a new
    /// manifest for a redirected CID) and never reopen/recover from the network.
    private func retainServiceDenialCachedCandidate(_ error:Error,owner:PlayURLLoadOwner,
        scopeToken:VideoPreloadCenter.ScopeToken,deferredPlayableFallback:VideoDetailPlayURLFallback?) async -> String? {
        guard SharedFullPlayURLFallbackTransaction.serviceDenial(error) != nil,ownsPlayURLLoad(owner),
              owner.context.matches(scopeToken) else {return nil}
        // The existing history gate is guaranteed local in these cases only.
        // Never change resume semantics or start history/manifest work on denial.
        guard hasLocalServiceDenialHistoryGate(cid:owner.cid) else {return nil}
        let identity = StartupPlayURLLookupIdentity(bvid:owner.bvid,cid:owner.cid,page:owner.page)
        func apply(_ data:PlayURLData,cacheOwner:VideoDetailCachePlaybackOwner?,source:String) async -> String? {
            guard ownsPlayURLLoad(owner),isPlayablePlayURLData(data) else{return nil}
            let result = await applyPlayURLDataResult(data,cid:owner.cid,page:owner.page,source:source,
                capturedContextScope:owner.context.playbackScope,cacheOwner:cacheOwner,requiredCacheContext:owner.context,
                loadOwner:owner,resolutionNote:"serviceDenialCachedCandidate",resolutionError:error)
            if result != .redirected {recordPlayURLApplyOutcome(result,owner:owner,source:source)}
            guard result == .applied else{return nil}
            if ownsCommittedPlayURL(owner){playbackFallbackMessage="播放接口暂时受限，已使用缓存线路"}
            return "bvid=\(owner.bvid) cached candidate after service denial"
        }
        if let held=error as? SharedFullPlayURLFallbackTransaction.ServiceDeniedWithCandidate,
           let handled=await apply(held.candidate,cacheOwner:nil,source:"networkCandidateAfterServiceDenial"){return handled}
        guard owner.entryIntent.allowsNetworkFailureCacheFallback else{return nil}
        if let fallback=deferredPlayableFallback,
           let data=await VideoPreloadCenter.shared.reopenStartupPlayURL(fallback.owner.receipt,expected:identity),
           let handled=await apply(data,cacheOwner:fallback.owner,source:fallback.source){return handled}
        if ownsPlayURLLoad(owner),
           let stale=await VideoPreloadCenter.shared.ownedCachedPlayablePlayURL(for:owner.bvid,cid:owner.cid,
                page:owner.page,preferredQuality:nil,scopeToken:scopeToken),
           let handled=await apply(stale.data,cacheOwner:.init(receipt:stale.receipt,context:owner.context),
                source:"stalePlayableCacheAfterServiceDenial"){return handled}
        return nil
    }
    /// Do not let page hydration, cache eviction, or an additional network recovery
    /// turn a final service denial into another request. A retired load has no UI rights.
    private func finishServiceDenial(_ error: Error, owner: PlayURLLoadOwner) -> String? {
        guard let denial = SharedFullPlayURLFallbackTransaction.serviceDenial(error) else { return nil }
        guard !Task.isCancelled, !isPlaybackInvalidatedForNavigation, isCurrentRecoveryLoad,
              playURLLoadCoordinator.owns(owner.loadID, entryIntent: owner.entryIntent),
              startupPlayURLGeneration == owner.generation, playURLLoadStartTime == owner.context.loadStartedAt,
              detail.bvid == owner.bvid, selectedCID == owner.cid else { return "service denied, superseded" }
        // The same owner can gain a page mapping while the request is in flight.
        // Do not bind a URL from the old mapping; only complete the pending UI.
        if currentCacheApplyContext() != owner.context {
            resetPlayURLStateForFailure("播放环境或账号已变更，请重试")
        } else {
            resetPlayURLStateForFailure(denial.localizedDescription)
            playbackFallbackMessage = "播放接口被临时限制，请稍后重试"
        }
        PlayerMetricsLog.record(.network, metricsID: owner.bvid, title: detail.title,
            message: "service denied, no automatic retry: \(denial.localizedDescription)")
        return "bvid=\(owner.bvid) service denied"
    }
    private func recoverPlayURLAfterFailure(
        _ error: Error, owner: PlayURLLoadOwner, scopeToken: VideoPreloadCenter.ScopeToken,
        cdnPreference: PlaybackCDNPreference,
        discardIfScopeChanged: @MainActor (PlaybackSourceContextScope?, Int) async -> Bool,
        restartIfPageHydrated: @MainActor (Int) async -> Bool
    ) async -> PlayURLRecoveryOutcome {
        let loadBVID = owner.bvid
        let cid = owner.cid, page = owner.page
        var expectedGeneration = owner.generation
        func stillOwnsRecovery() -> Bool { ownsPlayURLLoad(owner.replacingGeneration(expectedGeneration)) }
        func checkInterrupted(_ generation: Int) async -> Bool {
            if await restartIfPageHydrated(generation) { return true }
            return await discardIfScopeChanged(owner.context.playbackScope, generation)
        }
        guard stillOwnsRecovery() else { return .discarded }
        if isMPVAutoDeclaredMode,
           noDeclaredCandidatesAttemptOwner.hasSpent(for: currentNoDeclaredCandidatesAttemptKey(cid: cid))
        {
            return .failed(owner.replacingGeneration(expectedGeneration))
        }
        let message = error.localizedDescription
        PlayerMetricsLog.record(
            .network, metricsID: loadBVID, title: detail.title, message: "retry after failure \(message)")
        await PlayURLCache.shared.invalidate(bvid: loadBVID, cid: cid)
        if await checkInterrupted(expectedGeneration) { return .discarded }
        guard stillOwnsRecovery() else { return .discarded }
        await VideoPreloadCenter.shared.invalidatePlayURLCache(for: loadBVID, cid: cid)
        if await checkInterrupted(expectedGeneration) { return .discarded }
        guard stillOwnsRecovery() else { return .discarded }
        await api.clearCachedPlayURLFailures(bvid: loadBVID, cid: cid)
        if await checkInterrupted(expectedGeneration) { return .discarded }
        guard stillOwnsRecovery() else { return .discarded }
        cancelStartupPlayURLTask()
        expectedGeneration = startupPlayURLGeneration
        do {
            let payload = try await requestScopedPlayURL(owner: owner.replacingGeneration(expectedGeneration),
                scopeToken: scopeToken, timeout: playURLRecoveryTimeoutNanoseconds,
                didAdmit: { expectedGeneration = $0 })
            if await checkInterrupted(payload.owner.generation) { return .discarded }
            guard stillOwnsRecovery(), payload.owner.generation == expectedGeneration else { return .discarded }
            switch await applyRecoveredPlayURLData(payload, source: "startupRecovery", cdnPreference: cdnPreference)
            {
            case .applied, .redirected:
                return .recovered
            case .failed:
                guard stillOwnsRecovery() else { return .discarded }
            case .discarded:
                if await checkInterrupted(payload.owner.generation) { return .discarded }
                guard stillOwnsRecovery() else { return .discarded }
            }
            if isMPVAutoDeclaredMode, !isPlayablePlayURLData(payload.data),
               !isCodecFilteredOutInMPVAutoMode(payload.data)
            {
                _ = noDeclaredCandidatesAttemptOwner.consumeRefresh(
                    for: currentNoDeclaredCandidatesAttemptKey(cid: cid))
                return .failed(owner.replacingGeneration(expectedGeneration))
            }
        } catch {
            if SharedFullPlayURLFallbackTransaction.serviceDenial(error) != nil {
                let current=owner.replacingGeneration(expectedGeneration)
                if await retainServiceDenialCachedCandidate(error,owner:current,scopeToken:scopeToken,deferredPlayableFallback:nil) != nil {
                    return .recovered
                }
                _=finishServiceDenial(error,owner:current)
                return .serviceDenied
            }
            if await checkInterrupted(expectedGeneration) { return .discarded }
            guard stillOwnsRecovery(), !Self.isExpectedPlayURLCancellation(error) else { return .discarded }
            PlayerMetricsLog.record(
                .failed, metricsID: loadBVID, title: detail.title,
                message: "startupPlayURLRecovery failed \(error.localizedDescription)")
        }
        if await checkInterrupted(expectedGeneration) { return .discarded }
        guard stillOwnsRecovery() else { return .discarded }
        await api.clearCachedPlayURLFailures(bvid: loadBVID, cid: cid)
        if await checkInterrupted(expectedGeneration) { return .discarded }
        guard stillOwnsRecovery() else { return .discarded }
        cancelStartupPlayURLTask()
        expectedGeneration = startupPlayURLGeneration
        do {
            let fullGeneration = expectedGeneration
            let pgc = detail.isPGCEpisode, seasonID = detail.pgcSeasonID, episodeID = detail.pgcEpisodeID
            let requestedQuality = owner.context.preferredQuality
            let fullData = try await fetchPlayURLWithTimeout(timeout: playURLFullRecoveryTimeoutNanoseconds) { [self] in
                guard ownsPlayURLLoad(owner.replacingGeneration(fullGeneration)) else { throw CancellationError() }
                if pgc {
                    return try await api.fetchPgcPlayURL(
                        bvid: loadBVID, cid: cid, seasonID: seasonID, epID: episodeID,
                        preferredQuality: requestedQuality)
                }
                return try await api.fetchPlayURL(
                    bvid: loadBVID, cid: cid, page: page, preferredQuality: requestedQuality,
                    allowsWebpageFallback: allowsWebpageFallback(bvid: loadBVID, cid: cid),
                    preservesServiceDenialWithCandidate:true)
            }
            if await checkInterrupted(fullGeneration) { return .discarded }
            guard stillOwnsRecovery(), fullGeneration == expectedGeneration else { return .discarded }
            switch await applyRecoveredPlayURLData(
                .init(data: fullData, owner: owner.replacingGeneration(fullGeneration), scopeToken: scopeToken),
                source: "networkRecovery", cdnPreference: cdnPreference)
            {
            case .applied, .redirected:
                return .recovered
            case .failed:
                guard stillOwnsRecovery() else { return .discarded }
                throw BiliAPIError.emptyPlayURL
            case .discarded:
                if await checkInterrupted(fullGeneration) { return .discarded }
                guard stillOwnsRecovery() else { return .discarded }
                throw BiliAPIError.emptyPlayURL
            }
        } catch {
            if SharedFullPlayURLFallbackTransaction.serviceDenial(error) != nil {
                let current=owner.replacingGeneration(expectedGeneration)
                if await retainServiceDenialCachedCandidate(error,owner:current,scopeToken:scopeToken,deferredPlayableFallback:nil) != nil {
                    return .recovered
                }
                _=finishServiceDenial(error,owner:current)
                return .serviceDenied
            }
            if await checkInterrupted(expectedGeneration) { return .discarded }
            guard stillOwnsRecovery(), !Self.isExpectedPlayURLCancellation(error) else { return .discarded }
            PlayerMetricsLog.record(
                .failed, metricsID: loadBVID, title: detail.title,
                message: "playURLRecovery failed \(error.localizedDescription)")
            return .failed(owner.replacingGeneration(expectedGeneration))
        }
    }
    private func applyRecoveredPlayURLData(
        _ payload: ScopedPlayURLPayload, source: String, cdnPreference: PlaybackCDNPreference
    ) async -> PlayURLApplyResult {
        let owner = payload.owner, data = payload.data
        guard ownsPlayURLLoad(owner) else { return .discarded }
        guard isPlayablePlayURLData(data) else { return .failed }
        let result = await applyPlayURLDataResult(data, cid: owner.cid, page: owner.page, source: source,
            capturedContextScope: owner.context.playbackScope, loadOwner: owner, resolutionNote: "recovered")
        if result != .redirected { recordPlayURLApplyOutcome(result, owner: owner, source: source) }
        if result == .applied {
            storeVerifiedPlayURLInPreloadCenter(payload, cdnPreference: cdnPreference)
        }
        return result
    }
    private func requestScopedPlayURL(
        owner: PlayURLLoadOwner, scopeToken: VideoPreloadCenter.ScopeToken, timeout: UInt64,
        useDirectDeadline: Bool = false, didAdmit: @escaping @MainActor (Int) -> Void
    ) async throws -> ScopedPlayURLPayload {
        var generation = owner.generation
        do {
            if useDirectDeadline {
                // Register and fence the one real foreground owner directly.
                // The old wrapper created a second MainActor task only to wait
                // for this task. Recovery/manual requests retain the old path.
                return try await startupPlayURLWithOwnerScope(owner: owner, scopeToken: scopeToken,
                    timeout: timeout, didAdmit: { generation = $0; didAdmit($0) })
            }
            return try await fetchPlayURLWithTimeout(timeout: timeout) { [self] in
                try await startupPlayURLWithOwnerScope(owner: owner, scopeToken: scopeToken,
                    timeout: nil, didAdmit: { generation = $0; didAdmit($0) })
            }
        } catch {
            if let timeoutError = error as? VideoDetailLoadTimeoutError, case .playURL = timeoutError,
                ownsPlayURLLoad(owner.replacingGeneration(generation))
            {
                cancelStartupPlayURLTask()
                didAdmit(startupPlayURLGeneration)
            }
            throw error
        }
    }
    func fetchStartupPlayURL(bvid: String, cid: Int, page: Int?, requestLease: StartupPlayURLRequestLease? = nil)
        async throws -> PlayURLData
    {
        if detail.isPGCEpisode {
            return try await api.fetchPgcPlayURL(
                bvid: bvid, cid: cid, seasonID: detail.pgcSeasonID, epID: detail.pgcEpisodeID,
                preferredQuality: adaptiveStartupPreferredQuality)
        }
        return try await api.fetchStartupPlayURL(
            bvid: bvid, cid: cid, page: page, preferredQuality: adaptiveStartupPreferredQuality,
            requestLease: requestLease, requestSource: .foreground,
            allowsWebpageFallback: allowsWebpageFallback(bvid: bvid, cid: cid))
    }
    func fetchPlayURLWithTimeout<Value: Sendable>(
        timeout: UInt64, operation: @escaping @MainActor @Sendable () async throws -> Value
    ) async throws -> Value {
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
        startupPlayURLRequest?.cancel()
        startupPlayURLRequest = nil
        advanceStartupPlayURLGeneration()
    }
    private func startupPlayURLWithOwnerScope(
        owner: PlayURLLoadOwner, scopeToken: VideoPreloadCenter.ScopeToken,
        timeout: UInt64?, didAdmit: @MainActor (Int) -> Void
    ) async throws -> ScopedPlayURLPayload {
        guard ownsPlayURLLoad(owner) else { throw CancellationError() }
        try Task.checkCancellation()
        let key = StartupPlayURLScopePolicy.taskKey(
            bvid: owner.bvid, cid: owner.cid, page: owner.page, preferredQuality: owner.context.preferredQuality,
            cachePlatform: libraryStore.playbackStreamSourcePreference.cachePlatform, scope: owner.context.playbackScope)
        if let request = startupPlayURLRequest, request.key == key, request.owner == owner {
            didAdmit(request.owner.generation)
            let data = try await waitForStartupPlayURLTask(request.task, requestLease: request.lease, timeout: timeout)
            guard ownsPlayURLLoad(request.owner), request.lease.isActive else { throw CancellationError() }
            return .init(data: data, owner: request.owner, scopeToken: scopeToken, httpTrace: request.traceContext?.snapshot(),
                foregroundTransportOwnerID:request.lease.ownerID)
        }
        startupPlayURLRequest?.cancel()
        let generation = advanceStartupPlayURLGeneration()
        let admittedOwner = owner.replacingGeneration(generation)
        didAdmit(generation)
        let lease = StartupPlayURLRequestLease()
        let traceContext = BiliPlayURLRequestTraceContext(bvid: admittedOwner.bvid, cid: admittedOwner.cid)
        let task = Task(priority: .userInitiated) { [weak self] in
            guard let self, self.ownsPlayURLLoad(admittedOwner), lease.isActive else { throw CancellationError() }
            let data = try await StartupPlayURLRequestLease.$foregroundTransportOwner.withValue(lease) {
                try await BiliPlayURLRequestTraceContext.$current.withValue(traceContext) {
                    try await self.fetchStartupPlayURL(
                        bvid: admittedOwner.bvid, cid: admittedOwner.cid, page: admittedOwner.page, requestLease: lease)
                }
            }
            try Task.checkCancellation()
            guard self.ownsPlayURLLoad(admittedOwner), lease.isActive else { throw CancellationError() }
            return data
        }
        startupPlayURLRequest = .init(task: task, key: key, owner: admittedOwner, lease: lease, traceContext: traceContext)
        var succeeded = false
        defer {
            if !succeeded {
                lease.invalidate()
                task.cancel()
            }
            if startupPlayURLRequest?.owner == admittedOwner { startupPlayURLRequest = nil }
        }
        let data = try await waitForStartupPlayURLTask(task, requestLease: lease, timeout: timeout)
        guard ownsPlayURLLoad(admittedOwner), lease.isActive else { throw CancellationError() }
        succeeded = true
        return .init(data: data, owner: admittedOwner, scopeToken: scopeToken, httpTrace: traceContext.snapshot(),
            foregroundTransportOwnerID:lease.ownerID)
    }
    private func waitForStartupPlayURLTask(_ task: Task<PlayURLData, Error>, requestLease: StartupPlayURLRequestLease?,
        timeout: UInt64?) async throws -> PlayURLData
    {
        try await withTaskCancellationHandler {
            guard let timeout else { return try await task.value }
            guard let result = try await PendingTaskDeadline.result(of: task, within: timeout) else {
                requestLease?.invalidate()
                task.cancel()
                throw VideoDetailLoadTimeoutError.playURL
            }
            return try result.get()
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
