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

nonisolated struct VideoDetailCacheApplyContext:Equatable,Sendable {
    let playbackScope:PlaybackSourceContextScope
    let preferredQuality:Int?
    let targetQuality:Int?
    let manuallySelected:Bool
    let manuallySelectedQuality:Int?
    let effectiveCDNKey,codecKey,networkProtocolKey:String
    let prefersBackupAudioURL:Bool
    let loadStartedAt:CFTimeInterval?
    func matches(_ receipt:StartupPlayURLCacheReceipt)->Bool {
        receipt.scope.accountScope==playbackScope.accountScope
            && receipt.scope.networkEpoch==playbackScope.networkGeneration
            && receipt.scope.cdnKey==effectiveCDNKey && receipt.scope.codecKey==codecKey
            && receipt.scope.prefersBackupAudioURL==prefersBackupAudioURL
            && receipt.scope.networkProtocolKey==networkProtocolKey
    }
}
nonisolated struct VideoDetailCachePlaybackOwner:Sendable {
    let receipt:StartupPlayURLCacheReceipt
    let context:VideoDetailCacheApplyContext
}
private typealias VideoDetailPlayURLFallback = (owner:VideoDetailCachePlaybackOwner,source:String,highestPlayableQuality:Int)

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
            skipsHistoryRedirect: skipsHistoryRedirect || evictedNavigationIntent != nil)
    }
    private func loadPlayURL(
        mode: VideoDetailPlayURLLoadMode, startupTraceID: String,
        relatedClickContext: PlayerMetricsLog.RelatedCandidateClickContext? = nil,
        skipsHistoryRedirect: Bool, pageHydrationRestartSpent: Bool = false, scopeRestartSpent: Bool = false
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
        let loadBVID = detail.bvid
        let cacheLookupGeneration=startupPlayURLGeneration
        func discardIfScopeChanged(_ capturedScope: PlaybackSourceContextScope?, generation: Int) async -> Bool {
            guard let capturedScope, capturedScope != currentPlaybackSourceContextScope() else { return false }
            guard playURLLoadStartTime == now, startupPlayURLGeneration == generation,
                  isCurrentRecoveryLoad, isCurrentPlaybackContext(bvid: loadBVID, cid: cid, page: pageNumber)
            else { return true }
            signpostMessage = "bvid=\(loadBVID) playback scope changed"
            guard !scopeRestartSpent else {
                playURLState = .idle
                return true
            }
            await loadPlayURL(mode: mode, startupTraceID: startupTraceID, relatedClickContext: relatedClickContext,
                skipsHistoryRedirect: skipsHistoryRedirect, pageHydrationRestartSpent: pageHydrationRestartSpent,
                scopeRestartSpent: true)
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
        let cacheContext=currentCacheApplyContext()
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
                cid:cid,page:pageNumber,mode:mode,scopeToken:preloadScopeToken,cacheContext:cacheContext,
                skipsHistoryRedirect: skipsHistoryRedirect, deferredFallback:&deferredPlayableFallback)
            {
                signpostMessage = cachedMessage
                return
            }
            guard playURLLoadStartTime==now,startupPlayURLGeneration==cacheLookupGeneration,
                  isCurrentPlaybackContext(bvid:loadBVID,cid:cid) else {
                signpostMessage="bvid=\(loadBVID) superseded cache load"
                return
            }
            if selectedPageNumber != pageNumber {
                signpostMessage="bvid=\(loadBVID) page hydrated before cold request"
                guard !pageHydrationRestartSpent else{
                    resetPlayURLStateForFailure("视频分P信息已变更，请重试")
                    return
                }
                await loadPlayURL(mode:mode,startupTraceID:startupTraceID,relatedClickContext:relatedClickContext,
                    skipsHistoryRedirect: skipsHistoryRedirect, pageHydrationRestartSpent: true,
                    scopeRestartSpent: scopeRestartSpent)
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
            guard playURLLoadStartTime == now, startupPlayURLGeneration == resolved.generation,
                  isCurrentPlaybackContext(bvid: loadBVID, cid: cid) else {
                signpostMessage="bvid=\(loadBVID) superseded network load"
                return
            }
            if selectedPageNumber != pageNumber {
                signpostMessage="bvid=\(loadBVID) page hydrated during cold request"
                guard !pageHydrationRestartSpent else{
                    resetPlayURLStateForFailure("视频分P信息已变更，请重试")
                    return
                }
                await loadPlayURL(mode:mode,startupTraceID:startupTraceID,relatedClickContext:relatedClickContext,
                    skipsHistoryRedirect: skipsHistoryRedirect, pageHydrationRestartSpent: true,
                    scopeRestartSpent: scopeRestartSpent)
                return
            }
            let networkGeneration = resolved.generation
            if await discardIfScopeChanged(resolved.ownerScope, generation: networkGeneration) { return }
            let data = resolved.data
            guard isPlayablePlayURLData(data) else {
                if isMPVAutoDeclaredMode, !isCodecFilteredOutInMPVAutoMode(data) {
                    signpostMessage = await handleMPVNoDeclaredCandidatesDuringLoad(
                        cid: cid, page: pageNumber, mode: mode, startupTraceID: startupTraceID,
                        relatedClickContext: relatedClickContext, skipsHistoryRedirect: skipsHistoryRedirect,
                        scopeRestartSpent: scopeRestartSpent, discardIfScopeChanged: discardIfScopeChanged)
                    return
                }
                throw BiliAPIError.emptyPlayURL
            }
            playURLElapsedMilliseconds = elapsedMilliseconds(since: playURLLoadStartTime)
            let historyGateStart = CACurrentMediaTime()
            let redirected = await prepareHistoryResumeBeforeApplyingPlayURL(
                data, cid: cid, allowsCIDRedirect: !skipsHistoryRedirect)
            let historyGateElapsedMs = max(0, Int(((CACurrentMediaTime() - historyGateStart) * 1_000).rounded()))
            guard !Task.isCancelled, playURLLoadStartTime == now, startupPlayURLGeneration == networkGeneration,
                  detail.bvid == loadBVID, !isPlaybackInvalidatedForNavigation else { return }
            if await discardIfScopeChanged(resolved.ownerScope, generation: networkGeneration) { return }
            if redirected {
                signpostMessage = "bvid=\(detail.bvid) history cid"
                await loadPlayURL(
                    mode: mode, startupTraceID: startupTraceID, relatedClickContext: relatedClickContext,
                    skipsHistoryRedirect: true, pageHydrationRestartSpent: pageHydrationRestartSpent,
                    scopeRestartSpent: scopeRestartSpent)
                return
            }
            if selectedPageNumber != pageNumber {
                guard !pageHydrationRestartSpent else{
                    resetPlayURLStateForFailure("视频分P信息已变更，请重试")
                    return
                }
                await loadPlayURL(mode:mode,startupTraceID:startupTraceID,relatedClickContext:relatedClickContext,
                    skipsHistoryRedirect: skipsHistoryRedirect, pageHydrationRestartSpent: true,
                    scopeRestartSpent: scopeRestartSpent)
                return
            }
            if historyGateElapsedMs > 0 {
                Self.recordStartupHistoryGateElapsed(historyGateElapsedMs, for: self)
            }
            let applied = await applyNetworkPlayURLData(
                data, cid: cid, page: pageNumber, capturedContextScope: resolved.ownerScope,
                scopeToken: preloadScopeToken)
            signpostMessage = "bvid=\(loadBVID) network \(applied ? "applied" : "discarded")"
            if !applied { _ = await discardIfScopeChanged(resolved.ownerScope, generation: networkGeneration) }
        } catch {
            guard playURLLoadStartTime==now,isCurrentPlaybackContext(bvid:loadBVID,cid:cid) else{return}
            if selectedPageNumber != pageNumber {
                guard !pageHydrationRestartSpent else{
                    resetPlayURLStateForFailure("视频分P信息已变更，请重试")
                    return
                }
                await loadPlayURL(mode:mode,startupTraceID:startupTraceID,relatedClickContext:relatedClickContext,
                    skipsHistoryRedirect: skipsHistoryRedirect, pageHydrationRestartSpent: true,
                    scopeRestartSpent: scopeRestartSpent)
                return
            }
            signpostMessage = await handlePlayURLLoadingError(
                error,cid:cid,page:pageNumber,mode:mode,scopeToken:preloadScopeToken,cacheContext:cacheContext,
                skipsHistoryRedirect: skipsHistoryRedirect, deferredPlayableFallback:deferredPlayableFallback)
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
        cid:Int,page:Int?,mode:VideoDetailPlayURLLoadMode,scopeToken:VideoPreloadCenter.ScopeToken,cacheContext:VideoDetailCacheApplyContext,
        skipsHistoryRedirect: Bool, deferredFallback:inout VideoDetailPlayURLFallback?
    ) async -> String? {
        guard playbackOptions.usesStartupCaches, mode.allowsStartupCache else { return nil }
        let bvid = detail.bvid
        let quality = adaptiveStartupPreferredQuality
        let lookup = await VideoPreloadCenter.shared.startupPlayURLCacheLookup(
            for: bvid, cid: cid, page: page, preferredQuality: quality,
            maximumPendingWait: PlaybackEnvironment.current.preferredPlayURLStartupGrace,
            scopeToken: scopeToken)
        guard currentCacheApplyContext()==cacheContext,isCurrentPlaybackContext(bvid:bvid,cid:cid,page:page) else{return nil}
        startupTapCacheDisposition=lookup.pendingOrCached == nil ? "miss" : (
            startupTapIntent.map { StartupTapWarmProvenance.disposition(lookup.warmProvenance,tapAt:$0.at) } ?? "unknown")
        if let pendingData=lookup.pendingOrCached,let receipt=lookup.pendingReceipt,
            let msg=await resolveStartupCachedPlayURLCandidate(
                pendingData,owner:.init(receipt:receipt,context:cacheContext),cid:cid,page:page,mode:mode,cacheKind:"PendingCache",
                fallbackSource: "pendingCacheFallbackAfterNetworkFailure", loadedSource: "pendingCache",
                loadedSignpost: "bvid=\(bvid) pending cache", skipsHistoryRedirect: skipsHistoryRedirect, deferredFallback: &deferredFallback)
        {
            return msg
        }
        guard currentCacheApplyContext()==cacheContext,isCurrentPlaybackContext(bvid:bvid,cid:cid,page:page) else{return nil}
        startupTapCacheDisposition="cacheOther"
        if let playableData=lookup.playable,let receipt=lookup.playableReceipt,
            let msg=await resolveStartupCachedPlayURLCandidate(
                playableData,owner:.init(receipt:receipt,context:cacheContext),cid:cid,page:page,mode:mode,cacheKind:"PlayableCache",
                fallbackSource: "playableCacheFallbackAfterNetworkFailure", loadedSource: "playableCache",
                loadedSignpost: "bvid=\(bvid) playable cache", skipsHistoryRedirect: skipsHistoryRedirect, deferredFallback: &deferredFallback)
        {
            return msg
        }
        guard currentCacheApplyContext()==cacheContext,isCurrentPlaybackContext(bvid:bvid,cid:cid,page:page) else{return nil}
        startupTapCacheDisposition="cacheOther"
        if let storedData=lookup.stored,let receipt=lookup.storedReceipt,
            let msg=await resolveStartupCachedPlayURLCandidate(
                storedData,owner:.init(receipt:receipt,context:cacheContext),cid:cid,page:page,mode:mode,cacheKind:"Cache",
                fallbackSource: "cacheFallbackAfterNetworkFailure", loadedSource: "cache",
                loadedSignpost: "bvid=\(bvid) cached", skipsHistoryRedirect: skipsHistoryRedirect, deferredFallback: &deferredFallback)
        {
            return msg
        }
        guard currentCacheApplyContext()==cacheContext,isCurrentPlaybackContext(bvid:bvid,cid:cid,page:page) else{return nil}
        startupTapCacheDisposition="miss"
        return nil
    }
    private func resolveStartupCachedPlayURLCandidate(
        _ data:PlayURLData,owner:VideoDetailCachePlaybackOwner,cid:Int,page:Int?,mode:VideoDetailPlayURLLoadMode,cacheKind:String,
        fallbackSource: String, loadedSource: String, loadedSignpost: String,
        skipsHistoryRedirect: Bool, deferredFallback: inout VideoDetailPlayURLFallback?
    ) async -> String? {
        guard !isPlaybackInvalidatedForNavigation else { return "bvid=\(detail.bvid) invalidated" }
        guard owner.context.matches(owner.receipt),currentCacheApplyContext()==owner.context else{return nil}
        let needsStartupRefetch = shouldRefetchForStartupQuality(data)
        let variants = playVariants(from: data)
        let exactTarget = hasRequestedPlayableVariant(in: variants)
        let verifiedFallback: Bool = {
            guard !exactTarget, !didSelectPlayVariantManually, !detail.isPGCEpisode,
                  libraryStore.playbackCDNPreference == .automatic,
                  let q = requestedPlaybackQuality, let proof = data.verifiedStartupFallback,
                  owner.receipt.exactVerifiedFallback,
                  owner.receipt.lookupIdentity==StartupPlayURLLookupIdentity(bvid:detail.bvid,cid:cid,page:page),
                  verifiedFallbackPageMatches(data,identity:owner.receipt.lookupIdentity),
                  proof.matches(bvid: detail.bvid, cid: cid, page: page, requestedQuality: q,
                      networkGeneration: owner.receipt.scope.networkEpoch),
                  proof.cachePlatform == BiliAPIClient.playURLCachePlatform(
                      libraryStore.playbackStreamSourcePreference.cachePlatform, requestedQuality: q, isStartup: true),
                  proof.requiresHardwareDecode == libraryStore.forceHardwareDecodeEnabled,
                  proof.prefersBackupAudioURL == libraryStore.prefersBackupAudioURL,
                  data.hasExplicitlyUnavailableQuality(q),
                  BiliAPIClient.canUseUnavailablePreferredStartupFallback(data, requestedQuality: q, isAuthoritativeSource: true),
                  let selected = preferredDefaultVariant(in: variants),
                  proof.matchesRepresentation(selected)
            else { return false }
            return true
        }()
        if needsStartupRefetch || (!exactTarget && !verifiedFallback) {
            if mode.allowsNetworkFailureCacheFallback, isPlayablePlayURLData(data),
                (deferredFallback?.highestPlayableQuality ?? -1)<data.highestPlayableQuality
            {
                deferredFallback=(owner,fallbackSource,data.highestPlayableQuality)
            }
            let bypassKind = needsStartupRefetch ? cacheKind : "\(cacheKind)TargetMiss"
            PlayerMetricsLog.logger.info(
                "playURL\(bypassKind)Bypass bvid=\(self.detail.bvid, privacy: .public) startupPreferred=\(self.adaptiveStartupPreferredQuality ?? 0, privacy: .public) targetPreferred=\(self.targetPlaybackPreferredQuality ?? 0, privacy: .public) cachedQualities=\(Self.qualitySummary(data.playVariants), privacy: .public)"
            )
            return nil
        }
        guard isCurrentPlaybackContext(bvid:detail.bvid,cid:cid,page:page) else{return "bvid=\(detail.bvid) invalidated"}
        PlayerMetricsLog.record(.playURLLoaded,metricsID:detail.bvid,title:detail.title,message:playURLLoadedMessage(source:loadedSource,data:data))
        guard await applyPlayURLData(data, cid: cid, page: page, source: loadedSource,
            allowsHistoryCIDRedirect: !skipsHistoryRedirect, cacheOwner: owner) else {
            guard owner.context.loadStartedAt==playURLLoadStartTime,isCurrentPlaybackContext(bvid:detail.bvid,cid:cid,page:page) else{
                return "bvid=\(detail.bvid) superseded cache apply"
            }
            PlayerMetricsLog.record(.manifestStage,metricsID:detail.bvid,title:detail.title,message:"startupCacheReceipt state=invalidated source=\(loadedSource)")
            startupTapCacheDisposition="miss"
            return isCurrentPlaybackContext(bvid:detail.bvid,cid:cid,page:page) ? nil : "bvid=\(detail.bvid) invalidated"
        }
        if verifiedFallback, let proof = data.verifiedStartupFallback {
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
        _ data: PlayURLData, cid: Int, page: Int?, capturedContextScope: PlaybackSourceContextScope?,
        scopeToken: VideoPreloadCenter.ScopeToken
    ) async -> Bool {
        let bvid = detail.bvid
        guard isCurrentPlaybackContext(bvid: bvid, cid: cid, page: page),
              capturedContextScope == nil || capturedContextScope == currentPlaybackSourceContextScope()
        else { return false }
        let preferredQuality = adaptiveStartupPreferredQuality
        let targetPreferredQuality = targetPlaybackPreferredQuality
        let cdnPreference = libraryStore.effectivePlaybackCDNPreference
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
        guard await applyPlayURLData(
            data, cid: cid, page: page, source: "network", skipsHistoryResumeCheck: true,
            capturedContextScope: capturedContextScope) else { return false }
        trackBackgroundTask(
            Task(priority: .utility) {
                await VideoPreloadCenter.shared.store(
                    data, bvid: bvid, cid: cid, page: page, preferredQuality: preferredQuality,
                    targetPreferredQuality: targetPreferredQuality,
                    cdnPreference: cdnPreference, warmsMedia: false, mediaWarmupDelay: 0,
                    scopeToken: scopeToken)
            })
        return true
    }
    @discardableResult func applyPlayURLData(
        _ data:PlayURLData,cid:Int?,page:Int?,source:String="unknown",skipsHistoryResumeCheck:Bool=false,
        allowsHistoryCIDRedirect: Bool = true, capturedContextScope:PlaybackSourceContextScope?=nil,
        cacheOwner:VideoDetailCachePlaybackOwner?=nil,
        requiredCacheContext:VideoDetailCacheApplyContext?=nil
    ) async -> Bool {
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
        }
        let validate: @MainActor () async -> Bool = { [self] in
            guard stillOwnsLoad(),isCurrentPlaybackContext(bvid:bvid,cid:cid,page:page) else{return false}
            if let cacheOwner,!(await validCacheOwner(cacheOwner,bvid:bvid,cid:cid,page:page)){return false}
            if cacheOwner==nil,requiredCacheContext != nil,data.verifiedStartupFallback != nil {
                guard let cid,verifiedFallbackPageMatches(data,identity:.init(bvid:bvid,cid:cid,page:page)) else{return false}
            }
            return stillOwnsLoad() && isCurrentPlaybackContext(bvid:bvid,cid:cid,page:page)
        }
        guard await validate() else{return false}
        let cachedPlayURLElapsed=elapsedMilliseconds(since:playURLLoadStartTime)
        let applyStageStart=CACurrentMediaTime()
        var historyGateElapsedMs=0
        if !skipsHistoryResumeCheck,let cid {
            let redirected = await prepareHistoryResumeBeforeApplyingPlayURL(data, cid: cid,
                allowsCIDRedirect: allowsHistoryCIDRedirect)
            historyGateElapsedMs=max(0,Int(((CACurrentMediaTime()-applyStageStart)*1_000).rounded()))
            if redirected {
                // A history redirect owns only its newly selected CID, never the stale
                // playURL. If a newer load started while history awaited, do nothing.
                guard stillOwnsLoad() else{return false}
                await loadPlayURL()
                return true
            }
            guard await validate() else{return false}
        }
        let afterHistoryGate=CACurrentMediaTime()
        // Stage variants locally; no published playback state, probe binding, or
        // resume consumption is allowed before all suspending preparation completes.
        let variants=sortedPlayVariants(playVariants(from:data))
        let selectedVariant=preferredDefaultVariant(in:variants)
        let afterVariantSelection=CACurrentMediaTime()
        let postStageStart=CACurrentMediaTime()
        let prefersLocalHLSWarmup=currentPrefersLocalHLSWarmup
        if prefersLocalHLSWarmup {
            guard await scheduleSelectedStartupPackageWarmupBeforeFirstFrame(
                selectedVariant,targetVariant:selectedVariant,cid:cid,page:page,cacheOwner:cacheOwner,validate:validate) else{return false}
        }
        let afterEarlyWarmup=CACurrentMediaTime()
        if prefersLocalHLSWarmup {
            guard await waitForStartupPackageWarmupBeforePlayerCreationIfNeeded(
                selectedVariant,targetVariant:selectedVariant,cid:cid,page:page,source:source,cacheOwner:cacheOwner,validate:validate) else{return false}
        }
        let afterPrebuildWait=CACurrentMediaTime()
        guard await validate() else{return false}
        // No await follows until the entire player state and probe lease are
        // committed on MainActor. A rejected transaction leaves prior state intact.
        if historyGateElapsedMs>0{Self.recordStartupHistoryGateElapsed(historyGateElapsedMs,for:self)}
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
            return true
        }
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
        applyPlayerForLoadedPlayURL(resumeTime:resumeTime)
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
        return true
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
        skipsHistoryRedirect: Bool, scopeRestartSpent: Bool,
        discardIfScopeChanged: @MainActor (PlaybackSourceContextScope?, Int) async -> Bool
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
            fetch: { [self] () async throws -> (data: PlayURLData, ownerScope: PlaybackSourceContextScope?,
                scopeToken: VideoPreloadCenter.ScopeToken, generation: Int) in
                let refreshScopeToken = await VideoPreloadCenter.shared.currentScopeToken(
                    accountScope: self.playbackAccountScope,
                    cdnPreference: self.libraryStore.effectivePlaybackCDNPreference)
                var ownerScope: PlaybackSourceContextScope?
                var generation = startupPlayURLGeneration
                let refreshedData = try await self.fetchPlayURLWithTimeout(
                    timeout: self.playURLRecoveryTimeoutNanoseconds
                ) { [self] in
                    let resolved = try await self.startupPlayURLWithOwnerScope(
                        bvid: bvid, cid: cid, page: page)
                    ownerScope = resolved.ownerScope
                    generation = resolved.generation
                    return resolved.data
                }
                return (refreshedData, ownerScope, refreshScopeToken, generation)
            },
            isPlayable: { [self] payload in self.isPlayablePlayURLData(payload.data) })

        switch outcome {
        case .refreshed(let payload, let consumedKey):
            if await discardIfScopeChanged(payload.ownerScope, payload.generation) {
                return "bvid=\(bvid) noDeclaredCandidates scope changed"
            }
            guard startupPlayURLGeneration == payload.generation, !Task.isCancelled, !isPlaybackInvalidatedForNavigation,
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
            if await discardIfScopeChanged(payload.ownerScope, payload.generation) {
                return "bvid=\(bvid) noDeclaredCandidates scope changed"
            }
            if redirected {
                await loadPlayURL(
                    mode: mode, startupTraceID: startupTraceID, relatedClickContext: relatedClickContext,
                    skipsHistoryRedirect: true, scopeRestartSpent: scopeRestartSpent)
                return "bvid=\(bvid) history cid"
            }
            if historyGateElapsedMs > 0 {
                Self.recordStartupHistoryGateElapsed(historyGateElapsedMs, for: self)
            }
            guard startupPlayURLGeneration == payload.generation, !Task.isCancelled,
                  isCurrentPlaybackContext(bvid: bvid, cid: cid, page: page),
                  noDeclaredCandidatesAttemptOwner.activeKey == consumedKey,
                  currentNoDeclaredCandidatesAttemptKey(cid: cid) == consumedKey
            else {
                return "bvid=\(bvid) noDeclaredCandidates stale"
            }
            let applied = await applyNetworkPlayURLData(
                payload.data, cid: cid, page: page, capturedContextScope: payload.ownerScope,
                scopeToken: payload.scopeToken)
            if !applied { _ = await discardIfScopeChanged(payload.ownerScope, payload.generation) }
            return "bvid=\(bvid) noDeclaredCandidates \(applied ? "applied" : "discarded")"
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
        scopeToken:VideoPreloadCenter.ScopeToken,cacheContext:VideoDetailCacheApplyContext,
        skipsHistoryRedirect: Bool, deferredPlayableFallback:VideoDetailPlayURLFallback?
    ) async -> String {
        if Task.isCancelled || Self.isExpectedPlayURLCancellation(error) { return "bvid=\(detail.bvid) cancelled" }
        guard !isPlaybackInvalidatedForNavigation else { return "bvid=\(detail.bvid) invalidated" }
        if let noCandidatesError = error as? MPVNoDeclaredCandidatesError {
            if noCandidatesError == .cancelled { return "bvid=\(detail.bvid) noDeclaredCandidates cancelled" }
            resetPlayURLStateForFailure(noCandidatesError.localizedDescription)
            playbackFallbackMessage = noCandidatesError.localizedDescription
            return "bvid=\(detail.bvid) noDeclaredCandidates exhausted"
        }
        if mode.allowsNetworkFailureCacheFallback,currentCacheApplyContext()==cacheContext {
            if let fallback=deferredPlayableFallback,
               let data=await VideoPreloadCenter.shared.reopenStartupPlayURL(fallback.owner.receipt,
                   expected:.init(bvid:detail.bvid,cid:cid,page:page)),isPlayablePlayURLData(data),
               let handled=await applyPlayableFallbackPlayURLData(data,error:error,cid:cid,page:page,source:fallback.source,
                   note:"networkFailureDeferredCache",signpostMessage:"bvid=\(detail.bvid) deferred cache after failure",cacheOwner:fallback.owner,requiredContext:cacheContext,
                   skipsHistoryRedirect: skipsHistoryRedirect){return handled}
            if currentCacheApplyContext()==cacheContext,
               let stale=await VideoPreloadCenter.shared.ownedCachedPlayablePlayURL(for:detail.bvid,cid:cid,page:page,preferredQuality:nil,scopeToken:scopeToken),isPlayablePlayURLData(stale.data),
               let handled=await applyPlayableFallbackPlayURLData(stale.data,error:error,cid:cid,page:page,source:"stalePlayableCacheAfterNetworkFailure",
                   note:"networkFailureStaleCache",playbackFallbackMessage:"播放地址接口临时失败，已使用上次可播放线路",signpostMessage:"bvid=\(detail.bvid) stale playable cache after failure",
                   cacheOwner:.init(receipt:stale.receipt,context:cacheContext),requiredContext:cacheContext,
                   skipsHistoryRedirect: skipsHistoryRedirect){return handled}
            if currentCacheApplyContext()==cacheContext,
               let memory=await api.cachedPlayablePlayURLFallback(bvid:detail.bvid,cid:cid),isPlayablePlayURLData(memory),
               let handled=await applyPlayableFallbackPlayURLData(memory,error:error,cid:cid,page:page,source:"memoryPlayableCacheAfterNetworkFailure",
                   note:"networkFailureMemoryCache",playbackFallbackMessage:"播放地址接口临时失败，已使用内存可播放线路",signpostMessage:"bvid=\(detail.bvid) memory playable cache after failure",requiredContext:cacheContext,
                   skipsHistoryRedirect: skipsHistoryRedirect){return handled}
        }
        if await recoverPlayURLAfterFailure(error, cid: cid, page: page, skipsHistoryRedirect: skipsHistoryRedirect) {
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
        playbackFallbackMessage message:String?=nil,signpostMessage:String,cacheOwner:VideoDetailCachePlaybackOwner?=nil,
        requiredContext:VideoDetailCacheApplyContext, skipsHistoryRedirect: Bool
    ) async -> String? {
        guard isCurrentPlaybackContext(bvid:detail.bvid,cid:cid,page:page),currentCacheApplyContext()==requiredContext else{return nil}
        cancelStartupPlayURLTask()
        PlayerMetricsLog.record(
            .playURLLoaded, metricsID: detail.bvid, title: detail.title,
            message: playURLLoadedMessage(source: source, data: data, note: note, error: error))
        guard await applyPlayURLData(data, cid: cid, page: page, source: source,
            allowsHistoryCIDRedirect: !skipsHistoryRedirect, cacheOwner: cacheOwner,
            requiredCacheContext: requiredContext) else { return nil }
        if let message { playbackFallbackMessage = message }
        return signpostMessage
    }
    private func recoverPlayURLAfterFailure(
        _ error: Error, cid: Int, page: Int?, skipsHistoryRedirect: Bool
    ) async -> Bool {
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
                capturedContextScope: startupOwnerScope, scopeToken: startupRecoveryScopeToken,
                skipsHistoryRedirect: skipsHistoryRedirect)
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
                scopeToken: fullRecoveryScopeToken, skipsHistoryRedirect: skipsHistoryRedirect)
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
        scopeToken: VideoPreloadCenter.ScopeToken, skipsHistoryRedirect: Bool
    ) async -> Bool {
        guard isPlayablePlayURLData(data), isCurrentPlaybackContext(bvid: detail.bvid, cid: cid, page: page),
              capturedContextScope == nil || capturedContextScope == currentPlaybackSourceContextScope() else {
            return false
        }
        let bvid = detail.bvid
        let preferredQuality = adaptiveStartupPreferredQuality
        let targetPreferredQuality = targetPlaybackPreferredQuality
        let cdnPreference = libraryStore.effectivePlaybackCDNPreference
        PlayerMetricsLog.record(
            .playURLLoaded, metricsID: detail.bvid, title: detail.title,
            message: playURLLoadedMessage(source: source, data: data, note: "recovered"))
        guard await applyPlayURLData(
            data, cid: cid, page: page, source: source, allowsHistoryCIDRedirect: !skipsHistoryRedirect,
            capturedContextScope: capturedContextScope) else { return false }
        trackBackgroundTask(
            Task(priority: .utility) {
                await VideoPreloadCenter.shared.store(
                    data, bvid: bvid, cid: cid, page: page, preferredQuality: preferredQuality,
                    targetPreferredQuality: targetPreferredQuality,
                    cdnPreference: cdnPreference, warmsMedia: false, mediaWarmupDelay: 0,
                    scopeToken: scopeToken)
            })
        return selectedPlayVariant?.isPlayable == true || playURLState == .loaded
    }
    func startupPlayURLForDefaultQuality(bvid: String, cid: Int, page: Int?) async throws -> PlayURLData {
        try await startupPlayURLForDefaultQualityWithOwnerScope(bvid: bvid, cid: cid, page: page).data
    }
    func startupPlayURLForDefaultQualityWithOwnerScope(bvid: String, cid: Int, page: Int?)
        async throws -> (data: PlayURLData, ownerScope: PlaybackSourceContextScope?, generation: Int)
    {
        do {
            var ownerScope: PlaybackSourceContextScope?
            var generation = startupPlayURLGeneration
            let data = try await fetchPlayURLWithTimeout(timeout: effectiveStartupPlayURLLoadTimeoutNanoseconds) { [self] in
                let resolved = try await startupPlayURLWithOwnerScope(bvid: bvid, cid: cid, page: page)
                ownerScope = resolved.ownerScope
                generation = resolved.generation
                return resolved.data
            }
            return (data, ownerScope, generation)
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
        async throws -> (data: PlayURLData, ownerScope: PlaybackSourceContextScope?, generation: Int)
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
            let generation = startupPlayURLGeneration
            let requestLease = startupPlayURLRequestLease
            let data = try await waitForStartupPlayURLTask(startupPlayURLTask, requestLease: requestLease)
            guard isCurrentPlaybackContext(bvid: bvid, cid: cid, page: page),
                startupPlayURLGeneration == generation, StartupPlayURLFeedbackEligibility.allows(requestLease)
            else { throw CancellationError() }
            return (data, provenOwner, generation)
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
        return (data, ownerScope, startupGeneration)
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
