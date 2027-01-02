import Combine
import Foundation
import OSLog
import UIKit

struct PlaybackResumeCandidate {
    let time: TimeInterval
    let sourceTitle, reason: String
    let cid: Int?
}

struct PlaybackResumeDiagnostics: Equatable {
    let sourceTitle: String
    let targetTime: TimeInterval?
    let cid: Int?
    let statusTitle, reason: String
    let currentTime: TimeInterval?
    static let none = PlaybackResumeDiagnostics(
        sourceTitle: "无", targetTime: nil, cid: nil, statusTitle: "从头播放", reason: "没有可用历史进度", currentTime: nil)
}

enum VideoDetailPlaybackFallbackKind: String, Sendable {
    case progressiveStream, sameQualityCodec, hdrToSDR, lowerQuality, alternateVariant
}

struct VideoDetailPlaybackFallbackContext: Equatable, Sendable {
    let failedVariant, fallbackVariant: PlayVariant
    var kind: VideoDetailPlaybackFallbackKind {
        if fallbackVariant.isProgressiveFastStart { return .progressiveStream }
        if isSameQualityCodecFallback { return .sameQualityCodec }
        if failedVariant.dynamicRange.isHDR, fallbackVariant.dynamicRange == .sdr { return .hdrToSDR }
        return fallbackVariant.quality != failedVariant.quality ? .lowerQuality : .alternateVariant
    }
    var userMessage: String {
        let target = fallbackTargetTitle
        return switch failedVariant.dynamicRange {
        case .dolbyVision: "杜比视界当前不可播放，已切换到 \(target)"
        case .hdr10, .hlg: "HDR 当前不可播放，已切换到 \(target)"
        case .sdr: isSameQualityCodecFallback ? "\(failedCodecTitle) 当前不可播放，已切换到 \(target)" : "当前线路播放失败，已切换到 \(target)"
        }
    }
    var metricParts: [String] {
        let hwFallback = kind == .progressiveStream ? "progressive" : kind.rawValue
        return [
            "fallbackQ=\(fallbackVariant.quality)", "fallbackCodec=\(fallbackCodecTitle)",
            "fallbackRange=\(fallbackVariant.dynamicRange.rawValue)", "fallbackKind=\(kind.rawValue)",
            "hardwareFallback=\(hwFallback)",
        ]
    }
    var logDescription: String {
        [
            "from=\(failedVariant.quality)", "to=\(fallbackVariant.quality)", "fromCodec=\(failedCodecTitle)",
            "toCodec=\(fallbackCodecTitle)", "fromRange=\(failedVariant.dynamicRange.rawValue)",
            "toRange=\(fallbackVariant.dynamicRange.rawValue)", "kind=\(kind.rawValue)",
        ].joined(separator: " ")
    }
    private var isSameQualityCodecFallback: Bool {
        failedVariant.quality == fallbackVariant.quality && failedCodecFamily != fallbackCodecFamily
            && fallbackCodecFamily != .unknown
    }
    private var fallbackTargetTitle: String {
        if fallbackVariant.isProgressiveFastStart { return "\(fallbackVariant.title) 单流" }
        let rangeTitle: String =
            switch fallbackVariant.dynamicRange {
            case .sdr: "SDR"
            case .hdr10: "HDR10"
            case .hlg: "HLG"
            case .dolbyVision: "Dolby Vision"
            }
        let parts = [fallbackCodecTitle, rangeTitle].filter { !$0.isEmpty }
        return parts.isEmpty ? fallbackVariant.title : parts.joined(separator: " / ")
    }
    private var failedCodecFamily: VideoCodecFamily { codecFamily(for: failedVariant) }
    private var fallbackCodecFamily: VideoCodecFamily { codecFamily(for: fallbackVariant) }
    private var failedCodecTitle: String { codecTitle(family: failedCodecFamily, fallback: failedVariant.codec) }
    private var fallbackCodecTitle: String {
        fallbackVariant.isProgressiveFastStart
            ? "Progressive" : codecTitle(family: fallbackCodecFamily, fallback: fallbackVariant.codec)
    }
    private func codecFamily(for variant: PlayVariant) -> VideoCodecFamily {
        if let videoStream = variant.videoStream { return videoStream.videoCodecFamily }
        let codec = (variant.codec ?? "").lowercased()
        if codec.contains("hvc1") || codec.contains("hev1") || codec.contains("dvh1") || codec.contains("dvhe") {
            return .hevc
        }
        if codec.contains("avc1") || codec.contains("avc3") || codec.contains("avc") { return .h264 }
        if codec.contains("av01") { return .av1 }
        return .unknown
    }
    private func codecTitle(family: VideoCodecFamily, fallback: String?) -> String {
        if family != .unknown { return family.title }
        let value = fallback?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? "codec未知" : value
    }
}

nonisolated enum StartupPlayURLScopePolicy {
    static func taskKey(
        bvid: String,
        cid: Int,
        page: Int?,
        preferredQuality: Int?,
        cachePlatform: String,
        scope: PlaybackSourceContextScope
    ) -> String {
        [
            bvid, String(cid), page.map(String.init) ?? "-", "q\(preferredQuality ?? 0)",
            cachePlatform, scope.accountScope, "net\(scope.networkGeneration)",
        ].joined(separator: "|")
    }
}

nonisolated enum MPVNoDeclaredCandidatesError: LocalizedError, Equatable, Sendable {
    case exhausted
    case cancelled

    var errorDescription: String? {
        switch self {
        case .exhausted:
            return "当前线路没有可用的播放地址，请稍后重试"
        case .cancelled:
            return "播放地址刷新已取消"
        }
    }
}

nonisolated struct MPVNoDeclaredCandidatesAttemptKey: Hashable, Sendable {
    let attemptOwnerID: UUID
    let bvid: String
    let cid: Int
    let quality: Int?
    let accountScope: String
    let networkGeneration: UInt64
}

nonisolated struct MPVNoDeclaredCandidatesRefreshToken: Equatable, Sendable {
    let ownerID: UUID
    let generation: UInt64
    let key: MPVNoDeclaredCandidatesAttemptKey
}

nonisolated enum MPVNoDeclaredCandidatesRefreshDecision: Equatable, Sendable {
    case allowRefresh(MPVNoDeclaredCandidatesRefreshToken)
    case exhausted(MPVNoDeclaredCandidatesError)
}

enum MPVNoDeclaredCandidatesRefreshOutcome<Value: Sendable>: Sendable {
    case refreshed(Value, consumedKey: MPVNoDeclaredCandidatesAttemptKey)
    case exhausted(MPVNoDeclaredCandidatesError)
    case cancelled
    case failed(Error)
}

/// Per-open / per-retry attempt owner fencing MPV `.automatic` zero-declared-candidates PlayURL
/// refreshes to at most ONE bounded fresh fetch per `(attemptOwnerID, bvid, cid, quality, accountScope, networkGeneration)`.
@MainActor
final class MPVNoDeclaredCandidatesAttemptOwner {
    private(set) var ownerID: UUID
    private(set) var activeGeneration: UInt64 = 0
    private(set) var activeKey: MPVNoDeclaredCandidatesAttemptKey?
    private var hasConsumedRefresh = false
    private var confirmedFreshAudio: (scope:PlaybackSourceContextScope,variant:PlayVariant)?
    private var audioCompatibilityHistory=MPVAudioCompatibilityHistory()
    private var isInFlight = false
    private var cancelActiveRefresh: (() -> Void)?

    init(ownerID: UUID = UUID()) {
        self.ownerID = ownerID
    }

    func syncContext(
        bvid: String,
        cid: Int,
        quality: Int?,
        accountScope: String,
        networkGeneration: UInt64
    ) -> MPVNoDeclaredCandidatesAttemptKey {
        if let activeKey,
           activeKey.bvid == bvid,
           activeKey.cid == cid,
           activeKey.quality == quality,
           activeKey.accountScope == accountScope,
           activeKey.networkGeneration == networkGeneration
        {
            return activeKey
        }
        cancelAndRotateOwner()
        let nextKey = MPVNoDeclaredCandidatesAttemptKey(
            attemptOwnerID: ownerID,
            bvid: bvid,
            cid: cid,
            quality: quality,
            accountScope: accountScope,
            networkGeneration: networkGeneration)
        activeKey = nextKey
        return nextKey
    }

    func consumeRefresh(for key: MPVNoDeclaredCandidatesAttemptKey) -> MPVNoDeclaredCandidatesRefreshDecision {
        let synchronizedKey = syncContext(
            bvid: key.bvid,
            cid: key.cid,
            quality: key.quality,
            accountScope: key.accountScope,
            networkGeneration: key.networkGeneration)
        guard !hasConsumedRefresh else {
            return .exhausted(.exhausted)
        }
        hasConsumedRefresh = true
        isInFlight = true
        activeGeneration &+= 1
        let token = MPVNoDeclaredCandidatesRefreshToken(
            ownerID: ownerID,
            generation: activeGeneration,
            key: synchronizedKey)
        return .allowRefresh(token)
    }

    func hasSpent(for key: MPVNoDeclaredCandidatesAttemptKey) -> Bool {
        guard let activeKey else { return false }
        return activeKey.bvid == key.bvid
            && activeKey.cid == key.cid
            && activeKey.quality == key.quality
            && activeKey.accountScope == key.accountScope
            && activeKey.networkGeneration == key.networkGeneration
            && hasConsumedRefresh
    }

    func isCurrent(
        _ token: MPVNoDeclaredCandidatesRefreshToken,
        against currentKey: MPVNoDeclaredCandidatesAttemptKey
    ) -> Bool {
        token.ownerID == ownerID
            && token.generation == activeGeneration
            && token.key == activeKey
            && token.key.bvid == currentKey.bvid
            && token.key.cid == currentKey.cid
            && token.key.quality == currentKey.quality
            && token.key.accountScope == currentKey.accountScope
            && token.key.networkGeneration == currentKey.networkGeneration
    }

    func attachRefreshCancellation(for token: MPVNoDeclaredCandidatesRefreshToken, cancel: @escaping () -> Void) {
        guard token.ownerID == ownerID, token.generation == activeGeneration else {
            cancel()
            return
        }
        cancelActiveRefresh?()
        cancelActiveRefresh = cancel
    }

    func finishRefresh(for token: MPVNoDeclaredCandidatesRefreshToken) {
        guard token.ownerID == ownerID, token.generation == activeGeneration else { return }
        isInFlight = false
        cancelActiveRefresh = nil
    }

    func refundUnstartedRefresh(for token: MPVNoDeclaredCandidatesRefreshToken) {
        guard token.ownerID == ownerID, token.generation == activeGeneration else { return }
        hasConsumedRefresh = false
        isInFlight = false
        cancelActiveRefresh = nil
    }

    /// Capture the initial response proof before clearing the old playback
    /// manifest for the single existing fresh recovery request.
    func noteInitialExhaustionOrigin(for token:MPVNoDeclaredCandidatesRefreshToken,failed:DASHStream,
        receipt:SharedAudioAttemptReceipt,origin:MPVExhaustedAudioLaneRecovery.ResponseOrigin?) {
        guard let key=activeKey,isCurrent(token,against:key) else{return}
        audioCompatibilityHistory.noteInitialRefreshExhaustion(failed:failed,receipt:receipt,origin:origin)
    }
    func markFreshExactAudio(for key:MPVNoDeclaredCandidatesAttemptKey,scope:PlaybackSourceContextScope,variant:PlayVariant,
        initialPrevious:DASHStream?=nil,initialReceipt:SharedAudioAttemptReceipt?=nil) {
        guard activeKey==key,hasConsumedRefresh,audioCompatibilityHistory.attempts==0 else{return}
        if let initialPrevious,let initialReceipt {
            audioCompatibilityHistory.noteInitialRefreshExhaustion(failed:initialPrevious,receipt:initialReceipt)
        }
        confirmedFreshAudio=(scope,variant)
    }
    func reserveAlternateExhaustedAudio(for key:MPVNoDeclaredCandidatesAttemptKey,scope:PlaybackSourceContextScope,
        variant:PlayVariant,receipt:SharedAudioAttemptReceipt,originScope:MPVExhaustedAudioLaneRecovery.OriginScope,
        freshOrigin:MPVExhaustedAudioLaneRecovery.ResponseOrigin?,advertised:[DASHStream],excludeBiliMCDN:Bool) -> MPVExhaustedAudioLaneRecovery.Reservation? {
        guard compatibilityHistory(for:key,scope:scope,variant:variant) != nil,let failed=variant.audioStream else{return nil}
        return audioCompatibilityHistory.reserveAlternateLane(failed:failed,receipt:receipt,originScope:originScope,
            freshOrigin:freshOrigin,advertised:advertised,excludeBiliMCDN:excludeBiliMCDN)
    }
    func ownsAlternateExhaustedAudio(for key:MPVNoDeclaredCandidatesAttemptKey,scope:PlaybackSourceContextScope,
        variant:PlayVariant)->Bool {
        compatibilityHistory(for:key,scope:scope,variant:variant)?.alternateLaneSpent==true
    }

    func compatibilityHistory(for key:MPVNoDeclaredCandidatesAttemptKey,scope:PlaybackSourceContextScope,
        variant:PlayVariant)->MPVAudioCompatibilityHistory? {
        guard activeKey==key,hasConsumedRefresh,let fresh=confirmedFreshAudio,
              fresh.scope==scope,fresh.variant==variant else{return nil}
        return audioCompatibilityHistory
    }

    func consumeAudioCompatibility(for key:MPVNoDeclaredCandidatesAttemptKey,scope:PlaybackSourceContextScope,variant:PlayVariant,
        replacement:PlayVariant,receipt:SharedAudioAttemptReceipt)->Bool {
        guard compatibilityHistory(for:key,scope:scope,variant:variant) != nil,
              let failed=variant.audioStream,let next=replacement.audioStream,let url=replacement.audioURL,
              variant.replacingAudio(stream:next,url:url)==replacement,
              audioCompatibilityHistory.commit(failed:failed,replacement:next,receipt:receipt) else{return false}
        confirmedFreshAudio=(scope,replacement)
        return true
    }

    func commitImmediateRedirectCompatibility(for key:MPVNoDeclaredCandidatesAttemptKey,scope:PlaybackSourceContextScope,
        previous:PlayVariant,replacement:PlayVariant,receipt:SharedAudioAttemptReceipt)->Bool {
        let isSameKey = (activeKey == key)
        var candidateHistory = isSameKey ? audioCompatibilityHistory : MPVAudioCompatibilityHistory()
        guard !isInFlight,candidateHistory.attempts==0,
              let failed=previous.audioStream,let next=replacement.audioStream,let url=replacement.audioURL,
              previous.replacingAudio(stream:next,url:url)==replacement,
              candidateHistory.mayCommit(failed:failed,replacement:next,receipt:receipt) else{return false}
        candidateHistory.noteInitialRefreshExhaustion(failed:failed,receipt:receipt)
        guard candidateHistory.commit(failed:failed,replacement:next,receipt:receipt) else{return false}
        if !isSameKey {
            activeKey = key
            hasConsumedRefresh = false
        }
        audioCompatibilityHistory = candidateHistory
        confirmedFreshAudio=(scope,replacement)
        return true
    }

    func markFreshAudioCompatibility(for key:MPVNoDeclaredCandidatesAttemptKey,scope:PlaybackSourceContextScope,
        previous:PlayVariant,variant:PlayVariant,receipt:SharedAudioAttemptReceipt)->Bool {
        guard activeKey==key,hasConsumedRefresh,audioCompatibilityHistory.attempts==0,
              let failed=previous.audioStream,let next=variant.audioStream,
              audioCompatibilityHistory.mayCommit(failed:failed,replacement:next,receipt:receipt) else{return false}
        audioCompatibilityHistory.noteInitialRefreshExhaustion(failed:failed,receipt:receipt)
        guard audioCompatibilityHistory.commit(failed:failed,replacement:next,receipt:receipt) else{return false}
        confirmedFreshAudio=(scope,variant)
        return true
    }

    func resetAbandonedImmediateCompatibilityForNonAudioReload() {
        guard !isInFlight, !hasConsumedRefresh else { return }
        confirmedFreshAudio = nil
        audioCompatibilityHistory = .init()
    }

    func resetForExplicitUserRetry() {
        cancelAndRotateOwner()
        activeKey = nil
    }

    func invalidate() {
        cancelAndRotateOwner()
        activeKey = nil
    }

    private func cancelAndRotateOwner() {
        let cancel = cancelActiveRefresh
        cancelActiveRefresh = nil
        isInFlight = false
        hasConsumedRefresh = false
        confirmedFreshAudio=nil
        audioCompatibilityHistory = .init()
        ownerID = UUID()
        activeGeneration &+= 1
        cancel?()
    }
}

@MainActor
enum MPVNoDeclaredCandidatesRefreshExecutor {
    static func execute<Value: Sendable>(
        owner: MPVNoDeclaredCandidatesAttemptOwner,
        key: MPVNoDeclaredCandidatesAttemptKey,
        currentKey: @escaping @MainActor () -> MPVNoDeclaredCandidatesAttemptKey,
        invalidateCaches: @escaping @MainActor () async -> Void,
        fetch: @escaping @MainActor () async throws -> Value,
        isPlayable: @escaping @MainActor (Value) -> Bool
    ) async -> MPVNoDeclaredCandidatesRefreshOutcome<Value> {
        guard case .allowRefresh(let token) = owner.consumeRefresh(for: key) else {
            return .exhausted(.exhausted)
        }
        defer { owner.finishRefresh(for: token) }

        let refreshTask = Task<MPVNoDeclaredCandidatesRefreshOutcome<Value>, Never> { @MainActor in
            guard !Task.isCancelled, owner.isCurrent(token, against: currentKey()) else {
                return .cancelled
            }
            await invalidateCaches()
            guard !Task.isCancelled, owner.isCurrent(token, against: currentKey()) else {
                return .cancelled
            }
            do {
                let value = try await fetch()
                guard !Task.isCancelled, owner.isCurrent(token, against: currentKey()) else {
                    return .cancelled
                }
                return isPlayable(value) ? .refreshed(value, consumedKey: token.key) : .exhausted(.exhausted)
            } catch {
                if Task.isCancelled
                    || VideoDetailViewModel.isExpectedPlayURLCancellation(error)
                    || !owner.isCurrent(token, against: currentKey())
                {
                    return .cancelled
                }
                return .failed(error)
            }
        }
        owner.attachRefreshCancellation(for: token) {
            refreshTask.cancel()
        }
        let outcome = await withTaskCancellationHandler {
            await refreshTask.value
        } onCancel: {
            refreshTask.cancel()
        }
        guard owner.isCurrent(token, against: currentKey()) else {
            return .cancelled
        }
        return outcome
    }
}

@MainActor
enum PlaybackRecoveryReloadExecutor {
    enum StepOutcome: Equatable, Sendable {
        case proceed
        case aborted
    }

    static func invalidateForReload(
        isStillCurrent: () -> Bool,
        onStale: () -> Void,
        invalidatePlayURLCache: () async -> Void,
        invalidatePreloadCache: () async -> Void,
        clearPlayURLFailures: () async -> Void
    ) async -> StepOutcome {
        guard isStillCurrent() else {
            onStale()
            return .aborted
        }
        await invalidatePlayURLCache()
        guard isStillCurrent() else {
            onStale()
            return .aborted
        }
        await invalidatePreloadCache()
        guard isStillCurrent() else {
            onStale()
            return .aborted
        }
        await clearPlayURLFailures()
        guard isStillCurrent() else {
            onStale()
            return .aborted
        }
        return .proceed
    }
}

nonisolated enum AlternateAudioLaneAbort: Error, Equatable, Sendable {
    case superseded
    case scopeDriftedRetryable(String)
}

@MainActor
enum AlternateAudioLaneRecoveryExecutor {
    enum Outcome: Equatable, Sendable {
        case committed
        case superseded
        case failed(message: String, reason: String)
    }

    static let scopeDriftedRetryableMessage = "网络或播放配置已变化，请重试加载音频"

    static func run<RawValue, PreparedValue>(
        ownsMedia: () -> Bool,
        ownerIsCurrent: () -> Bool,
        isTaskCancelled: () -> Bool = { Task.isCancelled },
        fetch: () async throws -> RawValue,
        prepare: (RawValue) throws -> PreparedValue,
        commit: (PreparedValue) -> Void,
        applyFailure: (_ message: String, _ reason: String) -> Void,
        defaultFailureMessage: String
    ) async -> Outcome {
        func verifyOwnership() throws {
            if isTaskCancelled() || !ownsMedia() {
                throw AlternateAudioLaneAbort.superseded
            }
            if !ownerIsCurrent() {
                throw AlternateAudioLaneAbort.scopeDriftedRetryable(scopeDriftedRetryableMessage)
            }
        }
        do {
            try verifyOwnership()
            let raw = try await fetch()
            try verifyOwnership()
            let prepared = try prepare(raw)
            try verifyOwnership()
            commit(prepared)
            return .committed
        } catch AlternateAudioLaneAbort.superseded {
            return .superseded
        } catch AlternateAudioLaneAbort.scopeDriftedRetryable(let retryMessage) {
            guard !isTaskCancelled(), ownsMedia() else { return .superseded }
            applyFailure(retryMessage, "scopeDriftedRetryable")
            return .failed(message: retryMessage, reason: "scopeDriftedRetryable")
        } catch is CancellationError {
            guard !isTaskCancelled(), ownsMedia() else { return .superseded }
            let reason = ownerIsCurrent() ? "requestCancelledRetryable" : "scopeDriftedRetryable"
            applyFailure(scopeDriftedRetryableMessage, reason)
            return .failed(message: scopeDriftedRetryableMessage, reason: reason)
        } catch {
            guard !isTaskCancelled(), ownsMedia() else { return .superseded }
            applyFailure(defaultFailureMessage, "requestOrExactRenditionUnavailable")
            return .failed(message: defaultFailureMessage, reason: "requestOrExactRenditionUnavailable")
        }
    }
}

nonisolated struct PlaybackReconnectFence: Equatable, Sendable {
    let account: String
    let bvid: String
    let cid: Int?
    let videoGeneration: Int
    let reloadGeneration: Int
    let owner: ObjectIdentifier?
    let engineRevision: Int?
    let pauseGeneration: Int?
    let seekGeneration: UInt64?

    func accepts(_ current: Self) -> Bool {
        account == current.account && bvid == current.bvid && cid == current.cid
            && videoGeneration == current.videoGeneration && reloadGeneration == current.reloadGeneration
            && owner == current.owner && engineRevision == current.engineRevision
            && pauseGeneration == current.pauseGeneration
    }

    func resumeTime(current: Self, saved: TimeInterval, target: TimeInterval?, live: TimeInterval) -> TimeInterval? {
        guard accepts(current) else { return nil }
        return seekGeneration == current.seekGeneration ? saved : (target ?? live)
    }
}

nonisolated enum PlaybackRecoveryLoad {
    /// User-level player gain/mute, never the system output volume or temporary
    /// suppression on a stopped engine. Captured before replacing this media.
    struct AudioControls: Sendable, Equatable {
        let volume: Float
        let isMuted: Bool
        @MainActor init?(_ player: PlayerStateViewModel?) {
            guard let player else { return nil }
            volume = player.volume
            isMuted = player.isMuted
        }
        @MainActor func apply(to player: PlayerStateViewModel) {
            // setVolume may unmute, so restore the explicit mute last.
            player.setVolume(volume)
            player.setMuted(isMuted)
        }
    }
    struct Request: Sendable {
        let account: String
        var aid: Int? = nil
        let bvid: String
        let cid: Int?
        let generation: Int
        let autoplay: Bool
        let resumeTime: TimeInterval
        let rate: Double
        var audioExhaustionStream: DASHStream? = nil
        var audioExhaustionScope: PlaybackSourceContextScope? = nil
        var confirmedAudioExhaustionVariant: PlayVariant? = nil
        var audioExhaustionFailedURLs:Set<URL> = []
        var audioHasConfirmedExhaustion = false
        var audioExhaustionReceipt:SharedAudioAttemptReceipt? = nil
        var audioControls: AudioControls? = nil
    }
    @TaskLocal static var request: Request?
}

@MainActor private final class VideoDetailOfflineRecoveryState {
    struct PendingOfflineRecovery {
        let message: String
        let failedVariant: PlayVariant
        let reason: HLSBridgeFailureReason?
        let preservedPlaybackIntent: Bool
        let resumeTime: TimeInterval
        let fence: PlaybackReconnectFence
    }

    struct PreservedResumePosition {
        let time: TimeInterval
        let bvid: String
        let cid: Int?
        let account: String
    }

    var preservedResume: PreservedResumePosition?
    var pendingOfflineRecovery: PendingOfflineRecovery?
    var retryFence: PlaybackReconnectFence?
    var retryRequest: PlaybackRecoveryLoad.Request?
    var connectivityObserver: AnyCancellable?
    var wasNetworkUnavailable: Bool = NetworkPathSnapshot.shared.networkUnavailable == true
}

extension VideoDetailViewModel {
    @MainActor private static let offlineRecoveryStateMap =
        NSMapTable<VideoDetailViewModel, VideoDetailOfflineRecoveryState>.weakToStrongObjects()

    @MainActor private static let noDeclaredCandidatesAttemptOwnerMap =
        NSMapTable<VideoDetailViewModel, MPVNoDeclaredCandidatesAttemptOwner>.weakToStrongObjects()

    var noDeclaredCandidatesAttemptOwner: MPVNoDeclaredCandidatesAttemptOwner {
        if let existing = Self.noDeclaredCandidatesAttemptOwnerMap.object(forKey: self) {
            return existing
        }
        let created = MPVNoDeclaredCandidatesAttemptOwner()
        Self.noDeclaredCandidatesAttemptOwnerMap.setObject(created, forKey: self)
        return created
    }

    var isMPVAutoDeclaredMode: Bool {
        libraryStore.playbackEnginePreference == .mpv
            && libraryStore.playbackCDNPreference == .automatic
            && playbackContentMode == .video
    }

    func currentNoDeclaredCandidatesAttemptKey(cid: Int? = nil) -> MPVNoDeclaredCandidatesAttemptKey {
        MPVNoDeclaredCandidatesAttemptKey(
            attemptOwnerID: noDeclaredCandidatesAttemptOwner.ownerID,
            bvid: detail.bvid.isEmpty ? "aid:\(detail.aid ?? 0)" : detail.bvid,
            cid: cid ?? selectedCID ?? 0,
            quality: requestedPlaybackQuality,
            accountScope: playbackAccountScope,
            networkGeneration: NetworkPathSnapshot.shared.networkGeneration)
    }

    func syncNoDeclaredCandidatesAttemptKey(cid: Int? = nil) -> MPVNoDeclaredCandidatesAttemptKey {
        noDeclaredCandidatesAttemptOwner.syncContext(
            bvid: detail.bvid.isEmpty ? "aid:\(detail.aid ?? 0)" : detail.bvid,
            cid: cid ?? selectedCID ?? 0,
            quality: requestedPlaybackQuality,
            accountScope: playbackAccountScope,
            networkGeneration: NetworkPathSnapshot.shared.networkGeneration)
    }

    private var offlineRecoveryState: VideoDetailOfflineRecoveryState {
        if let existing = Self.offlineRecoveryStateMap.object(forKey: self) {
            return existing
        }
        let created = VideoDetailOfflineRecoveryState()
        Self.offlineRecoveryStateMap.setObject(created, forKey: self)
        return created
    }

    var hasPendingOfflineStartupRecovery: Bool {
        Self.offlineRecoveryStateMap.object(forKey: self)?.pendingOfflineRecovery != nil
    }

    private var reconnectFence: PlaybackReconnectFence {
        let player = stablePlayerViewModel
        return PlaybackReconnectFence(
            account: playbackAccountScope, bvid: detail.bvid, cid: selectedCID,
            videoGeneration: startupPlayURLGeneration, reloadGeneration: playbackRecoveryReloadGeneration,
            owner: player.map(ObjectIdentifier.init), engineRevision: player?.engineBindingRevision,
            pauseGeneration: player?.explicitPauseGeneration, seekGeneration: player?.explicitSeekGeneration)
    }

    private var hasCurrentRecoveryOwner: Bool {
        guard !isPlaybackInvalidatedForNavigation, !isPlaybackTerminatedForNavigation,
              !hasPendingNavigationInterruption else { return false }
        if let player = stablePlayerViewModel {
            return !player.isTerminated && ActivePlaybackCoordinator.shared.isActive(player)
        }
        return ActivePlaybackCoordinator.shared.currentActivePlayer() == nil
    }

    func rememberOfflinePlayURLFailure() {
        guard NetworkPathSnapshot.shared.networkUnavailable == true else { return }
        ensurePlaybackConnectivityObserver()
        offlineRecoveryState.wasNetworkUnavailable = true
        offlineRecoveryState.retryFence = reconnectFence
        offlineRecoveryState.retryRequest = PlaybackRecoveryLoad.request
    }

    var pendingRecoveryResumeTime: TimeInterval? {
        guard let preserved = offlineRecoveryState.preservedResume,
              preserved.bvid == detail.bvid, preserved.cid == selectedCID,
              preserved.account == playbackAccountScope
        else { return nil }
        return preserved.time
    }

    func preserveRecoveryResumeTime(_ candidate: TimeInterval) {
        guard candidate.isFinite, candidate >= 0 else { return }
        offlineRecoveryState.preservedResume = VideoDetailOfflineRecoveryState.PreservedResumePosition(
            time: candidate, bvid: detail.bvid, cid: selectedCID, account: playbackAccountScope)
    }

    func clearPendingRecoveryResumeTime() {
        offlineRecoveryState.preservedResume = nil
    }

    private func ensurePlaybackConnectivityObserver() {
        let state = offlineRecoveryState
        guard state.connectivityObserver == nil else { return }
        state.wasNetworkUnavailable = NetworkPathSnapshot.shared.networkUnavailable == true
        state.connectivityObserver = NotificationCenter.default.publisher(for: .biliPlaybackConnectivityDidChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.handlePlaybackConnectivityDidChange()
            }
    }

    private func handlePlaybackConnectivityDidChange() {
        let state = offlineRecoveryState
        let isOffline = NetworkPathSnapshot.shared.networkUnavailable == true
        let wasOffline = state.wasNetworkUnavailable
        state.wasNetworkUnavailable = isOffline
        guard !isOffline, wasOffline else { return }
        defer {
            state.retryFence = nil
            state.retryRequest = nil
        }
        guard !isPlaybackInvalidatedForNavigation, !isPlaybackTerminatedForNavigation else {
            state.pendingOfflineRecovery = nil
            clearPendingRecoveryResumeTime()
            return
        }
        if let pending = state.pendingOfflineRecovery {
            state.pendingOfflineRecovery = nil
            let current = reconnectFence
            guard hasCurrentRecoveryOwner, selectedPlayVariant?.id == pending.failedVariant.id,
                  let resume = pending.fence.resumeTime(
                    current: current, saved: pending.resumeTime,
                    target: stablePlayerViewModel?.lastExplicitSeekTarget, live: currentPlaybackResumeTime())
            else {
                clearPendingRecoveryResumeTime()
                playbackFallbackMessage = nil
                return
            }
            let autoplay = pending.fence.seekGeneration == current.seekGeneration
                ? pending.preservedPlaybackIntent : currentPlaybackIntent()
            preserveRecoveryResumeTime(resume)
            playbackRecoveryCoordinator.reset()
            PlayerMetricsLog.record(
                .playbackRecovery, metricsID: detail.bvid, title: detail.title,
                message: "stage=connectivityRestored action=resume attempt=\(playbackRecoveryAttemptCount) resume=\(String(format: "%.2fs", pendingRecoveryResumeTime ?? pending.resumeTime))")
            if let player = stablePlayerViewModel, !player.isTerminated, player.errorMessage == nil,
                selectedPlayVariant != nil
            {
                playbackFallbackMessage = nil
                clearPendingRecoveryResumeTime()
                if autoplay {
                    player.play()
                }
                return
            }
            schedulePlaybackRecoveryReload(
                after: pending.message, failedVariant: pending.failedVariant, reason: pending.reason,
                preservedPlaybackIntent: autoplay, resumeOverride: resume)
            return
        }
        guard let fence = state.retryFence else { return }
        let retryRequest = state.retryRequest
        if case .failed = playURLState, selectedPlayVariant == nil, fence == reconnectFence, hasCurrentRecoveryOwner {
            PlayerMetricsLog.record(
                .playbackRecovery, metricsID: detail.bvid, title: detail.title,
                message: "stage=connectivityRestored action=retryPlayURL resume=\(String(format: "%.2fs", pendingRecoveryResumeTime ?? 0))")
            Task { @MainActor [weak self] in
                guard let self, self.reconnectFence == fence, self.hasCurrentRecoveryOwner else { return }
                await PlaybackRecoveryLoad.$request.withValue(retryRequest) {
                    await self.retryPlayURL()
                }
            }
        }
    }

    var playbackAccountScope: String {
        "\(libraryStore.guestModeEnabled ? "guest" : "acct")-\(sessionStore.playbackCredentialVersion)-\(sessionStore.playbackAccountCredentialVersion)-\(sessionStore.accountConfigurationVersion)-\(libraryStore.multiAccountEnabled ? 1 : 0)"
    }

    func currentPlaybackSourceContextScope() -> PlaybackSourceContextScope {
        let region=libraryStore.currentRegionalCDNPreference
        let baseConfig=[
                libraryStore.playbackCDNPreference.rawValue, libraryStore.effectivePlaybackCDNPreference.rawValue,
                libraryStore.currentPlaybackCDNProbeContextKey, libraryStore.playbackStreamSourcePreference.rawValue,
                libraryStore.videoCodecPreference.rawValue, String(libraryStore.forceHardwareDecodeEnabled),
                libraryStore.effectivePlaybackCDNPreference.cacheKey, String(libraryStore.prefersBackupAudioURL),
            ].joined(separator: "|")
        return PlaybackSourceContextScope(accountScope:playbackAccountScope,
            networkGeneration:NetworkPathSnapshot.shared.networkGeneration,
            probeConfiguration:region.isAutomatic ? baseConfig:baseConfig+"|region="+region.storageValue)
    }
    /// Only an actually advertised, hardware-compatible same-quality alternative,
    /// selected by the existing codec preference planner with the original audio track.
    func cleanRedirectTrapAlternative(excluding failed: PlayVariant) -> PlayVariant? {
        guard libraryStore.playbackEnginePreference == .mpv,
              libraryStore.playbackCDNPreference == .automatic,
              playbackContentMode == .video, failed.dynamicRange == .sdr,
              selectedPlayVariant?.id == failed.id,
              failed.videoURL?.isFileURL == false, failed.audioURL != nil,
              !isPlaybackInvalidatedForNavigation, !hasPendingNavigationInterruption,
              !playURLState.isLoading, hasCurrentRecoveryOwner,
              VideoDetailPlaybackRecoveryCoordinator.canReuseDeclaredRouteForContext(
                capturedScope: currentPlayURLContextScope, currentScope: currentPlaybackSourceContextScope()),
              let fallback = HLSVideoRenditionPlanner.codecFallbackVariant(
                startupVariant: failed, playURLData: currentPlayURLData, cdnPreference: .automatic,
                codecPreference: libraryStore.videoCodecPreference, allowsHDRStartupFallback: false,
                declaredAutoHint: libraryStore.automaticPlaybackCDNHostHint(),
                liveFailedHosts: libraryStore.liveFailedRealProbeHosts(),
                liveHealthyUPOSRescueHosts: libraryStore.liveHealthyUPOSRescueHosts(),
                regionalPreference: libraryStore.currentRegionalCDNPreference),
              fallback.id != failed.id, !failedPlayVariantIDs.contains(fallback.id),
              fallback.quality == failed.quality, fallback.dynamicRange == failed.dynamicRange,
              fallback.audioURL == failed.audioURL, fallback.audioStream == failed.audioStream,
              let url = fallback.videoURL, let stream = fallback.videoStream,
              !url.isPCDNOrMCDNURL, DASHAudioRecovery.accepts(url),
              stream.backupPlayURLs.contains(url) || URL(string: stream.baseURL) == url
        else { return nil }
        // Re-evaluate the exact plan used by the next player, not an invented host.
        let plan = MPVDeclaredAutoRoutePlan.resolve(
            primary: URL(string: stream.baseURL), backups: stream.backupPlayURLs, requestedPreference: .automatic,
            hint: libraryStore.automaticPlaybackCDNHostHint(), scope: PlaybackCDNRouteHealthScope.current(),
            liveFailedHosts: libraryStore.liveFailedRealProbeHosts(),
            liveHealthyUPOSRescueHosts: libraryStore.liveHealthyUPOSRescueHosts(),
                regionalPreference: libraryStore.currentRegionalCDNPreference)
        guard plan.orderedURLs.contains(url),
              !(stablePlayerViewModel?.currentStartConfirmedFailedVideoURLs ?? []).contains(url),
              !libraryStore.liveFailedRealProbeHosts().contains(url.host?.lowercased() ?? "") else { return nil }
        return fallback
    }

    func playbackFallbackVariant(excluding failedVariant: PlayVariant) -> PlayVariant? {
        let usesMPVAutoDeclared = libraryStore.playbackEnginePreference == .mpv
            && libraryStore.playbackCDNPreference == .automatic
        let cdnPreference: PlaybackCDNPreference = usesMPVAutoDeclared
            ? .automatic
            : libraryStore.effectivePlaybackCDNPreference
        let declaredAutoHint: MPVDeclaredAutoHostHint? = usesMPVAutoDeclared
            ? libraryStore.automaticPlaybackCDNHostHint()
            : nil
        let avoidedAudioHosts: Set<String> = usesMPVAutoDeclared
            ? libraryStore.liveFailedRealProbeHosts()
            : []
        let liveHealthyUPOSRescueHosts: [String] = usesMPVAutoDeclared
            ? libraryStore.liveHealthyUPOSRescueHosts()
            : []
        let regionalPreference=usesMPVAutoDeclared ? libraryStore.currentRegionalCDNPreference:.automatic
        if let progressive = HLSVideoRenditionPlanner.progressiveFallbackVariant(
            startupVariant: failedVariant, playURLData: currentPlayURLData,
            cdnPreference: cdnPreference,
            codecPreference: libraryStore.videoCodecPreference,
            declaredAutoHint: declaredAutoHint,
            avoidedAudioHosts: avoidedAudioHosts,
            liveHealthyUPOSRescueHosts: liveHealthyUPOSRescueHosts,
            regionalPreference:regionalPreference), !failedPlayVariantIDs.contains(progressive.id)
        {
            return progressive
        }
        if let codecFallback = HLSVideoRenditionPlanner.codecFallbackVariant(
            startupVariant: failedVariant, playURLData: currentPlayURLData,
            cdnPreference: cdnPreference,
            codecPreference: libraryStore.videoCodecPreference, allowsHDRStartupFallback: true,
            declaredAutoHint: declaredAutoHint,
            liveFailedHosts: avoidedAudioHosts,
            liveHealthyUPOSRescueHosts: liveHealthyUPOSRescueHosts,
            regionalPreference:regionalPreference),
            !failedPlayVariantIDs.contains(codecFallback.id)
        {
            return codecFallback
        }
        return PlaybackFallbackVariantSelector.selectAlternateVariant(
            for: failedVariant, failedVariantIDs: failedPlayVariantIDs, sortedVariants: { sortedPlayVariants(playVariants) })
    }
    private func freezeOfflineRecovery(
        message: String, variant: PlayVariant, reason: HLSBridgeFailureReason?, intent: Bool?
    ) -> TimeInterval? {
        let fence = reconnectFence
        guard selectedPlayVariant?.id == variant.id, hasCurrentRecoveryOwner,
              currentPlayURLContextScope == nil || currentPlayURLContextScope?.accountScope == fence.account
        else { return nil }
        let state = offlineRecoveryState
        // A duplicate failure must not rebase an older autoplay intent onto a later pause.
        if let pending = state.pendingOfflineRecovery, pending.fence.owner == fence.owner,
           pending.fence.bvid == fence.bvid, pending.fence.cid == fence.cid,
           pending.fence.videoGeneration == fence.videoGeneration,
           pending.fence.reloadGeneration == fence.reloadGeneration {
            return nil
        }
        let saved = currentPlaybackResumeTime()
        preserveRecoveryResumeTime(saved)
        state.wasNetworkUnavailable = true
        state.pendingOfflineRecovery = VideoDetailOfflineRecoveryState.PendingOfflineRecovery(
            message: message, failedVariant: variant, reason: reason,
            preservedPlaybackIntent: intent ?? currentPlaybackIntent(), resumeTime: saved, fence: fence)
        playbackFallbackMessage = "当前网络不可用，恢复连接后将自动继续播放"
        return saved
    }

    func handlePlaybackError(_ message: String, for failedVariant: PlayVariant) {
        handlePlaybackError(message, reason: nil, for: failedVariant, source: .errorObserver)
    }
    func handlePlaybackError(
        _ message: String, reason: HLSBridgeFailureReason?, for failedVariant: PlayVariant,
        source: VideoDetailPlaybackRecoveryFailureSource = .playerCallback,
        preservedPlaybackIntent: Bool? = nil
    ) {
        if isMacReferenceRoute {return} // The actual submitted reference owner exclusively consumes recovery.
        // Register connectivity observer BEFORE checking offline so first offline failure always auto-reconnects.
        ensurePlaybackConnectivityObserver()
        let isOfflineLocalVariant = failedVariant.videoURL?.isFileURL == true || failedVariant.audioURL?.isFileURL == true
        if !isOfflineLocalVariant, NetworkPathSnapshot.shared.networkUnavailable == true,
            !isPlaybackInvalidatedForNavigation, !hasPendingNavigationInterruption,
            selectedPlayVariant?.id == failedVariant.id
        {
            guard let savedResume = freezeOfflineRecovery(
                message: message, variant: failedVariant, reason: reason, intent: preservedPlaybackIntent)
            else { return }
            recordPlaybackRecoveryStage(
                "offlineFrozen", status: "frozen", attempt: playbackRecoveryAttemptCount,
                failedVariant: failedVariant, reason: reason,
                extraParts: [
                    "source=\(source.rawValue)",
                    "resume=\(String(format: "%.2fs", savedResume))",
                ])
            return
        }
        if let audioDecision = VideoDetailPlaybackRecoveryCoordinator.externalAudioRecoveryDecision(
            message: message, reason: reason, failedVariantID: failedVariant.id,
            selectedVariantID: selectedPlayVariant?.id,
            isPlaybackInvalidatedForNavigation: isPlaybackInvalidatedForNavigation,
            canRequestBoundedPlayURLRefresh: isMPVAutoDeclaredMode && !isOfflineLocalVariant && !playURLState.isLoading)
        {
            guard audioDecision.shouldHandleFailure else { return }
            if audioDecision.action == .reloadPlayURL {
                if let receipt = reason?.audioAttemptReceipt,
                   tryImmediateRedirectAudioCompatibility(failedVariant: failedVariant, receipt: receipt, preservedPlaybackIntent: preservedPlaybackIntent)
                {
                    return
                }
                let refreshKey = currentNoDeclaredCandidatesAttemptKey(cid: selectedCID ?? 0)
                switch noDeclaredCandidatesAttemptOwner.consumeRefresh(for: refreshKey) {
                case .allowRefresh(let token):
                    let didSchedule = schedulePlaybackRecoveryReload(
                        after: message, failedVariant: failedVariant, reason: reason,
                        preservedPlaybackIntent: preservedPlaybackIntent,
                        noDeclaredCandidatesToken: token)
                    if !didSchedule {
                        if let receipt = reason?.audioAttemptReceipt,
                           let audio = failedVariant.audioStream,
                           receipt.authorizesCompatibleAudio(for: audio) {
                            noDeclaredCandidatesAttemptOwner.finishRefresh(for: token)
                            noDeclaredCandidatesAttemptOwner.markFreshExactAudio(
                                for: token.key,
                                scope: currentPlaybackSourceContextScope(),
                                variant: failedVariant,
                                initialPrevious: audio,
                                initialReceipt: receipt)
                            if tryConfirmedAudioCompatibility(
                                failedVariant: failedVariant,
                                receipt: receipt,
                                preservedPlaybackIntent: preservedPlaybackIntent) {
                                return
                            }
                        } else {
                            noDeclaredCandidatesAttemptOwner.refundUnstartedRefresh(for: token)
                        }
                        playbackFallbackMessage = DASHAudioRecovery.exhausted
                    }
                    return
                case .exhausted:
                    if let receipt=reason?.audioAttemptReceipt {
                        if tryConfirmedAudioCompatibility(failedVariant:failedVariant,receipt:receipt,
                            preservedPlaybackIntent:preservedPlaybackIntent) {return}
                        if tryAlternateExhaustedAudioLane(failedVariant:failedVariant,receipt:receipt,
                            preservedPlaybackIntent:preservedPlaybackIntent) {return}
                    }
                    playbackFallbackMessage = DASHAudioRecovery.exhausted
                    return
                }
            }
            playbackFallbackMessage = DASHAudioRecovery.exhausted
            return
        }
        // Bounded single PlayURL refresh per open/retry attempt when MPV `.automatic` has 0 usable declared candidates.
        if isMPVAutoDeclaredMode,
           !isOfflineLocalVariant,
           !isPlaybackInvalidatedForNavigation,
           selectedPlayVariant?.id == failedVariant.id,
           failedVariant.videoURL == nil || message == PlayerEngineError.missingVideoURL.localizedDescription
        {
            guard !playURLState.isLoading else { return }
            let refreshKey = currentNoDeclaredCandidatesAttemptKey(cid: selectedCID ?? 0)
            switch noDeclaredCandidatesAttemptOwner.consumeRefresh(for: refreshKey) {
            case .allowRefresh(let token):
                let didSchedule = schedulePlaybackRecoveryReload(
                    after: message, failedVariant: failedVariant, reason: reason,
                    preservedPlaybackIntent: preservedPlaybackIntent,
                    noDeclaredCandidatesToken: token)
                if !didSchedule {
                    noDeclaredCandidatesAttemptOwner.refundUnstartedRefresh(for: token)
                    playbackFallbackMessage = MPVNoDeclaredCandidatesError.exhausted.localizedDescription
                }
            case .exhausted(let terminalError):
                playbackFallbackMessage = terminalError.localizedDescription
            }
            return
        }
        let routeTrapShortcut = SharedRelayStartupExecution.VideoAlternateProof.matchesRecoveryReason(reason?.underlyingDescription)
        let fallbackVariant = routeTrapShortcut
            ? cleanRedirectTrapAlternative(excluding: failedVariant)
            : playbackFallbackVariant(excluding: failedVariant)
        // A disappeared/stale alternative is handled by the existing coordinator
        // (including duplicate/navigation/scope fences and bounded PlayURL refresh).
        // Do not substitute a lower-quality fallback for this shortcut.
        let decision = playbackRecoveryCoordinator.receiveFailure(
            VideoDetailPlaybackRecoveryInput(
                source: source, message: message, reason: reason, failedVariantID: failedVariant.id,
                selectedVariantID: selectedPlayVariant?.id, hasFallbackVariant: fallbackVariant != nil,
                playURLIsLoading: playURLState.isLoading, recoveryAttemptCount: playbackRecoveryAttemptCount,
                maxRecoveryReloadAttempts: Self.playbackRecoveryReloadAttemptLimit,
                isPlaybackInvalidatedForNavigation: isPlaybackInvalidatedForNavigation,
                hasPendingNavigationInterruption: hasPendingNavigationInterruption))
        guard decision.shouldHandleFailure else {
            recordPlaybackRecoveryDecision(
                decision, source: source, message: message, reason: reason, failedVariant: failedVariant,
                fallbackVariant: fallbackVariant)
            return
        }
        let liveScope = currentPlaybackSourceContextScope()
        let capturedScope = currentPlayURLContextScope
        let usesAutomaticCDN = libraryStore.playbackCDNPreference == .automatic
        let isOfflineVariant = failedVariant.videoURL?.isFileURL == true || failedVariant.audioURL?.isFileURL == true
        let isLiveStream = stablePlayerViewModel?.isLiveStream ?? false
        let isMPVEngine = stablePlayerViewModel?.isUsingMPVEngine ?? false
        let hasPresentedPlayback = stablePlayerViewModel?.hasPresentedPlayback ?? false
        if VideoDetailPlaybackRecoveryCoordinator.allowsSameRepresentationRouteRetry(
            reason: reason,
            hasAttemptedBefore: false,
            usesAutomaticCDNSelection: usesAutomaticCDN,
            isVideoMode: playbackContentMode == .video,
            isOffline: isOfflineVariant,
            isLiveStream: isLiveStream,
            isMPVEngine: isMPVEngine,
            hasPresentedPlayback: hasPresentedPlayback)
        {
            guard let capturedScope,
                  VideoDetailPlaybackRecoveryCoordinator.canReuseDeclaredRouteForContext(
                    capturedScope: capturedScope, currentScope: liveScope)
            else {
                // Scope missing or changed (account/credential/config/guest/network):
                // never replay old signed declared URLs or spend the new context's budget.
                chainFailedVideoURLMemory.clear()
                let didScheduleReload = schedulePlaybackRecoveryReload(
                    after: message, failedVariant: failedVariant, reason: reason,
                    preservedPlaybackIntent: preservedPlaybackIntent)
                recordPlaybackRecoveryStage(
                    "sameRepRouteScopeMismatch",
                    status: didScheduleReload ? "reloadScheduled" : "skipped",
                    attempt: playbackRecoveryAttemptCount,
                    failedVariant: failedVariant,
                    reason: reason,
                    extraParts: [
                        "source=\(source.rawValue)",
                        "hasCapturedScope=\(capturedScope != nil)",
                    ])
                if didScheduleReload { return }
                recordPlaybackRecoveryDecision(
                    decision, source: source, message: message, reason: reason, failedVariant: failedVariant,
                    fallbackVariant: fallbackVariant)
                return
            }
            let routeRetryKey = SameRepresentationRouteRetryBudget.Key(
                videoID: detail.bvid.isEmpty ? "aid:\(detail.aid ?? 0)" : detail.bvid,
                cid: selectedCID ?? 0,
                accountScope: capturedScope.accountScope,
                networkGeneration: capturedScope.networkGeneration)
            let failedVideoChainKey = MPVChainFailedVideoURLMemory.Key.make(
                bvid: detail.bvid,
                cid: selectedCID ?? 0,
                videoStream: failedVariant.videoStream,
                accountScope: capturedScope.accountScope,
                networkGeneration: capturedScope.networkGeneration)
            chainFailedVideoURLMemory.validate(against: failedVideoChainKey)
            var failedVideoURLs = stablePlayerViewModel?.currentStartConfirmedFailedVideoURLs ?? []
            let provenDirectURL = (reason?.directVideoOpenReceipt?.exactURL).flatMap { url in
                SameRepresentationRouteCandidateSelector.declaresExactVideoURL(url, stream: failedVariant.videoStream) ? url : nil
            }
            if let failedURL = provenDirectURL ?? failedVariant.videoURL {
                failedVideoURLs.insert(failedURL)
            }
            chainFailedVideoURLMemory.record(failedVideoURLs, for: failedVideoChainKey)
            if !sameRepresentationRouteRetryBudget.hasSpent(for: routeRetryKey),
               let alternateVariant = SameRepresentationRouteCandidateSelector.selectAlternateVariant(
                    for: failedVariant,
                    confirmedFailedDirectURL: provenDirectURL,
                    usesAutomaticCDNSelection: usesAutomaticCDN,
                    excludedURLs: chainFailedVideoURLMemory.urls(for: failedVideoChainKey),
                    rankCandidates: { candidates in
                        let scope = PlaybackCDNRouteHealthScope.current()
                        return SameRepresentationRouteCandidateSelector.rankByReadOnlyHealth(candidates) { host in
                            PlaybackCDNRouteHealthStore.shared.summary(host: host, scope: scope)
                        }
                    })
            {
                sameRepresentationRouteRetryBudget.markSpent(for: routeRetryKey)
                failedPlayVariantIDs.insert(failedVariant.id)
                let resumeTime = currentPlaybackResumeTime()
                let shouldResumePlayback = preservedPlaybackIntent ?? currentPlaybackIntent()
                let playbackRate = stablePlayerViewModel?.playbackRate ?? .x10
                let fromHost = provenDirectURL.map { SharedAudioProbeTransportTrace.hostKind($0.host) }
                    ?? PlayerPerformanceCopyTextFormatter.redactedURLHost(from: failedVariant.videoURL?.absoluteString ?? "") ?? "-"
                let toHost = PlayerPerformanceCopyTextFormatter.redactedURLHost(from: alternateVariant.videoURL?.absoluteString ?? "") ?? "-"
                recordPlaybackRecoveryStage(
                    "sameRepRouteRetry", status: "done", attempt: playbackRecoveryAttemptCount,
                    failedVariant: failedVariant, reason: reason,
                    extraParts: [
                        "source=\(source.rawValue)",
                        "videoOnlyProof=\(provenDirectURL != nil)",
                        "fromHost=\(diagnosticToken(fromHost))",
                        "toHost=\(diagnosticToken(toHost))",
                        "resume=\(String(format: "%.2fs", resumeTime))",
                        "autoplay=\(shouldResumePlayback)",
                    ])
                selectedPlayVariant = alternateVariant
                updateStablePlayerViewModelIfNeeded(
                    resumeTimeOverride: resumeTime, shouldResumePlayback: shouldResumePlayback,
                    playbackRateOverride: playbackRate, preservesPreviousPlayerUntilFirstFrame: true)
                return
            }
        }
        recordPlaybackRecoveryDecision(
            decision, source: source, message: message, reason: reason, failedVariant: failedVariant,
            fallbackVariant: fallbackVariant)
        if decision.shouldMarkFailedVariant { failedPlayVariantIDs.insert(failedVariant.id) }
        if decision.shouldRefreshCDN {
            // Recover this playback, but keep the app-wide recommendation measurement-driven.
            PlaybackCDNProbeCoordinator.shared.refreshForPlaybackPressure(
                libraryStore: libraryStore, owner: self)
        }
        switch decision.action {
        case .ignore: return
        case .reloadPlayURL:
            schedulePlaybackRecoveryReload(
                after: message, failedVariant: failedVariant, reason: reason,
                preservedPlaybackIntent: preservedPlaybackIntent)
        case .exhausted: playbackFallbackMessage = "当前线路多次恢复失败，请稍后重试或手动切换清晰度"
        case .switchVariant:
            guard let fallbackVariant else {
                schedulePlaybackRecoveryReload(
                    after: message, failedVariant: failedVariant, reason: reason,
                    preservedPlaybackIntent: preservedPlaybackIntent)
                return
            }
            let resumeTime = currentPlaybackResumeTime()
            let shouldResumePlayback = preservedPlaybackIntent ?? currentPlaybackIntent()
            let playbackRate = stablePlayerViewModel?.playbackRate ?? .x10
            let fallbackContext = VideoDetailPlaybackFallbackContext(
                failedVariant: failedVariant, fallbackVariant: fallbackVariant)
            PlayerMetricsLog.logger.error(
                "playbackFallback \(fallbackContext.logDescription, privacy: .public) error=\(message, privacy: .public)"
            )
            playbackFallbackMessage = fallbackContext.userMessage
            recordPlaybackRecoveryStage(
                "fallbackApplied", status: "done", attempt: playbackRecoveryAttemptCount, failedVariant: failedVariant,
                reason: reason,
                extraParts: fallbackContext.metricParts + [
                    "resume=\(String(format: "%.2fs", resumeTime))", "autoplay=\(shouldResumePlayback)",
                ])
            selectedPlayVariant = fallbackVariant
            updateStablePlayerViewModelIfNeeded(
                resumeTimeOverride: resumeTime, shouldResumePlayback: shouldResumePlayback,
                playbackRateOverride: playbackRate, preservesPreviousPlayerUntilFirstFrame: true)
        }
    }
    private func recordPlaybackRecoveryDecision(
        _ decision: VideoDetailPlaybackRecoveryDecision, source: VideoDetailPlaybackRecoveryFailureSource,
        message: String, reason: HLSBridgeFailureReason?, failedVariant: PlayVariant, fallbackVariant: PlayVariant?
    ) {
        let (stage, status): (String, String) =
            switch decision.action {
            case .ignore: ("ignored", "ignored")
            case .reloadPlayURL: ("reloadScheduled", "started")
            case .switchVariant: ("fallbackVariant", "started")
            case .exhausted: ("exhausted", "exhausted")
            }
        var parts = playbackRecoveryMetricParts(
            stage: stage, status: status, source: source, attempt: playbackRecoveryAttemptCount,
            failedVariant: failedVariant, reason: reason)
        if let fallbackVariant {
            parts.append(
                contentsOf: VideoDetailPlaybackFallbackContext(
                    failedVariant: failedVariant, fallbackVariant: fallbackVariant
                ).metricParts)
        }
        if decision.shouldRefreshCDN { parts.append("cdnRefresh=queued") }
        if case .ignore(let ignoreReason) = decision.action { parts.append("ignore=\(ignoreReason.rawValue)") }
        parts.append("error=\(diagnosticToken(message))")
        PlayerMetricsLog.record(
            .playbackRecovery, metricsID: detail.bvid, title: detail.title, message: parts.joined(separator: " "))
    }
    private func recordPlaybackRecoveryStage(
        _ stage: String, status: String, attempt: Int, failedVariant: PlayVariant, reason: HLSBridgeFailureReason?,
        extraParts: [String] = []
    ) {
        let parts =
            playbackRecoveryMetricParts(
                stage: stage, status: status, source: nil, attempt: attempt, failedVariant: failedVariant,
                reason: reason) + extraParts
        PlayerMetricsLog.record(
            .playbackRecovery, metricsID: detail.bvid, title: detail.title, message: parts.joined(separator: " "))
    }
    private func playbackRecoveryMetricParts(
        stage: String, status: String, source: VideoDetailPlaybackRecoveryFailureSource?, attempt: Int,
        failedVariant: PlayVariant, reason: HLSBridgeFailureReason?
    ) -> [String] {
        var parts = [
            "stage=\(stage)", "status=\(status)", "attempt=\(attempt)", "q=\(failedVariant.quality)",
            "variant=\(PlayerPerformanceCopyTextFormatter.redactedVariantToken(failedVariant.id))",
            "codec=\(diagnosticToken(failedVariant.codec ?? "-"))",
            "range=\(failedVariant.dynamicRange.rawValue)",
        ]
        if let variantHost = PlayerPerformanceCopyTextFormatter.redactedURLHost(from: failedVariant.id)
            ?? failedVariant.videoURL?.host?.lowercased()
        {
            parts.append("variantHost=\(diagnosticToken(variantHost))")
        }
        if let source { parts.append("source=\(source.rawValue)") }
        if let reason {
            parts.append("reason=\(reason.category.rawValue)")
            parts.append("layer=\(reason.layer.rawValue)")
            if let statusCode = reason.statusCode { parts.append("http=\(statusCode)") }
            if let host = reason.urlHost, !host.isEmpty { parts.append("host=\(diagnosticToken(host))") }
        } else {
            parts.append("reason=message")
        }
        return parts
    }
    @discardableResult func schedulePlaybackRecoveryReload(
        after message: String, failedVariant: PlayVariant, reason: HLSBridgeFailureReason? = nil,
        preservedPlaybackIntent: Bool? = nil, resumeOverride: TimeInterval? = nil,
        noDeclaredCandidatesToken: MPVNoDeclaredCandidatesRefreshToken? = nil
    ) -> Bool {
        ensurePlaybackConnectivityObserver()
        let isOfflineLocalVariant = failedVariant.videoURL?.isFileURL == true || failedVariant.audioURL?.isFileURL == true
        if !isOfflineLocalVariant, NetworkPathSnapshot.shared.networkUnavailable == true,
            !isPlaybackInvalidatedForNavigation
        {
            guard let savedResume = freezeOfflineRecovery(
                message: message, variant: failedVariant, reason: reason, intent: preservedPlaybackIntent)
            else { return false }
            recordPlaybackRecoveryStage(
                "reloadFrozenOffline", status: "frozen", attempt: playbackRecoveryAttemptCount,
                failedVariant: failedVariant, reason: reason,
                extraParts: ["resume=\(String(format: "%.2fs", savedResume))"])
            return false
        }
        guard SharedPlaybackRefreshPolicy.hasPlayURLBudget(
            attemptCount: playbackRecoveryAttemptCount, limit: Self.playbackRecoveryReloadAttemptLimit,
            isLoading: playURLState.isLoading), !isPlaybackInvalidatedForNavigation
        else { return false }
        playbackRecoveryAttemptCount += 1
        let attempt = playbackRecoveryAttemptCount
        if noDeclaredCandidatesToken == nil, reason?.category != .externalAudioExhausted {
            noDeclaredCandidatesAttemptOwner.resetAbandonedImmediateCompatibilityForNonAudioReload()
        }
        let resumeTime = resumeOverride ?? currentPlaybackResumeTime()
        preserveRecoveryResumeTime(resumeTime)
        let shouldResumePlayback = preservedPlaybackIntent ?? currentPlaybackIntent()
        let account = playbackAccountScope
        let audioExhaustionStream = reason?.category == .externalAudioExhausted && noDeclaredCandidatesToken != nil
            ? failedVariant.audioStream : nil
        let audioExhaustionScope = audioExhaustionStream != nil ? currentPlaybackSourceContextScope() : nil
        let audioReceipt:SharedAudioAttemptReceipt? = {
            guard audioExhaustionStream != nil,selectedPlayVariant==failedVariant,
                  currentPlayURLContextScope==audioExhaustionScope,
                  let receipt=reason?.audioAttemptReceipt,receipt.isValid,receipt.matchesDeclaredStream(audioExhaustionStream) else{return nil}
            return receipt
        }()
        // Valid native receipts preserve exact video/audio even if some candidates
        // were unattempted. Only exhausted evidence authorizes compatibility.
        let confirmedAudioExhaustionVariant = audioExhaustionStream != nil && selectedPlayVariant==failedVariant
            && currentPlayURLContextScope==audioExhaustionScope ? failedVariant:nil
        // This still owns the initial manifest. Capture actual authenticated
        // lane provenance before cache invalidation and the existing fresh task.
        if let noDeclaredCandidatesToken,let audioReceipt,let stream=confirmedAudioExhaustionVariant?.audioStream {
            noDeclaredCandidatesAttemptOwner.noteInitialExhaustionOrigin(for:noDeclaredCandidatesToken,failed:stream,
                receipt:audioReceipt,origin:currentPlayURLData?.audioRecoveryLaneOrigin)
        }
        let playbackRate = stablePlayerViewModel?.playbackRate ?? .x10
        let audioControls = confirmedAudioExhaustionVariant != nil ? PlaybackRecoveryLoad.AudioControls(stablePlayerViewModel) : nil
        let (aid, bvid, cid, failedVariantID) = (detail.aid, detail.bvid, selectedCID, failedVariant.id)
        cancelPlaybackRecoveryReloadTask(advancesGeneration: false)
        playbackRecoveryReloadGeneration += 1
        let generation = playbackRecoveryReloadGeneration
        let videoGeneration = startupPlayURLGeneration
        playbackFallbackMessage = {
            if let category = reason?.category {
                switch category {
                case .authDenied: return "播放鉴权失效，正在重新获取播放地址（第 \(attempt) 次）"
                case .urlExpired: return "播放地址可能已过期，正在重新获取播放地址（第 \(attempt) 次）"
                case .rateLimited: return "当前 CDN 被临时限制，正在换线重试（第 \(attempt) 次）"
                default: break
                }
            }
            let expired = message.contains("播放地址已过期") || message.contains("重新获取播放地址")
            return expired ? "播放地址可能已过期，正在重新获取播放地址（第 \(attempt) 次）" : "当前线路播放失败，正在重新获取播放地址（第 \(attempt) 次）"
        }()
        let reasonText: String = {
            guard let reason else { return "reason=unknown" }
            var p = ["reason=\(reason.category.rawValue)", "layer=\(reason.layer.rawValue)"]
            if let sc = reason.statusCode { p.append("status=\(sc)") }
            if let host = reason.urlHost, !host.isEmpty { p.append("host=\(host)") }
            if let rng = reason.rangeDescription, !rng.isEmpty { p.append("range=\(rng)") }
            return p.joined(separator: " ")
        }()
        PlayerMetricsLog.record(
            .failed, metricsID: bvid, title: detail.title,
            message: "recoveryReload attempt=\(attempt) q=\(failedVariant.quality) \(reasonText) error=\(message)")
        recordPlaybackRecoveryStage(
            "reloadScheduled", status: "started", attempt: attempt, failedVariant: failedVariant, reason: reason,
            extraParts: ["resume=\(String(format: "%.2fs", resumeTime))", "autoplay=\(shouldResumePlayback)"])
        selectedPlayVariant = nil
        stopAndClearStablePlayer()
        finishPlaybackStartupWaiters(with: nil)
        playURLState = .idle
        let recoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.playbackRecoveryReloadGeneration == generation { self.playbackRecoveryReloadTask = nil }
                if let noDeclaredCandidatesToken {
                    self.noDeclaredCandidatesAttemptOwner.finishRefresh(for: noDeclaredCandidatesToken)
                }
            }
            let isStillCurrent = {
                let matchesNoCandidateToken: Bool
                if let noDeclaredCandidatesToken {
                    matchesNoCandidateToken = self.noDeclaredCandidatesAttemptOwner.isCurrent(
                        noDeclaredCandidatesToken,
                        against: self.currentNoDeclaredCandidatesAttemptKey(cid: cid))
                } else {
                    matchesNoCandidateToken = true
                }
                return !Task.isCancelled && matchesNoCandidateToken
                    && self.hasActiveRecoveryReloadOwner(
                        generation: generation, videoGeneration: videoGeneration,
                        aid: aid, bvid: bvid, cid: cid, account: account)
                    && self.hasCurrentRecoveryOwner && self.stablePlayerViewModel == nil
                    && (self.selectedPlayVariant?.id == failedVariantID || self.selectedPlayVariant == nil)
            }
            let failIfAbandonedInPlace = {
                if !Task.isCancelled,
                    self.hasActiveRecoveryReloadOwner(
                        generation: generation, videoGeneration: videoGeneration,
                        aid: aid, bvid: bvid, cid: cid, account: account),
                    self.selectedPlayVariant == nil, self.playURLState == .idle
                {
                    self.playURLState = .failed(message)
                }
            }
            let invalidationOutcome = await PlaybackRecoveryReloadExecutor.invalidateForReload(
                isStillCurrent: isStillCurrent,
                onStale: failIfAbandonedInPlace,
                invalidatePlayURLCache: { await PlayURLCache.shared.invalidate(bvid: bvid, cid: cid) },
                invalidatePreloadCache: { await VideoPreloadCenter.shared.invalidatePlayURLCache(for: bvid, cid: cid) },
                clearPlayURLFailures: { await self.api.clearCachedPlayURLFailures(bvid: bvid, cid: cid) }
            )
            guard invalidationOutcome == .proceed else { return }
            self.recordPlaybackRecoveryStage(
                "cacheInvalidated", status: "done", attempt: attempt, failedVariant: failedVariant, reason: reason)
            self.cancelStartupPlayURLTask()
            self.recordPlaybackRecoveryStage(
                "playURLReloadStart", status: "started", attempt: attempt, failedVariant: failedVariant, reason: reason)
            let request = PlaybackRecoveryLoad.Request(
                account: account, aid: aid, bvid: bvid, cid: cid, generation: generation,
                autoplay: shouldResumePlayback, resumeTime: resumeTime, rate: playbackRate.rawValue,
                audioExhaustionStream:audioExhaustionStream,audioExhaustionScope:audioExhaustionScope,
                confirmedAudioExhaustionVariant:confirmedAudioExhaustionVariant,
                audioExhaustionFailedURLs:audioReceipt?.exactFailedURLs ?? [],
                audioHasConfirmedExhaustion:audioReceipt?.authorizesCompatibleAudio(for:audioExhaustionStream)==true,
                audioExhaustionReceipt:audioReceipt, audioControls:audioControls)
            await PlaybackRecoveryLoad.$request.withValue(request) {
                await self.loadPlayURL(entryIntent: .recovery)
            }
            guard !Task.isCancelled, !self.isPlaybackInvalidatedForNavigation,
                self.playbackRecoveryReloadGeneration == generation, self.isCurrentVideoContext(aid: aid, bvid: bvid),
                self.playbackAccountScope == account,
                self.selectedCID == cid, self.selectedPlayVariant?.isPlayable == true
            else { return }
            self.recordPlaybackRecoveryStage(
                "playerRecreated", status: "started", attempt: attempt, failedVariant: failedVariant, reason: reason,
                extraParts: ["selectedQ=\(self.selectedPlayVariant?.quality ?? 0)"])
        }
        playbackRecoveryReloadTask = recoveryTask
        if let noDeclaredCandidatesToken {
            noDeclaredCandidatesAttemptOwner.attachRefreshCancellation(for: noDeclaredCandidatesToken) {
                recoveryTask.cancel()
            }
        }
        return true
    }
    func cancelPlaybackRecoveryReloadTask(advancesGeneration: Bool = true) {
        playbackRecoveryReloadTask?.cancel()
        playbackRecoveryReloadTask = nil
        if advancesGeneration { playbackRecoveryReloadGeneration += 1 }
    }
    func prepareHistoryResumeBeforeApplyingPlayURL(
        _ data: PlayURLData, cid: Int, allowsCIDRedirect: Bool = true
    ) async -> Bool {
        guard stablePlayerViewModel == nil, playbackOptions.resumesPlaybackHistory else { return false }
        let allowsCIDRedirect = allowsCIDRedirect && !hasEvictedNavigationPage
        let staleEvictedAccount = hasEvictedNavigationPage && currentEvictedNavigationIntent == nil
        discardPendingCloudHistoryIfStale()
        if staleEvictedAccount {
            // The retained page is still authoritative, but prior account progress
            // (including history embedded in its old detail seed) is not.
            pendingPlaybackHistoryResumeTime = nil
            pendingPlaybackHistoryResumeCID = nil
            didResolveCloudHistoryResume = false
        }
        if VideoDetailPlaybackHistorySelectionPolicy.preservesManualPage(
            manuallySelectedCID: manuallySelectedPageCID, currentCID: cid)
        {
            if !staleEvictedAccount, pendingPlaybackHistoryResumeTime == nil,
                let resumeTime = libraryStore.localPlaybackResumeTime(
                    for: detail, cid: cid, duration: resumeDurationHint(for: cid))
            {
                setPendingPlaybackHistoryResumeTime(resumeTime, cid: cid)
            }
            return false
        }
        let usesMainHistory =
            sessionStore.credentialSnapshot(for: .historyRead, multiAccountEnabled: libraryStore.multiAccountEnabled)
            .accountMID == sessionStore.mainAccountMID
        let durationHint = detail.duration.map(TimeInterval.init)
        let minimumProgress = TimeInterval(libraryStore.playbackHistorySyncThresholdSeconds)
        if allowsCIDRedirect {
            if redirectToHistoryCIDIfNeeded(data.lastPlayCID, currentCID: cid) { return true }
            if usesMainHistory, redirectToHistoryCIDIfNeeded(detail.historyCID, currentCID: cid) { return true }
            if let localProgress = libraryStore.localPlaybackProgress(for: detail, duration: durationHint),
                redirectToHistoryCIDIfNeeded(localProgress.cid, currentCID: cid)
            {
                return true
            }
        }
        if !staleEvictedAccount,
            let resumeTime = libraryStore.localPlaybackResumeTime(for: detail, cid: cid, duration: durationHint) {
            setPendingPlaybackHistoryResumeTime(resumeTime, cid: cid)
            return false
        }
        if canUseHistoryProgress(lastPlayCID: data.lastPlayCID, currentCID: cid, allowsCIDRedirect: allowsCIDRedirect),
           let resumeTime = data.resumeTime(duration: durationHint, minimumProgress: minimumProgress)
        {
            setPendingPlaybackHistoryResumeTime(resumeTime, cid: cid)
            return false
        }
        if !staleEvictedAccount, usesMainHistory, let resumeTime = detail.historyResumeTime, resumeTime >= minimumProgress,
            detail.historyCID == nil || detail.historyCID == cid
        {
            setPendingPlaybackHistoryResumeTime(resumeTime, cid: cid)
            return false
        }
        guard pendingPlaybackHistoryResumeTime == nil else { return false }
        let loadStartedAt = playURLLoadStartTime
        let aid = detail.aid
        let bvid = detail.bvid
        await prepareCloudHistoryResumeIfNeeded(currentCID: cid, allowsCIDRedirect: allowsCIDRedirect)
        guard !Task.isCancelled, playURLLoadStartTime == loadStartedAt,
            isCurrentVideoContext(aid: aid, bvid: bvid)
        else { return false }
        return allowsCIDRedirect && selectedCID != cid
    }
    func consumePendingPlaybackHistoryResumeTime(for cid: Int?) -> TimeInterval? {
        discardPendingCloudHistoryIfStale()
        guard stablePlayerViewModel == nil, let resumeTime = pendingPlaybackHistoryResumeTime, resumeTime > 0.25 else {
            return nil
        }
        if let pendingCID = pendingPlaybackHistoryResumeCID, let cid, pendingCID != cid { return nil }
        pendingPlaybackHistoryResumeTime = nil
        pendingPlaybackHistoryResumeCID = nil
        return resumeTime
    }
    private var resolvedCloudHistoryAID: Int? {
        if let aid = detail.aid, aid > 0 { return aid }
        if let converted = BiliVideoID.bvToAV(detail.bvid), converted > 0 { return converted }
        return nil
    }
    func canUseHistoryProgress(lastPlayCID: Int?, currentCID: Int, allowsCIDRedirect: Bool) -> Bool {
        SharedCloudHistoryResumePolicy.canUse(lastPlayCID:lastPlayCID,currentCID:currentCID,
            pages:detail.pages?.map(\.cid),allowsCIDRedirect:allowsCIDRedirect)
    }
    private func prepareCloudHistoryResumeIfNeeded(currentCID: Int, allowsCIDRedirect: Bool) async {
        guard manuallySelectedPageCID == nil, !didResolveCloudHistoryResume, let aid = resolvedCloudHistoryAID,
            let request = api.cloudHistoryReadRequest()
        else { return }
        let hadEvictedIntent = currentEvictedNavigationIntent != nil
        let hasExactNavigationResume = hadEvictedIntent && pendingNavigationResumeTime != nil
        guard !hasExactNavigationResume else { return }
        let bvid = detail.bvid
        beginCloudHistoryResumeFetchIfNeeded()
        guard let fetch = cloudHistoryResumeFetch, fetch.aid == aid, fetch.identity == request.identity else { return }
        didResolveCloudHistoryResume = true
        let task = fetch.task
        let loadStartedAt = playURLLoadStartTime
        let grace = SharedCloudHistoryResumePolicy.grace(PlaybackEnvironment.current.preferredCloudHistoryStartupGrace,
            scheduling:.boundedGrace)
        let finishedInTime = await PendingTaskDeadline.finishes(task, within: grace)
        if cloudHistoryResumeFetch?.id == fetch.id { cloudHistoryResumeFetch = nil }
        guard playURLLoadStartTime == loadStartedAt else { return }
        if finishedInTime {
            let history = await task.value
            guard let history, !Task.isCancelled, playURLLoadStartTime == loadStartedAt,
                (currentEvictedNavigationIntent != nil) == hadEvictedIntent,
                !(hadEvictedIntent && pendingNavigationResumeTime != nil),
                canApplyCloudHistoryResume(identity: fetch.identity, currentCID: currentCID, bvid: bvid),
                canUseHistoryProgress(lastPlayCID: history.lastPlayCid, currentCID: currentCID,
                    allowsCIDRedirect: allowsCIDRedirect)
            else { return }
            let targetCID = matchingHistoryCID(history.lastPlayCid) ?? currentCID
            if let resumeTime = history.resumeTime(
                duration: detail.duration.map(TimeInterval.init),
                minimumProgress: TimeInterval(libraryStore.playbackHistorySyncThresholdSeconds))
            {
                setPendingPlaybackHistoryResumeTime(resumeTime, cid: targetCID, cloudIdentity: fetch.identity)
            }
            if allowsCIDRedirect, targetCID != currentCID { selectedCID = targetCID }
        } else {
            PlayerMetricsLog.logger.info(
                "cloudHistoryResumeDeferred graceMs=\(grace / 1_000_000) aid=\(aid, privacy: .public)")
            PlayerMetricsLog.record(.manifestStage, metricsID: bvid,
                message: "cloudHistoryResumeDeferred graceMs=\(grace / 1_000_000) aid=\(aid)")
            Task { @MainActor [weak self] in
                let history = await task.value
                guard let self, !task.isCancelled, self.playURLLoadStartTime == loadStartedAt,
                      (hadEvictedIntent || self.currentEvictedNavigationIntent == nil),
                      !(hadEvictedIntent && self.pendingNavigationResumeTime != nil) else { return }
                self.applyLateCloudHistory(history, identity: fetch.identity, currentCID: currentCID, bvid: bvid,
                    allowsCIDRedirect: allowsCIDRedirect)
            }
        }
    }
    private func canApplyCloudHistoryResume(identity: CloudHistoryReadIdentity, currentCID: Int, bvid: String) -> Bool {
        !isPlaybackInvalidatedForNavigation && detail.bvid == bvid && selectedCID == currentCID
            && manuallySelectedPageCID == nil && api.cloudHistoryReadRequest()?.identity == identity
    }
    func applyLateCloudHistory(_ history: VideoHistoryProgress?, identity: CloudHistoryReadIdentity,
        currentCID: Int, bvid: String, allowsCIDRedirect: Bool = true
    ) {
        let allowsCIDRedirect = allowsCIDRedirect && !hasEvictedNavigationPage
        guard let history, canApplyCloudHistoryResume(identity: identity, currentCID: currentCID, bvid: bvid),
              canUseHistoryProgress(lastPlayCID: history.lastPlayCid, currentCID: currentCID,
                  allowsCIDRedirect: allowsCIDRedirect) else {
            return
        }
        let targetCID = matchingHistoryCID(history.lastPlayCid) ?? currentCID
        let loadStartedAt = playURLLoadStartTime
        let durationHint = detail.duration.map(TimeInterval.init)
        let resumeTime = history.resumeTime(
            duration: durationHint, minimumProgress: TimeInterval(libraryStore.playbackHistorySyncThresholdSeconds))
        guard let player = stablePlayerViewModel, !player.isTerminated else {
            if let resumeTime {
                setPendingPlaybackHistoryResumeTime(resumeTime, cid: targetCID, cloudIdentity: identity)
            }
            if allowsCIDRedirect, targetCID != currentCID {
                selectedCID = targetCID
                Task { @MainActor [weak self] in
                    guard let self, self.playURLLoadStartTime == loadStartedAt,
                        self.canApplyCloudHistoryResume(identity: identity, currentCID: targetCID, bvid: bvid)
                    else { return }
                    await self.loadPlayURL(entryIntent: .historyContinuation)
                }
            }
            return
        }
        guard let resumeTime, SharedCloudHistoryResumePolicy.canApplyLate(targetCID:targetCID,currentCID:currentCID,
            resumeTime:resumeTime,currentTime:player.currentTime,userInteracted:player.lastUserSeekAt != nil)
        else {
            PlayerMetricsLog.logger.info(
                "cloudHistoryLateResumeSkipped bvid=\(bvid, privacy: .public) targetCID=\(targetCID) currentCID=\(currentCID)"
            )
            return
        }
        Task { @MainActor [weak self, weak player] in
            let deadline = ContinuousClock.now + .seconds(2)
            while let player, !player.isTerminated, !player.hasPresentedPlayback, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard let self, let player, !player.isTerminated, self.stablePlayerViewModel === player,
                self.playURLLoadStartTime == loadStartedAt,
                self.canApplyCloudHistoryResume(identity: identity, currentCID: currentCID, bvid: bvid),
                player.lastUserSeekAt == nil, player.currentTime < resumeTime
            else { return }
            let duration = player.duration ?? self.detail.duration.map(TimeInterval.init) ?? 0
            guard duration > 0 else { return }
            player.seek(to: min(max(resumeTime / duration, 0), 1))
            PlayerMetricsLog.logger.info(
                "cloudHistoryLateResumeApplied bvid=\(bvid, privacy: .public) target=\(resumeTime, format: .fixed(precision: 2))"
            )
        }
    }
    func beginCloudHistoryResumeFetchIfNeeded() {
        discardPendingCloudHistoryIfStale()
        guard playbackOptions.resumesPlaybackHistory, manuallySelectedPageCID == nil, !didResolveCloudHistoryResume,
            pendingPlaybackHistoryResumeTime == nil, let aid = resolvedCloudHistoryAID, aid > 0,
            let request = api.cloudHistoryReadRequest()
        else { return }
        if cloudHistoryResumeFetch?.aid == aid, cloudHistoryResumeFetch?.identity == request.identity { return }
        cloudHistoryResumeFetch?.task.cancel()
        let api = api
        let task = Task(priority: .userInitiated) {
            await VideoPreloadCenter.shared.cloudHistoryProgress(for: aid, request: request, api: api)
        }
        cloudHistoryResumeFetch = CloudHistoryResumeFetch(aid: aid, identity: request.identity, task: task)
    }
    private func redirectToHistoryCIDIfNeeded(_ rawCID: Int?, currentCID: Int) -> Bool {
        guard let targetCID = matchingHistoryCID(rawCID), targetCID != currentCID else { return false }
        selectedCID = targetCID
        return true
    }
    private func matchingHistoryCID(_ rawCID: Int?) -> Int? {
        SharedCloudHistoryResumePolicy.matchingCID(rawCID,pages:detail.pages?.map(\.cid))
    }
    private func setPendingPlaybackHistoryResumeTime(_ resumeTime: TimeInterval, cid: Int?,
        cloudIdentity: CloudHistoryReadIdentity? = nil
    ) {
        pendingPlaybackHistoryResumeTime = resumeTime
        pendingPlaybackHistoryResumeCID = cid
        pendingCloudHistoryIdentity = cloudIdentity
    }
    private func discardPendingCloudHistoryIfStale() {
        guard let identity = pendingCloudHistoryIdentity, api.cloudHistoryReadRequest()?.identity != identity else {
            return
        }
        pendingPlaybackHistoryResumeTime = nil
        pendingPlaybackHistoryResumeCID = nil
        pendingCloudHistoryIdentity = nil
    }
    @discardableResult func applyResumeTimeToCurrentPlayerIfPossible(
        _ resumeTime: TimeInterval, reason: String, shouldResumePlayback: Bool?, playbackRateOverride: BiliPlaybackRate?
    ) -> Bool {
        let sourceTitle = resumeSourceTitle(for: reason)
        let signpostState = PlayerMetricsLog.beginSignpostedInterval(
            "VideoDetailResume",
            message: "source=\(sourceTitle) reason=\(reason) target=\(String(format: "%.2f", resumeTime))")
        var signpostMessage = "source=\(sourceTitle) pending"
        defer { PlayerMetricsLog.endSignpostedInterval("VideoDetailResume", signpostState, message: signpostMessage) }
        guard let player = stablePlayerViewModel else {
            updateResumeDiagnostics(
                source: sourceTitle, targetTime: resumeTime, cid: selectedCID, status: "等待播放器", reason: reason)
            signpostMessage = "source=\(sourceTitle) waiting player"
            return false
        }
        let snapshot = player.playbackSnapshot()
        let currentTime = max(snapshot.currentTime ?? 0, player.currentTime)
        guard currentTime.isFinite else {
            updateResumeDiagnostics(
                source: sourceTitle, targetTime: resumeTime, cid: selectedCID, status: "等待时间轴", reason: reason)
            signpostMessage = "source=\(sourceTitle) waiting timeline"
            return false
        }
        guard resumeTime > currentTime + 2 else {
            updateResumeDiagnostics(
                source: sourceTitle, targetTime: resumeTime, cid: selectedCID, status: "跳过，当前位置更新", reason: reason,
                currentTime: currentTime)
            signpostMessage = "source=\(sourceTitle) stale"
            return false
        }
        if let playbackRateOverride { player.setPlaybackRate(playbackRateOverride) }
        let wasPlaying = shouldResumePlayback ?? (player.wantsAutoplay || player.isPlaying || snapshot.isPlaying)
        let didApply = player.applyStartupResumeTime(resumeTime, reason: reason)
        updateResumeDiagnostics(
            source: sourceTitle, targetTime: resumeTime, cid: selectedCID,
            status: didApply ? "已提交并完成 seek" : "已排队等待播放器就绪", reason: reason, currentTime: currentTime)
        signpostMessage = "source=\(sourceTitle) \(didApply ? "applied" : "queued")"
        if wasPlaying {
            player.setPlaybackIntent(true)
            player.resumePlaybackAfterUserSeek()
        }
        return didApply
    }
    func currentPlaybackResumeTime() -> TimeInterval {
        guard let player = stablePlayerViewModel else { return pendingRecoveryResumeTime ?? 0 }
        if player.lastUserSeekAt != nil {
            // The player clock rejects stale engine samples after a forced seek.
            if player.isUserSeeking, let target = player.lastExplicitSeekTarget { return target }
            return player.currentTime.isFinite ? max(0, player.currentTime) : 0
        }
        let active = player.playbackSnapshot().currentTime ?? player.currentTime
        if active.isFinite, active > 0 { return active }
        return pendingRecoveryResumeTime ?? max(0, player.currentTime)
    }

    private func hasActiveRecoveryReloadOwner(
        generation: Int, videoGeneration: Int, aid: Int?, bvid: String, cid: Int?, account: String
    ) -> Bool {
        !isPlaybackInvalidatedForNavigation
            && playbackRecoveryReloadGeneration == generation
            && startupPlayURLGeneration == videoGeneration
            && selectedCID == cid
            && playbackAccountScope == account
            && isCurrentVideoContext(aid: aid, bvid: bvid)
    }

    var isCurrentRecoveryLoad: Bool {
        guard let request = PlaybackRecoveryLoad.request else { return true }
        return !Task.isCancelled && request.generation == playbackRecoveryReloadGeneration
            && request.account == playbackAccountScope
            && isCurrentVideoContext(aid: request.aid, bvid: request.bvid)
            && request.cid == selectedCID && stablePlayerViewModel == nil && hasCurrentRecoveryOwner
    }

    func confirmedAudioCompatibilityCandidate(in data:PlayURLData,excluding failed:DASHStream,videoHost:String?,
        excludedExactURLs:Set<URL>=[],excludedSpecs:Set<MPVAudioCompatibilityPolicy.SpecKey>=[],
        extraExcludedHosts:Set<String>=[],
        requireDisjointFailedAddresses:Bool=false,reportEligibility:((String)->Void)?=nil) -> (stream:DASHStream,url:URL)? {
        let scope=PlaybackCDNRouteHealthScope.current()
        let knownFailed=libraryStore.liveFailedRealProbeHosts()
            .union(MPVExternalAudioHostAvoidance.shared.confirmedTransportFailedHosts(scope:scope))
            .union(extraExcludedHosts)
        return MPVAudioCompatibilityPolicy.candidate(in:data,excluding:failed,scope:scope,
            knownFailedHosts:knownFailed,
            softDemotedHosts:MPVExternalAudioHostAvoidance.shared.softAvoidedHosts(scope:scope),
            preferredVideoHost:videoHost,prefersBackupAudioURL:libraryStore.prefersBackupAudioURL,
            isCellularNetwork:CellularBiliTrafficCompatibility.currentState.isCellularNetwork,
            excludeBiliMCDN:libraryStore.excludeBiliMCDN,excludedExactURLs:excludedExactURLs,excludedSpecs:excludedSpecs,
            requireDisjointFailedAddresses:requireDisjointFailedAddresses,reportEligibility:reportEligibility)
    }

    func recordSelectedAudioCompatibility(_ variant:PlayVariant,reason:String,previousBitrate:Int?=nil) {
        guard let audio=variant.audioStream else{return}
        let label=audio.codecLabel ?? "音频"
        let newBitrate=audio.bandwidth ?? 0
        let bitrate=newBitrate/1000
        if let previousBitrate,previousBitrate>0,newBitrate>=previousBitrate {
            playbackFallbackMessage=nil
        } else {
            playbackFallbackMessage="原音轨不可用，兼容音轨：\(label) \(bitrate) kbps（ID \(audio.id ?? 0)）"
        }
        PlayerMetricsLog.record(.playbackRecovery,metricsID:detail.bvid,title:detail.title,
            message:"audioCompatibility reason=\(reason) selectedAudioID=\(audio.id ?? -1) codec=\(label) bandwidth=\(audio.bandwidth ?? -1) prevBandwidth=\(previousBitrate ?? -1) q=\(variant.quality)")
    }

    /// When all permitted URLs of the primary audio track fail strictly via pre-native
    /// 302 redirect denial and the current PlayURL already declares a healthy disjoint-host
    /// compatible track, switch directly once instead of spending a futile same-API refresh
    /// and recreating the player twice.
    private func tryImmediateRedirectAudioCompatibility(failedVariant:PlayVariant,receipt:SharedAudioAttemptReceipt,
        preservedPlaybackIntent:Bool?)->Bool {
        let scope=currentPlaybackSourceContextScope()
        let key=currentNoDeclaredCandidatesAttemptKey(cid:selectedCID ?? 0)
        guard isMPVAutoDeclaredMode,hasCurrentRecoveryOwner,!isPlaybackInvalidatedForNavigation,
            !hasPendingNavigationInterruption,!playURLState.isLoading,
            currentPlayURLContextScope==scope,selectedPlayVariant==failedVariant,
            let data=currentPlayURLData,let audio=failedVariant.audioStream,
            receipt.authorizesSecondCompatibleAudio(for:audio) else{return false}
        let failedHosts=Set(receipt.confirmedRedirectFailures.compactMap{$0.host?.lowercased()})
        guard !failedHosts.isEmpty,
            let replacement=confirmedAudioCompatibilityCandidate(in:data,excluding:audio,videoHost:failedVariant.videoURL?.host,
                excludedExactURLs:receipt.exactFailedURLs,excludedSpecs:[],extraExcludedHosts:failedHosts,
                requireDisjointFailedAddresses:true,
                reportEligibility:{message in
                    PlayerMetricsLog.record(.manifestStage,metricsID:self.detail.bvid,title:self.detail.title,
                        message:"audioSpecEligibility "+message)
                }),
            let replacementHost=replacement.url.host?.lowercased(),!failedHosts.contains(replacementHost)
        else{return false}
        let variant=failedVariant.replacingAudio(stream:replacement.stream,url:replacement.url)
        // Same shared declaration boundary used by Mac's retained-round
        // owner. This mobile caller has no retained native Relay capability:
        // it must rebuild the player below, never transfer an old local URL.
        guard SharedAudioRecoveryVideoRetention.sameVideoRendition(failedVariant,variant),
              noDeclaredCandidatesAttemptOwner.commitImmediateRedirectCompatibility(for:key,scope:scope,
            previous:failedVariant,replacement:variant,receipt:receipt) else{return false}
        let time=currentPlaybackResumeTime(),rate=stablePlayerViewModel?.playbackRate ?? .x10
        let intent=preservedPlaybackIntent ?? currentPlaybackIntent()
        let audioControls=PlaybackRecoveryLoad.AudioControls(stablePlayerViewModel)
        playbackRecoveryCoordinator.reset()
        stopAndClearStablePlayer()
        selectedPlayVariant=variant
        playVariants=playVariants.map{$0.id==variant.id ? variant:$0}
        recordSelectedAudioCompatibility(variant,reason:"immediateRedirectDisjointHost",previousBitrate:audio.bandwidth)
        updateStablePlayerViewModelIfNeeded(resumeTimeOverride:time,shouldResumePlayback:intent,playbackRateOverride:rate,
            audioControlsOverride:audioControls)
        return true
    }

    private func tryConfirmedAudioCompatibility(failedVariant:PlayVariant,receipt:SharedAudioAttemptReceipt,
        preservedPlaybackIntent:Bool?)->Bool {
        let scope=currentPlaybackSourceContextScope()
        let key=currentNoDeclaredCandidatesAttemptKey(cid:selectedCID ?? 0)
        guard isMPVAutoDeclaredMode,hasCurrentRecoveryOwner,!isPlaybackInvalidatedForNavigation,
            !hasPendingNavigationInterruption,!playURLState.isLoading,
            currentPlayURLContextScope==scope,selectedPlayVariant==failedVariant,
            let data=currentPlayURLData,let audio=failedVariant.audioStream,
            let history=noDeclaredCandidatesAttemptOwner.compatibilityHistory(for:key,scope:scope,variant:failedVariant),
            history.mayConsider(failed:audio,receipt:receipt),
            let replacement=confirmedAudioCompatibilityCandidate(in:data,excluding:audio,videoHost:failedVariant.videoURL?.host,
                excludedExactURLs:history.failedURLs.union(receipt.exactFailedURLs),excludedSpecs:history.visitedSpecs,
                requireDisjointFailedAddresses:history.attempts==1,reportEligibility:{message in
                    PlayerMetricsLog.record(.manifestStage,metricsID:self.detail.bvid,title:self.detail.title,
                        message:"audioSpecEligibility "+message)
                })
        else{return false}
        let variant=failedVariant.replacingAudio(stream:replacement.stream,url:replacement.url)
        // Same shared declaration boundary used by Mac's retained-round
        // owner. This mobile caller has no retained native Relay capability:
        // it must rebuild the player below, never transfer an old local URL.
        guard SharedAudioRecoveryVideoRetention.sameVideoRendition(failedVariant,variant),
              noDeclaredCandidatesAttemptOwner.consumeAudioCompatibility(for:key,scope:scope,variant:failedVariant,
            replacement:variant,receipt:receipt) else{return false}
        let time=currentPlaybackResumeTime(),rate=stablePlayerViewModel?.playbackRate ?? .x10
        let intent=preservedPlaybackIntent ?? currentPlaybackIntent()
        let audioControls=PlaybackRecoveryLoad.AudioControls(stablePlayerViewModel)
        playbackRecoveryCoordinator.reset()
        stopAndClearStablePlayer()
        selectedPlayVariant=variant
        playVariants=playVariants.map{$0.id==variant.id ? variant:$0}
        recordSelectedAudioCompatibility(variant,reason:history.attempts==1 ? "secondDistinctProbeExhausted":"freshExactConfirmedExhausted",previousBitrate:audio.bandwidth)
        updateStablePlayerViewModelIfNeeded(resumeTimeOverride:time,shouldResumePlayback:intent,playbackRateOverride:rate,
            audioControlsOverride:audioControls)
        return true
    }

    /// The same existing playback recovery task/owner, but no normal PlayURL
    /// load transaction (which could cache/merge/retry another rendition).
    private func tryAlternateExhaustedAudioLane(failedVariant:PlayVariant,receipt:SharedAudioAttemptReceipt,
        preservedPlaybackIntent:Bool?)->Bool {
        let scope=currentPlaybackSourceContextScope(),key=currentNoDeclaredCandidatesAttemptKey(cid:selectedCID ?? 0)
        let network=SharedDeclaredPlaybackNetworkSelection.current()
        let origin=api.requestSnapshot(purpose:.playback)
        guard isMPVAutoDeclaredMode,network.isAutomatic,hasCurrentRecoveryOwner,
              !detail.isPGCEpisode,!isPlaybackInvalidatedForNavigation,!hasPendingNavigationInterruption,
              !playURLState.isLoading,NetworkPathSnapshot.shared.networkUnavailable != true,
              currentPlayURLContextScope==scope,selectedPlayVariant==failedVariant,
              origin.isLoggedIn,!origin.guestModeEnabled,
              let cid=selectedCID,cid>0,
              let advertised=currentPlayURLData?.dash?.audio,
              let originScope=MPVExhaustedAudioLaneRecovery.OriginScope(bvid:detail.bvid,cid:cid,
                accountMID:origin.currentUserMID,credentialVersion:origin.playbackCredentialVersion,
                networkGeneration:scope.networkGeneration,configured:origin.playbackStreamSourcePreference,
                authenticated:origin.isLoggedIn && !origin.guestModeEnabled),
              let reservation=noDeclaredCandidatesAttemptOwner.reserveAlternateExhaustedAudio(for:key,scope:scope,
                variant:failedVariant,receipt:receipt,originScope:originScope,freshOrigin:currentPlayURLData?.audioRecoveryLaneOrigin,
                advertised:advertised,excludeBiliMCDN:network.excludeBiliMCDN) else{return false}
        let bvid=detail.bvid,aid=detail.aid
        let time=currentPlaybackResumeTime(),rate=stablePlayerViewModel?.playbackRate ?? .x10
        let intent=preservedPlaybackIntent ?? currentPlaybackIntent()
        let priorVideoHost=failedVariant.videoURL?.host
        let audioControls=PlaybackRecoveryLoad.AudioControls(stablePlayerViewModel)
        cancelPlaybackRecoveryReloadTask(advancesGeneration:false)
        playbackRecoveryReloadGeneration += 1
        let generation=playbackRecoveryReloadGeneration
        cancelStartupPlayURLTask()
        let videoGeneration=startupPlayURLGeneration
        selectedPlayVariant=nil
        stopAndClearStablePlayer();finishPlaybackStartupWaiters(with:nil)
        playURLState = .loading
        playbackFallbackMessage="已穷尽音频线路，尝试一次其他官方取流接口"
        PlayerMetricsLog.record(.manifestStage,metricsID:bvid,title:detail.title,
            message:"audioAlternateLaneRequested lane=\(reservation.lane.rawValue) excludedExactCount=\(reservation.failedURLs.count)")
        playbackRecoveryReloadTask=Task{@MainActor [weak self] in
            guard let self else{return}
            defer{if self.playbackRecoveryReloadGeneration==generation{self.playbackRecoveryReloadTask=nil}}
            let ownsMedia = {
                self.hasActiveRecoveryReloadOwner(
                    generation: generation, videoGeneration: videoGeneration,
                    aid: aid, bvid: bvid, cid: cid, account: scope.accountScope)
                    && self.stablePlayerViewModel == nil && self.selectedPlayVariant == nil
                    && !self.hasPendingNavigationInterruption
                    && self.hasCurrentRecoveryOwner && self.playURLState == .loading
            }
            let ownerIsCurrent = {
                ownsMedia() && self.currentPlaybackSourceContextScope()==scope && network == .current()
                    && self.noDeclaredCandidatesAttemptOwner.ownsAlternateExhaustedAudio(for:key,scope:scope,variant:failedVariant)
                    && self.currentNoDeclaredCandidatesAttemptKey(cid:cid)==key
            }
            _ = await AlternateAudioLaneRecoveryExecutor.run(
                ownsMedia: ownsMedia,
                ownerIsCurrent: ownerIsCurrent,
                fetch: {
                    try await self.api.fetchAlternateExhaustedAudioPlayURL(bvid:bvid,cid:cid,
                        quality:failedVariant.quality,reservation:reservation,origin:origin,networkGeneration:scope.networkGeneration)
                },
                prepare: { raw in
                    let routeScope=PlaybackCDNRouteHealthScope.current()
                    guard let selection=MPVExhaustedAudioLaneRecovery.selection(data:raw,previous:failedVariant,
                        reservation:reservation,scope:routeScope,
                        knownFailedHosts:self.libraryStore.liveFailedRealProbeHosts()
                            .union(MPVExternalAudioHostAvoidance.shared.confirmedTransportFailedHosts(scope:routeScope)),
                        softDemotedHosts:MPVExternalAudioHostAvoidance.shared.softAvoidedHosts(scope:routeScope),
                        preferredVideoHost:priorVideoHost,prefersBackupAudioURL:self.libraryStore.prefersBackupAudioURL,
                        isCellularNetwork:CellularBiliTrafficCompatibility.currentState.isCellularNetwork,network:network),
                        PlayURLMediaExpiration.isReusable(expirationDate:PlayURLMediaExpiration.expirationDate(
                            for:selection.data,storedAt:Date(),fallbackTTL:StartupSpeculationPolicy.readyTTL)),
                        let base=self.playVariants(from:selection.data).first(where:{
                            MPVExhaustedAudioLaneRecovery.preservesVideo($0,previous:failedVariant)
                        }),base.audioStream==selection.audio
                    else{throw BiliAPIError.emptyPlayURL}
                    // The narrowed actual declaration explicitly excludes every old
                    // failed URL. The existing external-audio gate proves readiness.
                    let variant=base.replacingAudio(stream:selection.audio,url:selection.firstAudioURL)
                    return (selection, variant)
                },
                commit: { prepared in
                    let (selection, variant) = prepared
                    self.currentPlayURLData=selection.data;self.currentPlayURLContextScope=scope
                    self.applyVideoListenAudioVariants(from:selection.data)
                    self.playVariants=[variant];self.selectedPlayVariant=variant;self.lastPlayURLSource="network"
                    self.playbackRecoveryCoordinator.reset()
                    self.playURLState = .loaded
                    self.playbackFallbackMessage="已切换官方取流接口，正在验证音频"
                    PlaybackCDNProbeCoordinator.shared.bindPlaybackSource(self)
                    self.logSelectedPlayVariant(variant,availableVariants:[variant],source:"audioAlternateLane")
                    PlayerMetricsLog.record(.manifestStage,metricsID:bvid,title:self.detail.title,
                        message:"audioAlternateLaneCommitted lane=\(reservation.lane.rawValue) audioID=\(selection.audio.id ?? -1)")
                    self.updateStablePlayerViewModelIfNeeded(resumeTimeOverride:time,shouldResumePlayback:intent,
                        playbackRateOverride:rate,audioControlsOverride:audioControls)
                },
                applyFailure: { failureMessage, reason in
                    self.currentPlayURLData=nil;self.currentPlayURLContextScope=nil
                    self.clearVideoListenAudioVariants();self.playVariants=[]
                    self.playURLState = .failed(failureMessage)
                    self.playbackFallbackMessage=failureMessage
                    self.rememberOfflinePlayURLFailure()
                    PlayerMetricsLog.record(.manifestStage,metricsID:bvid,title:self.detail.title,
                        message:"audioAlternateLaneFailed lane=\(reservation.lane.rawValue) reason=\(reason)")
                },
                defaultFailureMessage: DASHAudioRecovery.exhausted
            )
        }
        return true
    }

    func applyPlayerForLoadedPlayURL(resumeTime: TimeInterval?, foregroundGrant: SharedForegroundStartupGrant? = nil) {
        guard let request = PlaybackRecoveryLoad.request else {
            let staleEvictedAccount = hasEvictedNavigationPage && currentEvictedNavigationIntent == nil
            let navigationReturn = consumePendingNavigationReturnState()
            updateStablePlayerViewModelIfNeeded(
                resumeTimeOverride: navigationReturn.resumeTime ?? resumeTime ?? (staleEvictedAccount ? 0 : nil),
                shouldResumePlayback: navigationReturn.shouldResumePlayback,
                playbackRateOverride: navigationReturn.playbackRate, foregroundGrant: foregroundGrant)
            return
        }
        guard isCurrentRecoveryLoad else { return }
        _ = consumePendingNavigationReturnState()
        updateStablePlayerViewModelIfNeeded(
            resumeTimeOverride: request.resumeTime, shouldResumePlayback: request.autoplay,
            playbackRateOverride: BiliPlaybackRate(rawValue: request.rate), audioControlsOverride: request.audioControls)
    }

    func playbackResumeCandidate(resumeTimeOverride: TimeInterval?, localResumeTime: TimeInterval)
        -> PlaybackResumeCandidate
    {
        if let resumeTimeOverride, resumeTimeOverride.isFinite, resumeTimeOverride >= 0 {
            return PlaybackResumeCandidate(
                time: resumeTimeOverride, sourceTitle: resumeSourceTitle(for: "override"), reason: "显式续播目标",
                cid: selectedCID)
        }
        if localResumeTime > 0.25 {
            return PlaybackResumeCandidate(
                time: localResumeTime, sourceTitle: "当前播放", reason: "复用当前播放器快照", cid: selectedCID)
        }
        return PlaybackResumeCandidate(time: 0, sourceTitle: "无", reason: "没有可用历史进度", cid: selectedCID)
    }
    func resumeSourceTitle(for reason: String) -> String {
        reason == "stableIdentityResume" || reason == "override" ? "指定进度" : "当前播放"
    }
    func currentPlaybackIntent() -> Bool {
        if let pendingAutomaticPlaybackIntent { return pendingAutomaticPlaybackIntent }
        if let pendingVideoListenPlaybackIntent { return pendingVideoListenPlaybackIntent }
        if let player = stablePlayerViewModel {
            let snapshot = player.playbackSnapshot()
            return player.wantsAutoplay || player.isPlaying || snapshot.isPlaying
        }
        if let pendingPageSwitchPlaybackIntent { return pendingPageSwitchPlaybackIntent }
        return libraryStore.videoDetailAutoplayEnabled
    }
    func updateResumeDiagnostics(
        source: String, targetTime: TimeInterval?, cid: Int?, status: String, reason: String,
        currentTime: TimeInterval? = nil
    ) {
        let diagnostics = PlaybackResumeDiagnostics(
            sourceTitle: source, targetTime: targetTime, cid: cid, statusTitle: status, reason: reason,
            currentTime: currentTime)
        guard diagnostics != resumeDiagnostics else { return }
        resumeDiagnostics = diagnostics
        let targetText = targetTime.map { String(format: "%.2fs", $0) } ?? "none"
        let currentText = currentTime.map { String(format: "%.2fs", $0) } ?? "unknown"
        PlayerMetricsLog.record(
            .resumeDecision, metricsID: detail.bvid, title: detail.title,
            message:
                "source=\(source) status=\(status) target=\(targetText) cid=\(cid ?? 0) current=\(currentText) reason=\(reason)"
        )
    }
    func observePlaybackErrors(_ playerViewModel: PlayerStateViewModel, variant: PlayVariant) {
        ensurePlaybackConnectivityObserver()
        playerViewModel.onExplicitRecoverySeek = { [weak self, weak playerViewModel] in
            guard let self, let playerViewModel, self.stablePlayerViewModel === playerViewModel else { return }
            self.clearPendingRecoveryResumeTime()
        }
        stablePlayerErrorCancellable = playerViewModel.errorMessagePublisher.compactMap { $0 }.removeDuplicates().sink {
            [weak self, weak playerViewModel] message in
            guard let self, let playerViewModel, self.stablePlayerViewModel === playerViewModel,
                playerViewModel.onPlaybackFailureWithReason == nil
            else { return }
            self.finishPlaybackStartupWaiters(with: .failed)
            self.handlePlaybackError(message, for: variant)
        }
    }
    func cancelReferenceLiveCDNProbe() {
        referenceLiveCDNProbeTask?.cancel()
        referenceLiveCDNProbeTask = nil
        if let source = activeReferenceLiveCDNProbeSource {
            let catalog = activeReferenceLiveCDNProbeCatalog
                ?? stablePlayerViewModel?.referencePlaybackContext?.receipt.catalogIfCurrent
            catalog?.cancelLiveCDNProbe(source: source)
            activeReferenceLiveCDNProbeSource = nil
            activeReferenceLiveCDNProbeCatalog = nil
        }
    }
    private func scheduleReferenceLiveCDNProbeAfterFirstFrame(_ playerViewModel: PlayerStateViewModel) {
        cancelReferenceLiveCDNProbe()
        guard isMacReferenceRoute,
              let context = playerViewModel.referencePlaybackContext,
              let cid = selectedCID ?? detail.cid, cid > 0
        else { return }
        let bvid = detail.bvid
        let probeSource = context.receipt.id
        referenceLiveCDNProbeTask = Task(priority: .utility) { @MainActor [weak self, weak playerViewModel, weak context] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let self, let playerViewModel, let context,
                  !Task.isCancelled,
                  !self.isPlaybackInvalidatedForNavigation,
                  !self.isPlaybackTerminatedForNavigation,
                  self.stablePlayerViewModel === playerViewModel,
                  playerViewModel.referencePlaybackContext === context,
                  self.detail.bvid == bvid,
                  (self.selectedCID ?? self.detail.cid) == cid,
                  UIApplication.shared.applicationState == .active,
                  playerViewModel.isPlaying,
                  let catalog = context.receipt.catalogIfCurrent
            else { return }
            self.activeReferenceLiveCDNProbeSource = probeSource
            self.activeReferenceLiveCDNProbeCatalog = catalog
            catalog.refreshLiveCDNProbeAfterPresentation(
                plan: context.currentPlan, source: probeSource, bvid: bvid, cid: cid)
        }
    }
    func observeFirstFrameMetrics(
        _ playerViewModel: PlayerStateViewModel, variant: PlayVariant, resumeCandidate: PlaybackResumeCandidate
    ) {
        ensurePlaybackConnectivityObserver()
        cancelReferenceLiveCDNProbe()
        stablePlayerFirstFrameCancellable = playerViewModel.firstFrameElapsedMillisecondsPublisher.compactMap { $0 }.first()
            .sink { [weak self, weak playerViewModel] firstFrameElapsedMilliseconds in
                guard let self, let playerViewModel, self.stablePlayerViewModel === playerViewModel else { return }
                self.clearPendingRecoveryResumeTime()
                self.offlineRecoveryState.pendingOfflineRecovery = nil
                self.offlineRecoveryState.retryFence = nil
                self.offlineRecoveryState.retryRequest = nil
                self.finishPlaybackStartupWaiters(with: .firstFrame)
                self.recordStartupPlaybackMetrics(
                    variant: variant, resumeCandidate: resumeCandidate, playerViewModel: playerViewModel,
                    firstFrameElapsedMilliseconds: firstFrameElapsedMilliseconds)
                self.scheduleReferenceLiveCDNProbeAfterFirstFrame(playerViewModel)
                self.releasePlaybackTransitionPlayer(after: Self.playbackTransitionReleaseDelayNanoseconds)
            }
    }
    private func recordStartupPlaybackMetrics(
        variant: PlayVariant, resumeCandidate: PlaybackResumeCandidate, playerViewModel: PlayerStateViewModel,
        firstFrameElapsedMilliseconds: Int
    ) {
        let totalElapsed = elapsedMilliseconds(since: detailLoadStartTime)
        let detailElapsed = detailLoadElapsedMilliseconds ?? totalElapsed
        let historyGateElapsed = Self.takeStartupHistoryGateElapsed(for: self)
        let playURLElapsed = playURLElapsedMilliseconds ?? elapsedMilliseconds(since: playURLLoadStartTime)
        let prepareElapsed = playerViewModel.prepareElapsedMilliseconds
        let playbackElapsed = playerViewModel.firstFrameElapsedMilliseconds ?? firstFrameElapsedMilliseconds
        let cdnPreference: PlaybackCDNPreference = (
            libraryStore.playbackEnginePreference == .mpv && libraryStore.playbackCDNPreference == .automatic
        ) ? .automatic : libraryStore.effectivePlaybackCDNPreference
        let resumeText = resumeCandidate.time > 0.25 ? String(format: "%.2fs", resumeCandidate.time) : "none"
        var summaryParts = [
            "detail=\(formattedMilliseconds(detailElapsed))", "playurl=\(formattedMilliseconds(playURLElapsed))",
            "prepare=\(formattedMilliseconds(prepareElapsed))", "firstFrame=\(formatMilliseconds(playbackElapsed))",
        ]
        if let totalElapsed { summaryParts.append("total=\(formatMilliseconds(totalElapsed))") }
        if let historyGateElapsed, historyGateElapsed > 0 {
            summaryParts.append("historyGateMs=\(historyGateElapsed)")
        }
        summaryParts.append(contentsOf: [
            "resume=\(resumeText)", "cid=\(selectedCID ?? 0)", "source=\(lastPlayURLSource ?? "-")",
            "q=\(variant.quality)", "targetQ=\(targetPlaybackPreferredQuality ?? 0)", "cdn=\(cdnPreference.rawValue)",
            "network=\(PlaybackEnvironment.current.networkClass.performanceSampleKey)",
        ])
        let summary = summaryParts.joined(separator: " ")
        PlayerMetricsLog.signpostEvent("VideoDetailStartupBreakdown", message: summary)
        PlayerMetricsLog.logger.info(
            "startupBreakdown bvid=\(self.detail.bvid, privacy: .public) \(summary, privacy: .public)")
        PlayerMetricsLog.record(.startupBreakdown, metricsID: detail.bvid, title: detail.title, message: summary)
        let (playURL, prepare, bufferingCount, startupBufferCount, startupStallCount, rebufferCount) = (
            playURLElapsed ?? 0, prepareElapsed ?? 0, playerViewModel.bufferingCount,
            playerViewModel.startupBufferCount, playerViewModel.startupStallCount, playerViewModel.rebufferCount
        )
        let didSuspendDuringStartup = playerViewModel.didSuspendDuringStartup
        let (status, reason, shouldRefreshCDN) = PlaybackBufferingAccountingPolicy.startupQualityStatus(
            playURLElapsedMs: playURL, prepareElapsedMs: prepare, firstFrameElapsedMs: playbackElapsed,
            startupStallCount: startupStallCount, didSuspendDuringStartup: didSuspendDuringStartup)
        let observed = playerViewModel.engineDiagnostics
        // MPV evidence is generation-fenced in the engine; never substitute manifest origins for unknown observations.
        let mpvEvidence = observed.playbackPipeline == .mpvDirect
        let actualVideo = mpvEvidence ? observed.observedVideoURLHost : variant.videoURL?.host
        let actualAudio = mpvEvidence ? observed.observedAudioURLHost : variant.audioURL?.host
        // Prepare/first-frame time and encoded bitrate are not measurements of a
        // remote host's transfer latency/throughput. Keep them diagnostic only.
        PlayerMetricsLog.record(
            .network, metricsID: detail.bvid, title: detail.title,
            message: [
                "qualityFeedback", "status=\(status)", "reason=\(reason)",
                "action=\(shouldRefreshCDN && libraryStore.playbackCDNPreference == .automatic ? "refreshCDN" : "observe")",
                "q=\(variant.quality)",
                "cdn=\(diagnosticToken(cdnPreference.rawValue))",
                "videoHost=\(diagnosticToken(actualVideo ?? "unknown"))",
                "audioHost=\(diagnosticToken(actualAudio ?? "unknown"))",
                "videoOrigin=\(diagnosticToken(variant.videoURL?.host ?? "-"))",
                "audioOrigin=\(diagnosticToken(variant.audioURL?.host ?? "-"))",
                "hostEvidence=\(mpvEvidence ? "openedURLOrLastVerifiedRelayDelivery" : "originOnly") redirectsUnobserved=true",
                "playurl=\(playURLElapsed.map { "\($0)ms" } ?? "-")",
                "prepare=\(prepareElapsed.map { "\($0)ms" } ?? "-")", "firstFrame=\(playbackElapsed)ms",
                "buffering=\(bufferingCount)", "startupBuffer=\(startupBufferCount)",
                "startupStall=\(startupStallCount)", "rebuffer=\(rebufferCount)",
                "bgSuspended=\(didSuspendDuringStartup ? 1 : 0)",
            ].joined(separator: " "))
        guard shouldRefreshCDN, libraryStore.playbackCDNPreference == .automatic else { return }
        PlaybackCDNProbeCoordinator.shared.refreshForPlaybackPressure(
            libraryStore: libraryStore, owner: self)
    }
    func prioritizeCurrentPlaybackForStartup() async {
        guard !Task.isCancelled, !isPlaybackInvalidatedForNavigation else { return }
        PlaybackCDNProbeCoordinator.shared.cancelForPlaybackDemand(self)
        let accountScope = PlaybackAccountScopeIdentity.make(
            libraryStore: libraryStore, sessionStore: api.sessionStore)
        let preferredQuality = adaptiveStartupPreferredQuality
        let cdn = libraryStore.effectivePlaybackCDNPreference
        let lease = detailStartupDemandFence.begin(.init(
            bvid: detail.bvid, cid: selectedCID ?? detail.cid, accountScope: accountScope,
            quality: preferredQuality, cdnKey: cdn.cacheKey)).lease
        await VideoPreloadCenter.shared.updatePreferencesAndPrioritizePlayback(
            for: detail,
            preferredQuality: preferredQuality,
            targetPreferredQuality: targetPlaybackPreferredQuality,
            cdnPreference: cdn,
            expectedAccountScope: accountScope, rootDemandLease: lease)
    }
    private func immediatePlaybackStartupRelease(acceptsFailure: Bool) -> VideoDetailPlaybackStartupRelease? {
        if stablePlayerViewModel?.hasPresentedPlayback == true || playbackStartupRelease == .firstFrame {
            return .firstFrame
        }
        if isPlaybackStartupFailed { return acceptsFailure ? .failed : nil }
        guard let release = playbackStartupRelease else { return nil }
        return release == .firstFrame ? .firstFrame : (acceptsFailure ? .failed : nil)
    }
    private var isPlaybackStartupFailed: Bool {
        if stablePlayerViewModel?.errorMessage != nil { return true }
        if case .failed = playURLState { return true }
        return false
    }
    func beginPlaybackStartupAttempt() {
        if stablePlayerViewModel?.hasPresentedPlayback == true {
            finishPlaybackStartupWaiters(with: .firstFrame)
        } else {
            playbackStartupRelease = nil
        }
    }
    func finishPlaybackStartupWaiters(with release: VideoDetailPlaybackStartupRelease?) {
        playbackStartupRelease = release
        guard !playbackStartupWaiters.isEmpty else { return }
        let waiters = playbackStartupWaiters
        playbackStartupWaiters.removeAll()
        for waiter in waiters.values {
            switch release {
            case .firstFrame: waiter.continuation.resume(returning: .firstFrame)
            case .failed: waiter.continuation.resume(returning: waiter.acceptsFailure ? .failed : nil)
            case .none: waiter.continuation.resume(returning: nil)
            }
        }
    }
    func waitForFirstFrameOrFailure() async -> Bool {
        await waitForPlaybackStartupRelease(acceptsFailure: false) == .firstFrame
    }
    func waitForPlaybackStartupRelease(acceptsFailure: Bool) async -> VideoDetailPlaybackStartupRelease? {
        guard !Task.isCancelled, !isPlaybackInvalidatedForNavigation else { return nil }
        if let release = immediatePlaybackStartupRelease(acceptsFailure: acceptsFailure) { return release }
        if isPlaybackStartupFailed { return nil }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled, !isPlaybackInvalidatedForNavigation else {
                    continuation.resume(returning: nil)
                    return
                }
                if let release = immediatePlaybackStartupRelease(acceptsFailure: acceptsFailure) {
                    continuation.resume(returning: release)
                    return
                }
                if isPlaybackStartupFailed {
                    continuation.resume(returning: nil)
                    return
                }
                playbackStartupWaiters[waiterID] = VideoDetailPlaybackStartupWaiter(
                    acceptsFailure: acceptsFailure, continuation: continuation)
            }
        } onCancel: { [weak self] in
            Task { @MainActor [weak self] in
                if let waiter = self?.playbackStartupWaiters.removeValue(forKey: waiterID) {
                    waiter.continuation.resume(returning: nil)
                }
            }
        }
    }
    func waitForPlaybackStartupReleaseBounded(
        acceptsFailure: Bool, timeoutNanoseconds: UInt64
    ) async -> VideoDetailPlaybackStartupRelease? {
        guard !Task.isCancelled, !isPlaybackInvalidatedForNavigation else { return nil }
        if let release = immediatePlaybackStartupRelease(acceptsFailure: acceptsFailure) { return release }
        guard timeoutNanoseconds > 0 else { return nil }
        return await withTaskGroup(of: VideoDetailPlaybackStartupRelease?.self) { group in
            group.addTask { [weak self] in
                guard let self else { return nil }
                return await self.waitForPlaybackStartupRelease(acceptsFailure: acceptsFailure)
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
    func waitForWatchLaterLoadRelease() async -> Bool {
        guard !isPlaybackInvalidatedForNavigation else { return false }
        guard libraryStore.videoDetailAutoplayEnabled else { return true }
        guard await waitForPlaybackStartupRelease(acceptsFailure: true) != nil else { return false }
        return !Task.isCancelled && !isPlaybackInvalidatedForNavigation
    }
}
