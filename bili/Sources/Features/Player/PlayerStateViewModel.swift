import AVFoundation
@preconcurrency import AVKit
import Combine
import MediaPlayer
import OSLog
import Observation
import SwiftUI
import UIKit

struct PlaybackTransitionSnapshot {
    let image: UIImage
    let isVideoFrame: Bool
    init(image: UIImage, isVideoFrame: Bool = true) {
        self.image = image
        self.isVideoFrame = isVideoFrame
    }
}

nonisolated struct SponsorBlockSkipNotice: Equatable, Sendable, Identifiable {
    let id: UUID
    let segmentID: String
    let categoryTitle: String
    let fromTime: TimeInterval
    let toTime: TimeInterval
    init(
        id: UUID = UUID(),
        segmentID: String,
        categoryTitle: String,
        fromTime: TimeInterval,
        toTime: TimeInterval
    ) {
        self.id = id
        self.segmentID = segmentID
        let trimmed = categoryTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        self.categoryTitle = trimmed.isEmpty ? "空降片段" : trimmed
        self.fromTime = max(fromTime, 0)
        self.toTime = max(toTime, self.fromTime)
    }
    var skippedSeconds: Int { max(1, Int((toTime - fromTime).rounded())) }
    var displayText: String { "已跳过\(categoryTitle)（\(skippedSeconds)秒）" }
    var undoActionTitle: String { "撤回" }
    var accessibilityAnnouncement: String { "已跳过\(categoryTitle) \(skippedSeconds) 秒，可轻点撤回" }
}

nonisolated enum PlayerSponsorBlockSkipFeedbackPolicy {
    static let standardAutoDismissSeconds: TimeInterval = 5.0
    static let assistiveAutoDismissSeconds: TimeInterval = 8.0
    static func autoDismissDuration(isAssistiveTechnologyActive: Bool) -> TimeInterval {
        isAssistiveTechnologyActive ? assistiveAutoDismissSeconds : standardAutoDismissSeconds
    }
}

@MainActor enum PlayerStartupResumePolicy {
    case deferred
    case immediate
}

nonisolated enum PlaybackRecoveryWatchdogReason: Sendable, Equatable {
    case firstFrame
    case stall
    func delay(for dynamicRange: BiliVideoDynamicRange) -> UInt64 {
        switch self {
        case .firstFrame: return dynamicRange.isHDR ? 12_000_000_000 : 1_700_000_000
        case .stall: return dynamicRange.isHDR ? 7_000_000_000 : 3_200_000_000
        }
    }
    var logTitle: String {
        switch self {
        case .firstFrame: return "first-frame"
        case .stall: return "stall"
        }
    }
}

nonisolated enum PlaybackRecoveryWatchdogDecision: Equatable, Sendable {
    case proceed
    case skip(reason: String)
    case deferCheck(nanoseconds: UInt64, reason: String)
    case rearmNormalWatchdog(reason: String)
}

nonisolated enum PlaybackRecoveryWatchdogPolicy {
    /// Bounded deferral cap for pre-`FILE_LOADED` video open/transport waits so slow opens
    /// never burn useless `recoverSurface()` calls and never masquerade as audio exhaustion.
    static let maxPreFileLoadDeferralSeconds: TimeInterval = 5.0
    /// Grace past an engine's explicit post-load external-audio gate deadline before failing
    /// closed if the engine stops emitting `.audioRecovery(.exhausted)`.
    static let externalAudioSafetyMarginSeconds: TimeInterval = 0.5
    /// Bounded fallback cap when post-load external audio wait has no explicit deadline.
    static let externalAudioDefaultCapSeconds: TimeInterval = 7.0
    /// Bounded deferral cap for `pausedForCache` within a single preparation generation.
    static let maxPausedForCacheDeferralSeconds: TimeInterval = 6.5

    static func decision(
        reason: PlaybackRecoveryWatchdogReason,
        wantsAutoplay: Bool,
        hasPresentedPlayback: Bool,
        waitState: PlayerStartupWaitState,
        isSurfaceHealthy: Bool,
        now: CFTimeInterval,
        preFileLoadWaitStartedAt: CFTimeInterval? = nil,
        externalAudioWaitStartedAt: CFTimeInterval?,
        pausedForCacheDeferralStartedAt: CFTimeInterval?,
        wasDeferredForWaitGate: Bool = false,
        didRearmAfterGateExit: Bool = false,
        maxPollSeconds: TimeInterval = 0.25
    ) -> PlaybackRecoveryWatchdogDecision {
        guard wantsAutoplay else {
            return .skip(reason: "manualPause")
        }
        if reason == .firstFrame, hasPresentedPlayback {
            return .skip(reason: "alreadyPresented")
        }
        switch waitState.reason {
        case .none:
            if wasDeferredForWaitGate && !didRearmAfterGateExit {
                return .rearmNormalWatchdog(reason: "gateExit")
            }
            return .proceed
        case .preFileLoad:
            if !isSurfaceHealthy {
                return .proceed
            }
            let start = preFileLoadWaitStartedAt ?? now
            let remaining = (start + maxPreFileLoadDeferralSeconds) - now
            if remaining > 0.01 {
                let pollSeconds = min(max(remaining, 0.05), maxPollSeconds)
                return .deferCheck(
                    nanoseconds: UInt64((pollSeconds * 1_000_000_000).rounded(.up)),
                    reason: "preFileLoadWait")
            }
            return .proceed
        case .initialExternalAudioOpen:
            // P0-1: Reuse preFileLoadWaitStartedAt & maxPreFileLoadDeferralSeconds = 5.0;
            // never short-circuit to surface recovery on !isSurfaceHealthy.
            let start = preFileLoadWaitStartedAt ?? now
            let remaining = (start + maxPreFileLoadDeferralSeconds) - now
            if remaining > 0.01 {
                let pollSeconds = min(max(remaining, 0.05), maxPollSeconds)
                return .deferCheck(
                    nanoseconds: UInt64((pollSeconds * 1_000_000_000).rounded(.up)),
                    reason: "initialExternalAudioOpenWait")
            }
            return .proceed
        case .externalAudio:
            let start = externalAudioWaitStartedAt ?? now
            let hardDeadline: CFTimeInterval
            if let engineDeadline = waitState.deadlineAt, engineDeadline.isFinite {
                hardDeadline = engineDeadline + externalAudioSafetyMarginSeconds
            } else {
                hardDeadline = start + externalAudioDefaultCapSeconds
            }
            let remaining = hardDeadline - now
            if remaining > 0.01 {
                let pollSeconds = min(max(remaining, 0.05), maxPollSeconds)
                return .deferCheck(
                    nanoseconds: UInt64((pollSeconds * 1_000_000_000).rounded(.up)),
                    reason: "externalAudioWait")
            }
            return .proceed
        case .pausedForCache:
            if !isSurfaceHealthy {
                return .proceed
            }
            let start = pausedForCacheDeferralStartedAt ?? now
            let remaining = (start + maxPausedForCacheDeferralSeconds) - now
            if remaining > 0.01 {
                let pollSeconds = min(max(remaining, 0.05), maxPollSeconds)
                return .deferCheck(
                    nanoseconds: UInt64((pollSeconds * 1_000_000_000).rounded(.up)),
                    reason: "pausedForCache")
            }
            return .proceed
        }
    }

    static func failureType(
        for reason: PlaybackRecoveryWatchdogReason,
        waitState: PlayerStartupWaitState
    ) -> String {
        switch waitState.reason {
        case .preFileLoad: return "preFileLoadTimeout"
        case .initialExternalAudioOpen: return "initialExternalAudioOpenTimeout"
        case .externalAudio: return "externalAudioWaitTimeout"
        case .pausedForCache: return "pausedForCacheTimeout"
        case .none: return reason == .firstFrame ? "firstFrameTimeout" : "stallTimeout"
        }
    }
}

nonisolated enum PlaybackBufferingAccountingPolicy {
    static func startupStallThresholdNanoseconds(for dynamicRange: BiliVideoDynamicRange) -> UInt64 {
        dynamicRange.isHDR ? 3_000_000_000 : 1_500_000_000
    }
    static func startupStallPressureThresholdNanoseconds(for dynamicRange: BiliVideoDynamicRange) -> UInt64 {
        dynamicRange.isHDR ? 5_000_000_000 : 2_400_000_000
    }
    static func shouldTriggerPressure(count: Int, reason: String, isAppInBackground: Bool) -> Bool {
        guard !isAppInBackground else { return false }
        return reason == "startupStall" ? count >= 1 : count >= 2
    }
    static func startupQualityStatus(
        playURLElapsedMs: Int,
        prepareElapsedMs: Int,
        firstFrameElapsedMs: Int,
        startupStallCount: Int,
        didSuspendDuringStartup: Bool
    ) -> (status: String, reason: String, shouldRefreshCDN: Bool) {
        if didSuspendDuringStartup {
            return ("suspended", "appBackgrounded", false)
        }
        let hasStartupStall = startupStallCount > 0
        if prepareElapsedMs >= 2_400 {
            return ("poor", "slowPrepare", true)
        } else if firstFrameElapsedMs >= 3_400, hasStartupStall || prepareElapsedMs >= 1_800 {
            return ("poor", "slowFirstFrame", true)
        } else if playURLElapsedMs >= 1_500 {
            return ("slow", "slowPlayURL", false)
        } else if firstFrameElapsedMs >= 2_600 || prepareElapsedMs >= 1_800 || hasStartupStall {
            return ("slow", hasStartupStall ? "startupBuffering" : "startupLatency", false)
        } else {
            return ("healthy", "startupOK", false)
        }
    }
}

nonisolated struct NavigationAudioSuspension: Equatable {
    var volume: Float
    var isMuted: Bool
    let engineID: ObjectIdentifier
    var resumeTime: TimeInterval
    var shouldResumePlayback: Bool
    var restoreRequested = false

    static func updated(
        existing: NavigationAudioSuspension?,
        volume: Float,
        isMuted: Bool,
        engineID: ObjectIdentifier,
        resumeTime: TimeInterval,
        wantsAutoplay: Bool,
        isPlaying: Bool,
        snapshotIsPlaying: Bool
    ) -> NavigationAudioSuspension {
        let sanitizedResumeTime = resumeTime.isFinite ? max(resumeTime, 0) : 0
        let isActivelyPlaying = wantsAutoplay || isPlaying || snapshotIsPlaying
        guard let existing, existing.engineID == engineID else {
            return NavigationAudioSuspension(
                volume: volume,
                isMuted: isMuted,
                engineID: engineID,
                resumeTime: sanitizedResumeTime,
                shouldResumePlayback: isActivelyPlaying,
                restoreRequested: false)
        }
        let nextShouldResume = isActivelyPlaying ? true : existing.shouldResumePlayback
        let nextResumeTime: TimeInterval
        if isActivelyPlaying || !existing.shouldResumePlayback {
            nextResumeTime = sanitizedResumeTime
        } else {
            nextResumeTime = max(existing.resumeTime, sanitizedResumeTime)
        }
        return NavigationAudioSuspension(
            volume: existing.volume,
            isMuted: existing.isMuted,
            engineID: engineID,
            resumeTime: nextResumeTime,
            shouldResumePlayback: nextShouldResume,
            restoreRequested: false)
    }

    static func shouldSeekForwardOnRestore(
        shouldStart: Bool,
        alreadyPlaying: Bool,
        resumeTime: TimeInterval,
        currentTime: TimeInterval,
        tolerance: TimeInterval
    ) -> Bool {
        shouldStart && !alreadyPlaying && resumeTime > 0.25 && resumeTime > currentTime + tolerance
    }
}

private struct PlayerNowPlayingMetadataFingerprint: Equatable {
    let playerID: ObjectIdentifier
    let title, artist: String
    let artworkURL: URL?
    let durationSeconds: Int?
    let playbackRatePercent: Int
    let playbackState: MPNowPlayingPlaybackState
    let isLiveStream: Bool
    let playbackContentMode: PlayerPlaybackContentMode
}

enum PlayerSystemMediaPresentationPolicy {
    static let publishesNowPlayingInfo = true
    static func continuesPlaybackInBackground(
        playbackContentMode: PlayerPlaybackContentMode, isLiveStream: Bool, backgroundPlaybackEnabled: Bool
    ) -> Bool { playbackContentMode == .audioOnly || backgroundPlaybackEnabled }
    static func mediaType(for contentMode: PlayerPlaybackContentMode) -> MPNowPlayingInfoMediaType {
        contentMode == .audioOnly ? .audio : .video
    }
}

enum PlayerNowPlayingPublicationPolicy {
    static func shouldPublish(
        isActive: Bool, wantsAutoplay: Bool, isPlaying: Bool, isTerminated: Bool, hasPlaybackFailure: Bool,
        playbackContentMode: PlayerPlaybackContentMode = .video, isLiveStream: Bool = false,
        backgroundPlaybackEnabled: Bool = false, isAppInBackground: Bool = false,
        retainsPausedSessionInBackground: Bool = false
    ) -> Bool {
        guard PlayerSystemMediaPresentationPolicy.publishesNowPlayingInfo else { return false }
        guard isAppInBackground else { return false }
        guard PlayerSystemMediaPresentationPolicy.continuesPlaybackInBackground(
            playbackContentMode: playbackContentMode, isLiveStream: isLiveStream,
            backgroundPlaybackEnabled: backgroundPlaybackEnabled
        ) else {
            return false
        }
        return !isTerminated && !hasPlaybackFailure && isActive
            && (wantsAutoplay || isPlaying || retainsPausedSessionInBackground)
    }
}

@MainActor private final class PlayerRemoteControlSession {
    static let shared = PlayerRemoteControlSession()
    private var currentPlayerID: ObjectIdentifier?
    private var remoteCommandRegistrations: [(command: MPRemoteCommand, target: Any)] = []
    private var currentArtworkURL: URL?
    private var currentArtwork: MPMediaItemArtwork?
    private var artworkTask: Task<Void, Never>?
    private var lastMetadataFingerprint: PlayerNowPlayingMetadataFingerprint?
    private var isReceivingRemoteControlEvents = false
    private var lastNextTrackEnabled, lastPreviousTrackEnabled: Bool?
    var hasActiveSession: Bool { currentPlayerID != nil }
    var hasRegisteredRemoteCommands: Bool { !remoteCommandRegistrations.isEmpty }
    private init() {}
    func activate(for player: PlayerStateViewModel, forceNowPlayingTimeUpdate: Bool = false) {
        guard ActivePlaybackCoordinator.shared.isActive(player) else { return }
        configureRemoteCommandsIfNeeded()
        if !isReceivingRemoteControlEvents {
            UIApplication.shared.beginReceivingRemoteControlEvents()
            isReceivingRemoteControlEvents = true
        }
        let playerID = ObjectIdentifier(player)
        if currentPlayerID != playerID {
            currentPlayerID = playerID
            resetDetailedMetadataCache()
        }
        publishNowPlayingMetadata(for: player, force: forceNowPlayingTimeUpdate)
    }
    func clearIfCurrent(_ player: PlayerStateViewModel) { clearIfCurrentPlayerID(ObjectIdentifier(player)) }
    func clearIfCurrentPlayerID(_ playerID: ObjectIdentifier) {
        guard currentPlayerID == playerID else { return }
        clear()
    }
    func clear() {
        currentPlayerID = nil
        resetDetailedMetadataCache()
        let center = MPRemoteCommandCenter.shared()
        for registration in remoteCommandRegistrations {
            registration.command.removeTarget(registration.target)
            registration.command.isEnabled = false
        }
        remoteCommandRegistrations.removeAll()
        center.playCommand.isEnabled = false
        center.pauseCommand.isEnabled = false
        center.togglePlayPauseCommand.isEnabled = false
        center.skipForwardCommand.isEnabled = false
        center.skipBackwardCommand.isEnabled = false
        center.nextTrackCommand.isEnabled = false
        center.previousTrackCommand.isEnabled = false
        center.changePlaybackPositionCommand.isEnabled = false
        lastNextTrackEnabled = nil
        lastPreviousTrackEnabled = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        if isReceivingRemoteControlEvents {
            UIApplication.shared.endReceivingRemoteControlEvents()
            isReceivingRemoteControlEvents = false
        }
    }
    private func publishNowPlayingMetadata(for player: PlayerStateViewModel, force: Bool = false) {
        let playerID = ObjectIdentifier(player)
        guard currentPlayerID == playerID else { return }
        let duration = player.displayDuration.flatMap { $0 > 0 ? $0 : nil }
        let playbackState = player.nowPlayingPlaybackState
        let fingerprint = PlayerNowPlayingMetadataFingerprint(
            playerID: playerID, title: player.title, artist: player.nowPlayingArtist, artworkURL: player.artworkURL,
            durationSeconds: duration.map { Int($0.rounded()) },
            playbackRatePercent: Int((player.playbackRate.rawValue * 100).rounded()), playbackState: playbackState,
            isLiveStream: player.isNowPlayingLiveStream, playbackContentMode: player.playbackContentMode)
        let commandCenter = MPRemoteCommandCenter.shared()
        let nextEnabled = player.canRequestNextTrack
        if lastNextTrackEnabled != nextEnabled {
            commandCenter.nextTrackCommand.isEnabled = nextEnabled
            lastNextTrackEnabled = nextEnabled
        }
        let previousEnabled = player.canRequestPreviousTrack
        if lastPreviousTrackEnabled != previousEnabled {
            commandCenter.previousTrackCommand.isEnabled = previousEnabled
            lastPreviousTrackEnabled = previousEnabled
        }
        updateArtworkIfNeeded(for: player)
        guard force || fingerprint != lastMetadataFingerprint else { return }
        lastMetadataFingerprint = fingerprint
        let effectiveRate = playbackState == .playing ? max(player.playbackRate.rawValue, 0) : 0
        var info: [String: Any] = [MPMediaItemPropertyTitle: player.title.isEmpty ? "CiliCili" : player.title,
            MPMediaItemPropertyArtist: player.nowPlayingArtist, MPNowPlayingInfoPropertyPlaybackRate: effectiveRate,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: max(player.playbackRate.rawValue, 0),
            MPNowPlayingInfoPropertyMediaType: PlayerSystemMediaPresentationPolicy.mediaType(
                for: player.playbackContentMode).rawValue, ]
        if player.isNowPlayingLiveStream {
            info[MPNowPlayingInfoPropertyIsLiveStream] = true
        } else if let duration {
            info[MPMediaItemPropertyPlaybackDuration] = duration
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = min(max(player.currentTime, 0), duration)
        }
        if let currentArtwork { info[MPMediaItemPropertyArtwork] = currentArtwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = playbackState
    }
    private func updateArtworkIfNeeded(for player: PlayerStateViewModel) {
        guard let artworkURL = player.artworkURL else {
            guard currentArtworkURL != nil || currentArtwork != nil else { return }
            currentArtworkURL = nil
            currentArtwork = nil
            artworkTask?.cancel()
            artworkTask = nil
            return }
        guard currentArtworkURL != artworkURL else { return }
        currentArtworkURL = artworkURL
        currentArtwork = nil
        artworkTask?.cancel()
        let playerID = ObjectIdentifier(player)
        artworkTask = Task { @MainActor [weak self, weak player] in
            let image = await RemoteImageCache.shared.load(url: artworkURL, scale: 1, targetPixelSize: 720)
            guard let self, let player, !Task.isCancelled, self.currentPlayerID == playerID,
                self.currentArtworkURL == artworkURL, let image else { return }
            self.currentArtwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            self.publishNowPlayingMetadata(for: player, force: true)
        }
    }
    private func resetDetailedMetadataCache() {
        currentArtworkURL = nil
        currentArtwork = nil
        artworkTask?.cancel()
        artworkTask = nil
        lastMetadataFingerprint = nil
    }
    private func registerCommand(_ command: MPRemoteCommand, isEnabled: Bool = true,
        action: @escaping @MainActor (PlayerStateViewModel) -> Void) {
        command.isEnabled = isEnabled
        let target = command.addTarget { _ in
                Task { @MainActor in
                    if let player = ActivePlaybackCoordinator.shared.currentActivePlayer() { action(player) }
                }
                return .success
            }
        remoteCommandRegistrations.append((command: command, target: target))
    }
    private func configureRemoteCommandsIfNeeded() {
        guard remoteCommandRegistrations.isEmpty else { return }
        let center = MPRemoteCommandCenter.shared()
        center.skipForwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.preferredIntervals = [15]
        registerCommand(center.playCommand) { $0.playFromUserInteraction() }
        registerCommand(center.pauseCommand) { $0.pause(source: "remotePause") }
        registerCommand(center.togglePlayPauseCommand) { $0.togglePlayback(source: "remoteToggle") }
        registerCommand(center.skipForwardCommand) { $0.seek(by: 15) }
        registerCommand(center.skipBackwardCommand) { $0.seek(by: -15) }
        registerCommand(center.nextTrackCommand, isEnabled: false) { $0.requestNextTrack() }
        registerCommand(center.previousTrackCommand, isEnabled: false) { $0.requestPreviousTrack() }
        center.changePlaybackPositionCommand.isEnabled = true
        let seekTarget = center.changePlaybackPositionCommand.addTarget { event in
                guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
                Task { @MainActor in
                    guard let player = ActivePlaybackCoordinator.shared.currentActivePlayer(),
                        let duration = player.displayDuration, duration > 0 else { return }
                    player.seek(to: min(max(event.positionTime / duration, 0), 1))
                }
                return .success
            }
        remoteCommandRegistrations.append((command: center.changePlaybackPositionCommand, target: seekTarget))
    }
}

@MainActor enum PlayerSystemMediaControls {
    static func clear() { PlayerRemoteControlSession.shared.clear() }
    static var hasActiveNowPlayingSession: Bool { PlayerRemoteControlSession.shared.hasActiveSession }
    static var hasRegisteredRemoteCommands: Bool { PlayerRemoteControlSession.shared.hasRegisteredRemoteCommands }
}

enum PlayerScrubInteractionSource: String, Sendable {
    case nativeProgress = "native"
    case surfaceGesture = "surface"
    case pinnedProgress = "pinned"
}

@MainActor final class PlayerPlaybackClock: ObservableObject {
    let seekUndo = PlayerSeekUndoController()
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval?
    @Published private(set) var seekPreviewProgress: Double?
    @Published private(set) var bufferedRanges: [PlayerBufferedRange] = []
    private static let bufferedRangePublishThreshold: TimeInterval = 0.5
    private static let bufferedRangeMergeEpsilon: TimeInterval = 0.05
    private let explicitSeekSubject = PassthroughSubject<TimeInterval, Never>()
    var explicitSeekPublisher: AnyPublisher<TimeInterval, Never> { explicitSeekSubject.eraseToAnyPublisher() }
    private(set) var isDeliveringExplicitSeekUpdate = false
    var progress: Double {
        guard let duration, duration > 0 else { return 0 }
        return min(max(currentTime / duration, 0), 1)
    }
    var displayProgress: Double { seekPreviewProgress ?? progress }
    var displayCurrentTime: TimeInterval {
        guard let seekPreviewProgress, let duration, duration > 0 else { return currentTime }
        return min(max(seekPreviewProgress, 0), 1) * duration
    }
    func update(
        time: TimeInterval? = nil, duration: TimeInterval? = nil, force: Bool = false, isExplicitSeek: Bool = false
    ) {
        let nextTime = max(time ?? currentTime, 0)
        let nextDuration = duration
        let durationChanged: Bool
        if let currentDuration = self.duration, let nextDuration {
            durationChanged = abs(currentDuration - nextDuration) >= 0.5
        } else { durationChanged = self.duration != nil || nextDuration != nil }
        if force || durationChanged { self.duration = nextDuration }
        let shouldUpdateTime = force || abs(currentTime - nextTime) >= 0.2 || (currentTime <= 0 && nextTime > 0)
        if isExplicitSeek {
            isDeliveringExplicitSeekUpdate = true
            defer { isDeliveringExplicitSeekUpdate = false }
            if shouldUpdateTime { currentTime = nextTime }
            explicitSeekSubject.send(nextTime)
        } else if shouldUpdateTime {
            currentTime = nextTime
        }
    }
    func reset() {
        seekUndo.reset()
        currentTime = 0
        duration = nil
        seekPreviewProgress = nil
        if !bufferedRanges.isEmpty { bufferedRanges = [] }
    }
    func updateBufferedRanges(_ ranges: [PlayerBufferedRange]) {
        let normalized = Self.normalizedBufferedRanges(ranges)
        guard Self.shouldPublishBufferedRanges(current: bufferedRanges, next: normalized) else { return }
        bufferedRanges = normalized
    }
    nonisolated static func normalizedBufferedRanges(_ ranges: [PlayerBufferedRange]) -> [PlayerBufferedRange] {
        let valid = ranges.compactMap { range -> PlayerBufferedRange? in
            guard range.start.isFinite, range.end.isFinite else { return nil }
            let start = max(range.start, 0)
            let end = max(range.end, 0)
            guard end > start else { return nil }
            return PlayerBufferedRange(start: start, end: end)
        }.sorted { lhs, rhs in
            if lhs.start == rhs.start { return lhs.end < rhs.end }
            return lhs.start < rhs.start
        }
        guard !valid.isEmpty else { return [] }
        var merged = [PlayerBufferedRange]()
        merged.reserveCapacity(valid.count)
        for range in valid {
            if let last = merged.last, range.start <= last.end + bufferedRangeMergeEpsilon {
                merged[merged.count - 1] = PlayerBufferedRange(start: last.start, end: max(last.end, range.end))
            } else {
                merged.append(range)
            }
        }
        return merged
    }
    nonisolated private static func shouldPublishBufferedRanges(
        current: [PlayerBufferedRange], next: [PlayerBufferedRange]
    ) -> Bool {
        if current.isEmpty != next.isEmpty { return true }
        if current.count != next.count { return true }
        for (lhs, rhs) in zip(current, next) {
            if abs(lhs.start - rhs.start) >= bufferedRangePublishThreshold
                || abs(lhs.end - rhs.end) >= bufferedRangePublishThreshold
            {
                return true
            }
        }
        return false
    }
    func updateSeekPreview(progress: Double, force: Bool = false) {
        let clamped = min(max(progress, 0), 1)
        guard force || seekPreviewProgress != clamped else { return }
        seekPreviewProgress = clamped
    }
    func clearSeekPreview() { seekPreviewProgress = nil }
}

@MainActor @Observable final class PlayerStateViewModel: NSObject {
    let title: String
    let authorName: String?
    let artworkURL: URL?
    @ObservationIgnored var onPlaybackFailure: ((String?) -> Void)?
    @ObservationIgnored var onPlaybackFailureWithReason: ((String?, HLSBridgeFailureReason?) -> Void)?
    @ObservationIgnored private var failurePlaybackIntentSnapshot: (intent: Bool, engineCallbackGeneration: Int)?
    @ObservationIgnored private(set) var explicitPauseGeneration = 0
    @ObservationIgnored private(set) var explicitSeekGeneration: UInt64 = 0
    @ObservationIgnored private(set) var lastExplicitSeekTarget: TimeInterval?
    @ObservationIgnored var onExplicitRecoverySeek: (@MainActor () -> Void)?
    @ObservationIgnored var onExplicitRetryRequested: (@MainActor () -> Void)?
    @ObservationIgnored var onExplicitReferenceReconnectReopen: (@MainActor (Double) -> Bool)?
    @ObservationIgnored var onAcceptedLocalAudioSeekRetired: (@MainActor (TimeInterval, Bool) -> Bool)?
    @ObservationIgnored var onBufferingPressure: ((Int) -> Void)?
    @ObservationIgnored var onFirstFramePresented: (@MainActor () -> Void)?
    @ObservationIgnored var onExplicitPlaybackStartRequested: (@MainActor () -> Void)?
    @ObservationIgnored var onPlaybackEnded: (@MainActor () -> Void)?
    @ObservationIgnored var onNextTrackRequested: (@MainActor () -> Void)?
    @ObservationIgnored var onPreviousTrackRequested: (@MainActor () -> Void)?
    @ObservationIgnored var restoreUserInterfaceForPictureInPictureStop: (() async -> Bool)?
    @ObservationIgnored var onPictureInPictureDidStart: (@MainActor () -> Void)?
    @ObservationIgnored var onPictureInPictureDidStop: (@MainActor () -> Void)?
    @ObservationIgnored var onPictureInPictureFailedToStart: (@MainActor () -> Void)?
    @ObservationIgnored var resolveAirPlayDirectStream: ((_ preferredQuality: Int?) async throws -> BiliAPIClient.CastResolvedMedia)?
    /// 弹幕同步层后端的媒体时钟宿主；引擎不支持（直播/测试桩）时为 nil。
    var danmakuSyncPlayer: AVPlayer? { engine.danmakuSyncPlayer }
    #if DEBUG
        @ObservationIgnored var onVideoDetailPlaybackDiagnosticSurfaceEvent:
            (@MainActor (VideoDetailPlaybackDiagnosticSurfaceEvent) -> Void)?
        @ObservationIgnored var onVideoDetailPlaybackDiagnosticLayoutEvent: (@MainActor (VideoDetailPlaybackDiagnosticLayoutEvent) -> Void)?
        var debugPlayerIdentity: ObjectIdentifier { ObjectIdentifier(self) }
        var debugAVPlayerIdentity: ObjectIdentifier? { engine.debugPlayerIdentity }
        var debugAVPlayerItemIdentity: ObjectIdentifier? { engine.debugPlayerItemIdentity }
        var debugHasUsableVideoFrame: Bool? {
            guard let image = engine.currentVideoFrameImage() else { return nil }
            return !image.biliLooksLikeBlackFrame
        }
    #endif
    @ObservationIgnored private(set) var currentTime: TimeInterval = 0
    var duration: TimeInterval? {
        didSet { if duration != oldValue { durationSubject.send(duration) } }
    }
    var isPlaying = false {
        didSet { if isPlaying != oldValue { isPlayingSubject.send(isPlaying) } }
    }
    var isSeekable = false {
        didSet { if isSeekable != oldValue { isSeekableSubject.send(isSeekable) } }
    }
    var playbackRate: BiliPlaybackRate = .x10 {
        didSet { if playbackRate != oldValue { playbackRateSubject.send(playbackRate) } }
    }
    var isPreparing = true {
        didSet { if isPreparing != oldValue { isPreparingSubject.send(isPreparing) } }
    }
    var isBuffering = false {
        didSet { if isBuffering != oldValue { isBufferingSubject.send(isBuffering) } }
    }
    var pictureInPictureErrorMessage: String?
    var errorMessage: String? {
        didSet { if errorMessage != oldValue { errorMessageSubject.send(errorMessage) } }
    }
    var isPictureInPictureActive = false {
        didSet {
            guard isPictureInPictureActive != oldValue else { return }
            updateDisplayWakeIfActive()
            isPictureInPictureActiveSubject.send(isPictureInPictureActive)
        }
    }
    private(set) var isPictureInPictureEnabled = false {
        didSet { if isPictureInPictureEnabled != oldValue { isPictureInPictureEnabledSubject.send(isPictureInPictureEnabled) } }
    }
    var volume: Float = 1
    var isMuted = false
    private(set) var loadingProgress = 0.08 {
        didSet { if loadingProgress != oldValue { loadingProgressSubject.send(loadingProgress) } }
    }
    private(set) var hasPresentedPlayback = false {
        didSet {
            guard hasPresentedPlayback != oldValue else { return }
            updateDisplayWakeIfActive()
            hasPresentedPlaybackSubject.send(hasPresentedPlayback)
        }
    }
    private(set) var isPlaybackSurfaceReady = false
    private(set) var isCurrentPlaybackSurfaceReadyForDisplay = false {
        didSet { if isCurrentPlaybackSurfaceReadyForDisplay != oldValue { isCurrentPlaybackSurfaceReadyForDisplaySubject.send(isCurrentPlaybackSurfaceReadyForDisplay) } }
    }
    private(set) var isAwaitingAppBackgroundSurfaceRecovery = false
    private(set) var activeSponsorBlockSegment: SponsorBlockSegment?
    private(set) var recentSponsorBlockSkipNotice: SponsorBlockSkipNotice? {
        didSet { if recentSponsorBlockSkipNotice != oldValue { recentSponsorBlockSkipNoticeSubject.send(recentSponsorBlockSkipNotice) } }
    }
    private(set) var prepareElapsedMilliseconds: Int?
    private(set) var firstFrameElapsedMilliseconds: Int? {
        didSet { if firstFrameElapsedMilliseconds != oldValue { firstFrameElapsedMillisecondsSubject.send(firstFrameElapsedMilliseconds) } }
    }
    private(set) var bufferingCount = 0
    private(set) var startupBufferCount = 0
    private(set) var startupStallCount = 0
    private(set) var rebufferCount = 0
    private(set) var didSuspendDuringStartup = false
    @ObservationIgnored private(set) var lastBufferingPressureReason = "rebuffer"
    private(set) var lastBufferingElapsedMilliseconds: Int?
    private(set) var playbackPhase: PlayerPlaybackPhase = .idle {
        didSet {
            guard playbackPhase != oldValue else { return }
            updateDisplayWakeIfActive()
            playbackPhaseSubject.send(playbackPhase)
        }
    }
    private(set) var isBackgroundPlaybackEnabled = false
    private(set) var canRequestNextTrack = false
    private(set) var canRequestPreviousTrack = false
    private(set) var recoveryAttemptCount = 0
    private(set) var engineDiagnostics: PlayerEngineDiagnostics = .empty {
        didSet { if engineDiagnostics != oldValue { engineDiagnosticsSubject.send(engineDiagnostics) } }
    }
    private(set) var videoPresentationSize: CGSize = .zero {
        didSet { if videoPresentationSize != oldValue { videoPresentationSizeSubject.send(videoPresentationSize) } }
    }
    private(set) var lastFailureReason: HLSBridgeFailureReason?
    private(set) var isUserSeeking = false {
        didSet { if isUserSeeking != oldValue { isUserSeekingSubject.send(isUserSeeking) } }
    }
    private(set) var isAwaitingInitialManualPlayback = false {
        didSet { if isAwaitingInitialManualPlayback != oldValue { isAwaitingInitialManualPlaybackSubject.send(isAwaitingInitialManualPlayback) } }
    }
    private(set) var isAwaitingRelatedVideoReturnPlayback = false {
        didSet { if isAwaitingRelatedVideoReturnPlayback != oldValue { isAwaitingRelatedVideoReturnPlaybackSubject.send(isAwaitingRelatedVideoReturnPlayback) } }
    }
    private(set) var videoAspectMode: PlayerVideoAspectMode = .fit
    private(set) var videoMirrorTransform: PlayerVideoMirrorTransform = .identity
    private(set) var isFullscreenScreenLocked = false {
        didSet { if isFullscreenScreenLocked != oldValue { isFullscreenScreenLockedSubject.send(isFullscreenScreenLocked) } }
    }
    private(set) var isSwitchingAirPlayDirectStream = false
    private(set) var isUsingAirPlayDirectStream = false
    private(set) var airPlayDirectStreamErrorMessage: String?
    private(set) var airPlayDirectStreamQuality: Int?
    private(set) var airPlayDirectStreamQualityTitle: String?
    private(set) var airPlayAvailableQualities: [CastQualityOption] = []
    private(set) var isExternalPlaybackActivePublished = false {
        didSet {
            guard isExternalPlaybackActivePublished != oldValue else { return }
            updateDisplayWakeIfActive()
            isExternalPlaybackActivePublishedSubject.send(isExternalPlaybackActivePublished)
        }
    }
    private(set) var suppressesAutomaticAirPlayExternalPlayback = false
    @ObservationIgnored private let durationSubject = CurrentValueSubject<TimeInterval?, Never>(nil)
    @ObservationIgnored private let isPlayingSubject = CurrentValueSubject<Bool, Never>(false)
    @ObservationIgnored private let isSeekableSubject = CurrentValueSubject<Bool, Never>(false)
    @ObservationIgnored private let playbackRateSubject = CurrentValueSubject<BiliPlaybackRate, Never>(.x10)
    @ObservationIgnored private let isPreparingSubject = CurrentValueSubject<Bool, Never>(true)
    @ObservationIgnored private let isBufferingSubject = CurrentValueSubject<Bool, Never>(false)
    @ObservationIgnored private let errorMessageSubject = CurrentValueSubject<String?, Never>(nil)
    @ObservationIgnored private let isPictureInPictureActiveSubject = CurrentValueSubject<Bool, Never>(false)
    @ObservationIgnored private let isPictureInPictureEnabledSubject = CurrentValueSubject<Bool, Never>(false)
    @ObservationIgnored private let loadingProgressSubject = CurrentValueSubject<Double, Never>(0.08)
    @ObservationIgnored private let hasPresentedPlaybackSubject = CurrentValueSubject<Bool, Never>(false)
    @ObservationIgnored private let isCurrentPlaybackSurfaceReadyForDisplaySubject = CurrentValueSubject<Bool, Never>(false)
    @ObservationIgnored private let recentSponsorBlockSkipNoticeSubject = CurrentValueSubject<SponsorBlockSkipNotice?, Never>(nil)
    @ObservationIgnored private let firstFrameElapsedMillisecondsSubject = CurrentValueSubject<Int?, Never>(nil)
    @ObservationIgnored private let playbackPhaseSubject = CurrentValueSubject<PlayerPlaybackPhase, Never>(.idle)
    @ObservationIgnored private let engineDiagnosticsSubject = CurrentValueSubject<PlayerEngineDiagnostics, Never>(.empty)
    @ObservationIgnored private let videoPresentationSizeSubject = CurrentValueSubject<CGSize, Never>(.zero)
    @ObservationIgnored private let isUserSeekingSubject = CurrentValueSubject<Bool, Never>(false)
    @ObservationIgnored private let isAwaitingInitialManualPlaybackSubject = CurrentValueSubject<Bool, Never>(false)
    @ObservationIgnored private let isAwaitingRelatedVideoReturnPlaybackSubject = CurrentValueSubject<Bool, Never>(false)
    @ObservationIgnored private let isFullscreenScreenLockedSubject = CurrentValueSubject<Bool, Never>(false)
    @ObservationIgnored private let isExternalPlaybackActivePublishedSubject = CurrentValueSubject<Bool, Never>(false)
    @ObservationIgnored private let isNativeFullScreenPresentedSubject = CurrentValueSubject<Bool, Never>(false)
    @ObservationIgnored private let engineBindingRevisionSubject = CurrentValueSubject<Int, Never>(0)
    var durationPublisher: AnyPublisher<TimeInterval?, Never> { durationSubject.eraseToAnyPublisher() }
    var isPlayingPublisher: AnyPublisher<Bool, Never> { isPlayingSubject.eraseToAnyPublisher() }
    var isSeekablePublisher: AnyPublisher<Bool, Never> { isSeekableSubject.eraseToAnyPublisher() }
    var playbackRatePublisher: AnyPublisher<BiliPlaybackRate, Never> { playbackRateSubject.eraseToAnyPublisher() }
    var isPreparingPublisher: AnyPublisher<Bool, Never> { isPreparingSubject.eraseToAnyPublisher() }
    var isBufferingPublisher: AnyPublisher<Bool, Never> { isBufferingSubject.eraseToAnyPublisher() }
    var errorMessagePublisher: AnyPublisher<String?, Never> { errorMessageSubject.eraseToAnyPublisher() }
    var isPictureInPictureActivePublisher: AnyPublisher<Bool, Never> { isPictureInPictureActiveSubject.eraseToAnyPublisher() }
    var isPictureInPictureEnabledPublisher: AnyPublisher<Bool, Never> { isPictureInPictureEnabledSubject.eraseToAnyPublisher() }
    var loadingProgressPublisher: AnyPublisher<Double, Never> { loadingProgressSubject.eraseToAnyPublisher() }
    var hasPresentedPlaybackPublisher: AnyPublisher<Bool, Never> { hasPresentedPlaybackSubject.eraseToAnyPublisher() }
    var isCurrentPlaybackSurfaceReadyForDisplayPublisher: AnyPublisher<Bool, Never> { isCurrentPlaybackSurfaceReadyForDisplaySubject.eraseToAnyPublisher() }
    var recentSponsorBlockSkipNoticePublisher: AnyPublisher<SponsorBlockSkipNotice?, Never> { recentSponsorBlockSkipNoticeSubject.eraseToAnyPublisher() }
    var firstFrameElapsedMillisecondsPublisher: AnyPublisher<Int?, Never> { firstFrameElapsedMillisecondsSubject.eraseToAnyPublisher() }
    var playbackPhasePublisher: AnyPublisher<PlayerPlaybackPhase, Never> { playbackPhaseSubject.eraseToAnyPublisher() }
    var engineDiagnosticsPublisher: AnyPublisher<PlayerEngineDiagnostics, Never> { engineDiagnosticsSubject.eraseToAnyPublisher() }
    var videoPresentationSizePublisher: AnyPublisher<CGSize, Never> { videoPresentationSizeSubject.eraseToAnyPublisher() }
    var isUserSeekingPublisher: AnyPublisher<Bool, Never> { isUserSeekingSubject.eraseToAnyPublisher() }
    var isAwaitingInitialManualPlaybackPublisher: AnyPublisher<Bool, Never> { isAwaitingInitialManualPlaybackSubject.eraseToAnyPublisher() }
    var isAwaitingRelatedVideoReturnPlaybackPublisher: AnyPublisher<Bool, Never> { isAwaitingRelatedVideoReturnPlaybackSubject.eraseToAnyPublisher() }
    var isFullscreenScreenLockedPublisher: AnyPublisher<Bool, Never> { isFullscreenScreenLockedSubject.eraseToAnyPublisher() }
    var isExternalPlaybackActivePublishedPublisher: AnyPublisher<Bool, Never> { isExternalPlaybackActivePublishedSubject.eraseToAnyPublisher() }
    var isNativeFullScreenPresentedPublisher: AnyPublisher<Bool, Never> { isNativeFullScreenPresentedSubject.eraseToAnyPublisher() }
    var engineBindingRevisionPublisher: AnyPublisher<Int, Never> { engineBindingRevisionSubject.eraseToAnyPublisher() }
    @ObservationIgnored private(set) var surfaceLayoutGeneration = 0
    var isCurrentPlaybackSurfaceReady: Bool { isCurrentPlaybackSurfaceReadyForDisplay }
    var videoAspectRatio: CGFloat? {
        guard videoPresentationSize.width > 0, videoPresentationSize.height > 0 else { return nil }
        return videoPresentationSize.width / videoPresentationSize.height
    }
    var requestedAudioStream: DASHStream? { streamSource.audioStream }
    @ObservationIgnored private(set) var lastUserSeekAt: Date?
    let playbackClock = PlayerPlaybackClock()
    let speedBoostModel = PlayerSpeedBoostModel()
    @ObservationIgnored private var hasAppliedInitialDefaultPlaybackRate = false
    @ObservationIgnored private var referenceIntentEpoch:UInt64=0
    private(set) var wantsAutoplay = true {
        didSet { if wantsAutoplay != oldValue { referenceIntentEpoch &+= 1;updateDisplayWakeIfActive() } }
    }
    #if DEBUG
        @ObservationIgnored private var debugManualPauseStartedAt: Double?
    #endif
    let metricsID: String
    private let metricsStartTime = CACurrentMediaTime()
    private let originalStreamSource: PlayerStreamSource
    @ObservationIgnored private var referenceSourceOverride:PlayerStreamSource?
    private var streamSource:PlayerStreamSource {referenceSourceOverride ?? originalStreamSource}
    @ObservationIgnored var referencePlaybackContext:ReferencePlaybackContext?
    // Set only by a verified explicit completed-download route. Never infer
    // a write target from UI presentation metadata or an unrelated file.
    @ObservationIgnored var explicitOfflineProgressEntryID:String?
    let referencePlaybackOwnerID=UUID()
    /// Synchronous, side-effect-free preflight of the actual target engine's
    /// declared source while the old presentation still owns its context.
    func canTransitionReferenceListen(to mode:PlayerPlaybackContentMode,position:TimeInterval,
                                      candidate:MacDeclaredPlaybackPlan?=nil)->Bool {
        guard !isTerminated,let context=referencePlaybackContext,
              context.owns(ownerID:referencePlaybackOwnerID) else{return false}
        if mode == .audioOnly {
            if let candidate {
                guard streamSource.playbackContentMode == .audioOnly else{return false}
                return context.canPrepareRecoveredAVTransition(candidate,base:streamSource,position:position)
            }
            return context.sourceForAVTransition(base:streamSource,position:position,mode:mode)
                .map(AVPlayerHLSBridgeEngine.canPrepareStreamSource)==true
        }
        if context.receipt.enginePreference == .avPlayer {
            // The initial AV preference survives Listen; validate the exact
            // actual AV video presentation before transferring the old owner.
            return context.sourceForAVTransition(base:streamSource,position:position,mode:mode)
                .map(AVPlayerHLSBridgeEngine.canPrepareStreamSource)==true
        }
        return context.sourceForPlatformTransition(base:streamSource,position:position,mode:mode)?.videoURL != nil
    }
    /// A manually selected exact rendition is still subject to the actual
    /// captured AV presentation's existing decoder/SegmentBase capability.
    /// This preview does not mutate the native owner or consume a request.
    func canPrepareReferenceManualAVPlan(_ candidate:MacDeclaredPlaybackPlan,position:TimeInterval)->Bool {
        guard !isTerminated,let context=referencePlaybackContext,
              context.owns(ownerID:referencePlaybackOwnerID),
              context.receipt.enginePreference == .avPlayer else{return false}
        return context.canPrepareRecoveredAVTransition(candidate,base:streamSource,position:position)
    }
    struct ReferenceOwnerFence:Equatable {
        let ownerID:UUID
        let engineID:ObjectIdentifier
        let preparationGeneration:Int
        let callbackGeneration:Int
        let intentEpoch:UInt64
        let userSeek:Date?
        let explicitPause:Int
        let explicitSeek:UInt64
        let wantsAutoplay:Bool
        let allowsPlatformPiP:Bool
        let tracksPlaybackIntent:Bool
    }
    func referenceOwnerFence(
        for candidate:PlayerRenderingEngine,
        allowsPlatformPiP:Bool=false,
        tracksPlaybackIntent:Bool=true
    )->ReferenceOwnerFence? {
        guard engine===candidate,!isTerminated,ActivePlaybackCoordinator.shared.isActive(self),
              referencePlaybackContext?.owns(ownerID:referencePlaybackOwnerID)==true,
              !isStandbyPrewarm,allowsPlatformPiP || !isPictureInPictureActive else{return nil}
        return .init(ownerID:referencePlaybackOwnerID,engineID:ObjectIdentifier(engine),
            preparationGeneration:mediaPreparationGeneration,callbackGeneration:engineCallbackGeneration,
            intentEpoch:referenceIntentEpoch,userSeek:lastUserSeekAt,
            explicitPause:tracksPlaybackIntent ? explicitPauseGeneration : 0,
            explicitSeek:explicitSeekGeneration,
            wantsAutoplay:tracksPlaybackIntent ? wantsAutoplay : false,
            allowsPlatformPiP:allowsPlatformPiP,
            tracksPlaybackIntent:tracksPlaybackIntent)
    }
    /// Same-owner surface attachment during cold preparation is expected.
    /// Engine/prepare/callback generation and intent/seek, not view geometry,
    /// own the verified backend request; the native surface has its own gate.
    func referenceOwnerFenceIsCurrent(_ fence:ReferenceOwnerFence,for candidate:PlayerRenderingEngine)->Bool {
        referenceOwnerFence(
            for:candidate,
            allowsPlatformPiP:fence.allowsPlatformPiP,
            tracksPlaybackIntent:fence.tracksPlaybackIntent
        )==fence
    }
    func commitReferenceRecoveredSource(expected:PlayerStreamSource,replacement:PlayerStreamSource,
                                        fence:ReferenceOwnerFence,engine candidate:PlayerRenderingEngine)->Bool {
        guard referenceOwnerFenceIsCurrent(fence,for:candidate),
              streamSource.videoURL==expected.videoURL,streamSource.audioURL==expected.audioURL,
              streamSource.videoStream==expected.videoStream,streamSource.audioStream==expected.audioStream,
              pendingStartupResume.map({$0.time<=0.25 || $0.time==expected.resumeTime}) ?? true,
              seamlessPlaybackHandoffSource==nil else{return false}
        referenceSourceOverride=replacement
        return true
    }

    private struct ReferenceDeferredReconnect {
        var ticket:SharedReferenceDASHRecoveryOwner.DeferredReconnect
        let context:ReferencePlaybackContext
        let engineID:ObjectIdentifier
        let callbackGeneration:Int
        let preparationGeneration:Int
        var pauseGeneration:Int
        var seekGeneration:UInt64
        var intentEpoch:UInt64
        var requiresExplicitRetry=false
    }
    @ObservationIgnored private var referenceDeferredReconnect:ReferenceDeferredReconnect?
    @ObservationIgnored private var referenceReconnectReopenTarget:Double?
    @ObservationIgnored private var referenceNativeRecoveryTask:Task<Void,Never>?
    @ObservationIgnored private var referenceNativeRecoveryTaskID:UUID?
    @ObservationIgnored private var referenceReturningCastPermit:ReferenceCastPermit?
    @ObservationIgnored private var referenceAirPlayReturnPending=false
    @ObservationIgnored private var referenceForwardPiPController:AVPictureInPictureController?
    @ObservationIgnored private var referenceForwardPiPDidStart=false
    private func cancelReferenceNativeRecovery(preservingDeferredReconnect:Bool=false){
        if var pending=referenceDeferredReconnect {
            if preservingDeferredReconnect,referenceNativeRecoveryTask==nil {
                pending.requiresExplicitRetry=true;referenceDeferredReconnect=pending
            }else{
                // A consumed refresh is never refunded. Its stopped/old
                // epoch player can only be reopened on a new explicit command.
                if referenceNativeRecoveryTask != nil{referenceReconnectReopenTarget=pending.ticket.position}
                pending.context.recoveryOwner.cancelDeferredReconnect(pending.ticket.id);referenceDeferredReconnect=nil
            }
        }
        referenceNativeRecoveryTask?.cancel();referenceNativeRecoveryTask=nil;referenceNativeRecoveryTaskID=nil
        referenceReturningCastPermit=nil
        if let controller=referenceForwardPiPController {
            referenceForwardPiPController=nil;referenceForwardPiPDidStart=false
            rejectReferenceForwardPiP(controller,reason:"cancelled")
        }
    }
    private func deferReferenceTerminalReconnect(context:ReferencePlaybackContext,reason:HLSBridgeFailureReason,preservedIntent:Bool)->Bool {
        if let pending=referenceDeferredReconnect,pending.context===context{return true}
        guard referenceNativeRecoveryTask==nil,!isTerminated,!isStandbyPrewarm,!isUserSeeking,
              navigationAudioSuspension==nil,ActivePlaybackCoordinator.shared.isActive(self),
              context.ownsReconnectPresentation(ownerID:referencePlaybackOwnerID) else{return false}
        let terminal:Bool
        if let mpv=engine as? MPVPlayerRenderingEngine {
            terminal=context.ownsPreviouslySubmittedForReconnect(ownerID:referencePlaybackOwnerID,attempt:mpv.referenceNativeAttempt)
        }else if let av=engine as? AVPlayerHLSBridgeEngine {terminal=av.hasExactReferenceTerminalForReconnect}
        else{terminal=false}
        let position=streamSourceForPreparation().resumeTime
        guard let ticket=context.recoveryOwner.deferTerminalReconnect(plan:context.currentPlan,reason:reason,position:position,
            wantsPlayback:preservedIntent,ownerCurrent:true,actualNativeTerminal:terminal) else{return false}
        mediaPreparationTask?.cancel();mediaPreparationTask=nil;mediaPreparationGeneration &+= 1
        context.retireNativeSubmissionForReconnect(ownerID:referencePlaybackOwnerID)
        invalidateReferenceHistoryResume();failedAttemptFenceActive=true
        referenceDeferredReconnect = .init(ticket:ticket,context:context,engineID:ObjectIdentifier(engine),
            callbackGeneration:engineCallbackGeneration,preparationGeneration:mediaPreparationGeneration,
            pauseGeneration:explicitPauseGeneration,seekGeneration:explicitSeekGeneration,intentEpoch:referenceIntentEpoch)
        engine.stop();wantsAutoplay=preservedIntent;isPlaying=false;isPreparing=false;isBuffering=preservedIntent
        playbackPhase=preservedIntent ? .recovering:.paused
        PlayerMetricsLog.diagnostic("referenceReconnect=deferredOfflineTerminal")
        return true
    }
    /// Explicit interaction is authoritative even when the old decoder was
    /// stopped for the outage. Never auto-resume the pre-seek position.
    private func handleParkedReferenceReconnectSeek(progress:Double?=nil,delta:Double?=nil)->Bool {
        let parked=referenceDeferredReconnect
        guard let previousPosition=parked?.ticket.position ?? referenceReconnectReopenTarget else{return false}
        if let parked {
            guard contextForParkedReconnectIsCurrent(parked) else{cancelReferenceNativeRecovery();return true}
        }else{
            guard !isTerminated,ActivePlaybackCoordinator.shared.isActive(self),
                  referencePlaybackContext?.ownsReconnectPresentation(ownerID:referencePlaybackOwnerID)==true else{return true}
        }
        let total=duration ?? durationHint
        let requested:Double
        if let progress {
            guard progress.isFinite,let total,total.isFinite,total>0 else{return true}
            requested=min(max(progress,0),1)*total
        }else if let delta,delta.isFinite {
            let target=previousPosition+delta
            guard target.isFinite else{return true}
            requested=max(0,min(target,total.flatMap{$0.isFinite && $0>0 ? $0:nil} ?? Double.greatestFiniteMagnitude))
        }else{return true}
        markUserSeekIntent() // invalidates exact prior seek/pause witness; a consumed request is cancelled, never refunded
        if var pending=referenceDeferredReconnect,pending.ticket.id==parked?.ticket.id {
            guard contextForParkedReconnectIsCurrent(pending),
                  let updated=pending.context.recoveryOwner.retargetDeferredReconnect(pending.ticket,position:requested,
                    wantsPlayback:false,ownerCurrent:true) else{
                cancelReferenceNativeRecovery();return true
            }
            pending.ticket=updated;pending.requiresExplicitRetry=true;referenceDeferredReconnect=pending
        }
        if referenceDeferredReconnect==nil,referenceReconnectReopenTarget != nil{referenceReconnectReopenTarget=requested}
        pendingStartupResume=nil;lastExplicitSeekTarget=requested
        updatePlaybackTime(requested,force:true,countsAsNaturalPlayback:false,isExplicitSeek:true)
        wantsAutoplay=false;isPlaying=false;isPreparing=false;isBuffering=false;playbackPhase = .paused
        syncRemotePlaybackControls();return true
    }
    private func contextForParkedReconnectIsCurrent(_ pending:ReferenceDeferredReconnect)->Bool {
        referencePlaybackContext===pending.context && ObjectIdentifier(engine)==pending.engineID
            && engineCallbackGeneration==pending.callbackGeneration && mediaPreparationGeneration==pending.preparationGeneration
            && !isTerminated && ActivePlaybackCoordinator.shared.isActive(self)
            && pending.context.ownsReconnectPresentation(ownerID:referencePlaybackOwnerID)
    }
    private func reopenReferenceAfterConsumedReconnectOnExplicitRequest()->Bool {
        guard let target=referenceReconnectReopenTarget,target.isFinite,target>=0,
              !isTerminated,referenceDeferredReconnect==nil,referenceNativeRecoveryTask==nil,
              let context=referencePlaybackContext,context.ownsReconnectPresentation(ownerID:referencePlaybackOwnerID),
              ActivePlaybackCoordinator.shared.isActive(self),let reopen=onExplicitReferenceReconnectReopen,
              reopen(target) else{return false}
        // Keep the target until the real FE owner closes this player; an
        // explicitly cancelled queued reopen must remain explicitly retryable.
        return true
    }
    private func resumeReferenceDeferredReconnect(explicitUserRetry:Bool=false)->Bool {
        guard var pending=referenceDeferredReconnect else{return false}
        let context=pending.context,recovery=context.recoveryOwner
        guard !isTerminated,!isUserSeeking,navigationAudioSuspension==nil,ActivePlaybackCoordinator.shared.isActive(self),
              referencePlaybackContext===context,ObjectIdentifier(engine)==pending.engineID,
              engineCallbackGeneration==pending.callbackGeneration,mediaPreparationGeneration==pending.preparationGeneration,
              context.ownsReconnectPresentation(ownerID:referencePlaybackOwnerID) else{
            recovery.cancelDeferredReconnect(pending.ticket.id);referenceDeferredReconnect=nil;return false
        }
        if explicitUserRetry,referenceNativeRecoveryTask==nil {
            guard let updated=recovery.retargetDeferredReconnect(pending.ticket,position:pending.ticket.position,
                wantsPlayback:true,ownerCurrent:true) else{return false}
            pending.ticket=updated;pending.requiresExplicitRetry=false
            pending.pauseGeneration=explicitPauseGeneration;pending.seekGeneration=explicitSeekGeneration;pending.intentEpoch=referenceIntentEpoch
            referenceDeferredReconnect=pending;wantsAutoplay=true;playbackPhase = .recovering
        }
        guard !pending.requiresExplicitRetry,pending.pauseGeneration==explicitPauseGeneration,
              pending.seekGeneration==explicitSeekGeneration,pending.intentEpoch==referenceIntentEpoch else{return true}
        guard referenceNativeRecoveryTask==nil,NetworkPathSnapshot.shared.networkUnavailable==false else{return true}
        let ticket=pending.ticket,base=streamSourceForPreparation().withResumeTime(ticket.position)
        let exact=pending
        let current:@MainActor @Sendable ()->Bool={[weak self,weak context] in
            guard let self,let context,let parked=self.referenceDeferredReconnect,parked.ticket.id==ticket.id,
                  self.referencePlaybackContext===context,!self.isTerminated,!self.isUserSeeking,
                  self.navigationAudioSuspension==nil,ActivePlaybackCoordinator.shared.isActive(self),
                  ObjectIdentifier(self.engine)==exact.engineID,self.engineCallbackGeneration==exact.callbackGeneration,
                  self.mediaPreparationGeneration==exact.preparationGeneration,self.explicitPauseGeneration==exact.pauseGeneration,
                  self.explicitSeekGeneration==exact.seekGeneration,self.referenceIntentEpoch==exact.intentEpoch,
                  context.ownsReconnectPresentation(ownerID:self.referencePlaybackOwnerID) else{return false}
            return true
        }
        guard recovery.takeDeferredReconnect(ticket,ownerCurrent:current()) else{return true}
        let taskID=UUID();referenceNativeRecoveryTaskID=taskID
        referenceNativeRecoveryTask=Task{@MainActor [weak self,weak context] in
            defer{recovery.cancelDeferredReconnect(ticket.id)}
            guard let self,let context else{return}
            defer{if self.referenceNativeRecoveryTaskID==taskID {
                self.referenceNativeRecoveryTask=nil;self.referenceNativeRecoveryTaskID=nil
                if self.referenceDeferredReconnect?.ticket.id==ticket.id{self.referenceDeferredReconnect=nil}
            }}
            do {
                let result=try await recovery.resolveDeferredReconnect(ticket,ownerCurrent:current)
                guard current(),!Task.isCancelled,context.commitReconnectedPlan(result.plan,ticket:ticket,
                    ownerID:self.referencePlaybackOwnerID,base:base,apply:{self.referenceSourceOverride=$0}) else{throw CancellationError()}
                self.referenceDeferredReconnect=nil;self.referenceNativeRecoveryTask=nil;self.referenceNativeRecoveryTaskID=nil
                self.bindEngine(self.engine,restoreVolumeState:true)
                self.pendingStartupResume=nil
                self.updatePlaybackTime(ticket.position,force:true,countsAsNaturalPlayback:false)
                self.lastFailureReason=nil;self.errorMessage=nil;self.failedAttemptFenceActive=false
                self.wantsAutoplay=ticket.wantsPlayback
                if let mpv=self.engine as? MPVPlayerRenderingEngine {
                    context.configureReferenceMPV(mpv,ownerCurrent:{[weak self,weak context] in
                        guard let self,let context else{return false}
                        return self.referencePlaybackContext===context && context.owns(ownerID:self.referencePlaybackOwnerID)
                    })
                }
                self.rebuildMediaAfterPlaybackInterruption(allowsDetachedSurface:self.allowsPlaybackRecoveryWithDetachedSurface,explicitReferenceRetry:true)
                PlayerMetricsLog.diagnostic("referenceReconnect=committedExactNewEpoch")
            }catch{
                guard current(),!Task.isCancelled else{return}
                self.referenceReconnectReopenTarget=ticket.position
                self.recordPlaybackFailure(message:error.localizedDescription,reason:ticket.reason)
                self.playbackPhase = .failed(self.errorMessage);self.wantsAutoplay=false
                self.onPlaybackFailureWithReason?(self.errorMessage,self.lastFailureReason);self.onPlaybackFailure?(self.errorMessage)
            }
        }
        return true
    }
    /// A real submitted native failure consumes the same bounded Mac recovery
    /// owner as pre-native preparation. No second mobile URL/quality resolver.
    func recoverReferencePlaybackFailure(reason:HLSBridgeFailureReason?,preservedIntent:Bool)->Bool {
        guard let context=referencePlaybackContext else{return false}
        if let reason,referenceForwardPiPController==nil,
           (engine as? AVPlayerHLSBridgeEngine)?.currentReferenceCastPermit==nil,
           deferReferenceTerminalReconnect(context:context,reason:reason,preservedIntent:preservedIntent){return true}
        if let av=engine as? AVPlayerHLSBridgeEngine,let permit=av.currentReferenceCastPermit {
            // Cast projection failure is not canonical DASH/audio evidence.
            if referenceReturningCastPermit===permit {
                cancelReferenceNativeRecovery()
                return false
            }
            if !av.isExternalPlaybackActive,DLNACastSessionManager.shared.airPlayRouteName==nil {
                if UIApplication.shared.applicationState == .background || isPictureInPictureActive {
                    referenceAirPlayReturnPending=true
                    return false
                }
                return returnReferenceAirPlayToLocal(preservedIntent:preservedIntent)
            }
            return retryCurrentReferenceAirPlayProjection(av:av,permit:permit,reason:reason,preservedIntent:preservedIntent)
        }
        if referenceForwardPiPController != nil {
            // A real current native terminal failure wins over a pending
            // screen transition. Do not hide it behind an expired-manifest
            // fetch or admit a second shared recovery request.
            cancelReferenceNativeRecovery()
            return false
        }
        if referenceNativeRecoveryTask != nil{return true}
        if let reason,let av=engine as? AVPlayerHLSBridgeEngine,let item=av.currentReferenceTerminalItem {
            return refreshReferenceAVDeclaration(av:av,context:context,item:item,trigger:.terminal(reason),
                returnsToMPV:false,preservedIntent:preservedIntent)
        }
        // Pre-native failures already went through the shared execute owner.
        // Until AV adapter reports an equivalent actual native grant it cannot
        // create another recovery owner here.
        guard let reason,let candidate=engine as? MPVPlayerRenderingEngine,
              let fence=referenceOwnerFence(for:candidate),!isUserSeeking,
              context.ownsNativeSubmission(ownerID:referencePlaybackOwnerID,attempt:candidate.referenceNativeAttempt) else{return false}
        let recovery=context.recoveryOwner,initialPlan=context.currentPlan
        let nativeAttempt=candidate.referenceNativeAttempt,declaredVideo=candidate.referenceSubmittedDeclaredVideoURL
        let retainedToken=candidate.referenceRetainedAudioToken
        let base=streamSourceForPreparation()
        let current:@MainActor @Sendable()->Bool={[weak self,weak candidate,weak context] in
            guard let self,let candidate,let context,self.referencePlaybackContext===context,
                  self.referenceOwnerFenceIsCurrent(fence,for:candidate),context.recoveryOwner===recovery,
                  !self.isUserSeeking else{return false}
            return true
        }
        if reason.category != .externalAudioExhausted {
            if let retry=recovery.reserveVideoRetry(plan:initialPlan,reason:reason,currentAttempt:nativeAttempt,
                actualDeclaredURL:declaredVideo,actualDirect:reason.directVideoOpenReceipt?.attempt==nativeAttempt &&
                    reason.directVideoOpenReceipt?.exactURL==declaredVideo,
                existingExcluded:candidate.currentStartConfirmedFailedVideoURLs,hasPresented:hasPresentedPlayback,ownerCurrent:current()) {
                guard context.commitRecoveredPlan(retry.plan,expected:initialPlan,ownerID:referencePlaybackOwnerID,base:base,
                    apply:{self.commitReferenceRecoveredSource(expected:base,replacement:$0,fence:fence,engine:candidate)}) != nil else{return false}
                finishReferenceNativeRebuild(candidate,context:context,preservedIntent:preservedIntent)
                return true
            }
            guard let ticket=recovery.reserveDeclaredRefresh(plan:initialPlan,trigger:.terminal(reason),
                ownerCurrent:current(),actualNativeTerminal:true) else{return false}
            let taskID=UUID();referenceNativeRecoveryTaskID=taskID
            candidate.stop()
            referenceNativeRecoveryTask=Task{@MainActor [weak self,weak candidate,weak context] in
                guard let self,let candidate,let context else{return}
                defer{if self.referenceNativeRecoveryTaskID==taskID {self.referenceNativeRecoveryTask=nil;self.referenceNativeRecoveryTaskID=nil}}
                do{
                    let result=try await recovery.resolveDeclaredRefresh(ticket,ownerCurrent:current)
                    guard current(),!Task.isCancelled,
                          context.commitRecoveredPlan(result.plan,expected:initialPlan,ownerID:self.referencePlaybackOwnerID,base:base,
                            apply:{self.commitReferenceRecoveredSource(expected:base,replacement:$0,fence:fence,engine:candidate)}) != nil else{throw CancellationError()}
                    self.finishReferenceNativeRebuild(candidate,context:context,preservedIntent:preservedIntent)
                }catch{
                    guard current(),!Task.isCancelled else{return}
                    recovery.retire();self.recordPlaybackFailure(message:error.localizedDescription,reason:reason)
                    self.playbackPhase = .failed(self.errorMessage)
                    self.onPlaybackFailureWithReason?(self.errorMessage,self.lastFailureReason)
                    self.onPlaybackFailure?(self.errorMessage)
                }
            }
            return true
        }
        let receipt=reason.audioAttemptReceipt ?? SharedAudioAttemptReceipt(admitted:[])
        guard let ticket=recovery.reserve(plan:initialPlan,receipt:receipt,source:"native",preferredVideoHost:declaredVideo?.host,
              ownerCurrent:current(),editingSeek:isUserSeeking) else{return false}
        let taskID=UUID();referenceNativeRecoveryTaskID=taskID
        referenceNativeRecoveryTask=Task{@MainActor [weak self,weak candidate,weak context] in
            guard let self,let candidate,let context else{return}
            var old=initialPlan,ownedTicket=ticket
            var oldSource=base
            defer{if self.referenceNativeRecoveryTaskID==taskID {self.referenceNativeRecoveryTask=nil;self.referenceNativeRecoveryTaskID=nil}}
            do {
                while current(),!Task.isCancelled {
                    let compatible:Bool
                    if case .compatible=ownedTicket.action{compatible=true}else{compatible=false}
                    if !compatible{candidate.stop()}
                    let result=try await recovery.resolve(ownedTicket,relay:nil,nativeOwner:nil,currentRound:2,ownerCurrent:current)
                    guard current(),!Task.isCancelled else{throw CancellationError()}
                    let keep=compatible && MacRetainedAudioCompatibilityPolicy.mayKeepNativeVideo(old:old,next:result.plan,
                        currentDeclaredURL:declaredVideo,tokenPresent:retainedToken != nil && candidate.referenceRetainedAudioToken==retainedToken,ownerCurrent:current())
                    if keep,let retainedToken {
                        let checked=await MacAudioPrecheckAdapter.run(result.plan,mediaID:context.receipt.id,
                            attempt:context.receipt.id,audioRound:2,nativeAttempt:nativeAttempt)
                        guard current(),!Task.isCancelled else{checked.outcome.backupProbeLease?.dispose();throw CancellationError()}
                        let exact=SharedReferenceDASHPreparation.audioReceipt(result.plan,checked)
                        let primary=(checked.outcome.deferredInitialPrimary ?? checked.outcome.audioFiles.first).flatMap(URL.init(string:))
                        var ordered=[URL]();for url in [primary].compactMap({$0})+(checked.outcome.fallbackAudio ?? []).compactMap(URL.init(string:)) where !ordered.contains(url){ordered.append(url)}
                        guard let committed=context.commitRecoveredPlan(result.plan,expected:old,ownerID:self.referencePlaybackOwnerID,base:oldSource,
                            apply:{self.commitReferenceRecoveredSource(expected:oldSource,replacement:$0,fence:fence,engine:candidate)}) else{
                            checked.outcome.backupProbeLease?.dispose();throw CancellationError()
                        }
                        if checked.outcome.allConfirmedUnavailable || ordered.isEmpty {
                            checked.outcome.backupProbeLease?.dispose();candidate.stop()
                            guard let next=recovery.reserve(plan:result.plan,receipt:exact,source:"retainedPrecheck",
                                preferredVideoHost:declaredVideo?.host,ownerCurrent:current(),editingSeek:self.isUserSeeking) else{throw PlayerEngineError.unsupportedMedia}
                            old=result.plan;oldSource=committed;ownedTicket=next;continue
                        }
                        let securityOwner=context.securityOwner,authority=context.receipt.referenceOwnerAuthority,scope=result.plan.scope
                        let reattached=await candidate.reattachReferenceRetainedAudio(token:retainedToken,plan:result.plan,ordered:ordered,
                            receipt:exact,lease:checked.outcome.backupProbeLease,ownerCurrent:{authority.isLive && securityOwner() && scope.isCurrent()})
                        guard current(),!Task.isCancelled else{throw CancellationError()}
                        if reattached {
                            context.markNativeSubmitted(ownerID:self.referencePlaybackOwnerID,attempt:nativeAttempt)
                            self.lastFailureReason=nil;self.errorMessage=nil;self.failedAttemptFenceActive=false
                            self.wantsAutoplay=preservedIntent
                            if preservedIntent{candidate.play()}
                            return
                        }
                        self.finishReferenceNativeRebuild(candidate,context:context,preservedIntent:preservedIntent);return
                    }
                    guard context.commitRecoveredPlan(result.plan,expected:old,ownerID:self.referencePlaybackOwnerID,base:oldSource,
                        apply:{self.commitReferenceRecoveredSource(expected:oldSource,replacement:$0,fence:fence,engine:candidate)}) != nil else{throw CancellationError()}
                    self.finishReferenceNativeRebuild(candidate,context:context,preservedIntent:preservedIntent);return
                }
            }catch{
                guard current(),!Task.isCancelled else{return}
                recovery.retire();self.recordPlaybackFailure(message:DASHAudioRecovery.exhausted,reason:reason)
                self.playbackPhase = .failed(self.errorMessage)
                self.onPlaybackFailureWithReason?(self.errorMessage,self.lastFailureReason)
                self.onPlaybackFailure?(self.errorMessage)
            }
        }
        return true
    }
    private static func admitsAdvertisedAVFallback(_ reason:HLSBridgeFailureReason)->Bool {
        switch reason.category {
        case .codecUnsupported,.hardwareDecodeRejected,.decoderFailed:return true
        default:return false
        }
    }
    /// AV/lock-screen/PiP recovery uses the existing shared exact declaration
    /// refresh budget, but only a real current native item can witness terminal
    /// recovery. A still-playing expired item remains intact before replacement.
    private func refreshReferenceAVDeclaration(av:AVPlayerHLSBridgeEngine,context:ReferencePlaybackContext,
        item:AVPlayerHLSBridgeEngine.ReferenceNativeItemReceipt,trigger:SharedReferenceDASHRecoveryOwner.DeclaredRefreshTrigger,
        returnsToMPV:Bool,preservedIntent:Bool)->Bool {
        if referenceNativeRecoveryTask != nil{return true}
        guard let fence=referenceOwnerFence(for:av,allowsPlatformPiP:true),!isUserSeeking,
              av.currentReferenceNativeItem==item else{return false}
        let actualTerminal:Bool
        switch trigger {
        case .terminal:actualTerminal=av.currentReferenceTerminalItem==item
        case .expiredSignedManifest:actualTerminal=false
        }
        let recovery=context.recoveryOwner,initialPlan=context.currentPlan,base=streamSourceForPreparation()
        let current:@MainActor @Sendable ()->Bool={[weak self,weak av,weak context] in
            guard let self,let av,let context,self.referencePlaybackContext===context,
                  self.referenceOwnerFenceIsCurrent(fence,for:av),context.recoveryOwner===recovery,
                  av.currentReferenceNativeItem==item,!self.isUserSeeking else{return false}
            return true
        }
        // A real current AV decoder failure may try its previously advertised
        // same-quality compatibility rendition before any declaration refresh.
        let advertisedFallback:MacDeclaredPlaybackPlan? = if case .terminal(let reason)=trigger,
            actualTerminal,!returnsToMPV,current(),Self.admitsAdvertisedAVFallback(reason) {
            context.advertisedAVFallback(ownerID:referencePlaybackOwnerID,base:base)
        }else{nil}
        let ticket=advertisedFallback==nil ? recovery.reserveDeclaredRefresh(plan:initialPlan,trigger:trigger,ownerCurrent:current(),
            actualNativeTerminal:actualTerminal):nil
        guard advertisedFallback != nil || ticket != nil else{return false}
        let taskID=UUID();referenceNativeRecoveryTaskID=taskID
        referenceNativeRecoveryTask=Task{@MainActor [weak self,weak av,weak context] in
            defer{if let ticket{recovery.abandonDeclaredRefresh(ticket)}}
            guard let self,let av,let context else{return}
            defer{if self.referenceNativeRecoveryTaskID==taskID{self.referenceNativeRecoveryTask=nil;self.referenceNativeRecoveryTaskID=nil}}
            var postCommitFence:ReferenceOwnerFence?
            var committedRevision:UInt64?
            do{
                let next:MacDeclaredPlaybackPlan
                if let advertisedFallback{next=advertisedFallback}
                else if let ticket{next=try await recovery.resolveDeclaredRefresh(ticket,ownerCurrent:current).plan}
                else{throw CancellationError()}
                guard current(),!Task.isCancelled else{throw CancellationError()}
                let apply:(PlayerStreamSource)->Bool={self.commitReferenceRecoveredSource(expected:base,replacement:$0,fence:fence,engine:av)}
                let committed = if advertisedFallback != nil {
                    context.commitAdvertisedAVFallback(next,expected:initialPlan,ownerID:self.referencePlaybackOwnerID,base:base,apply:apply)
                }else{context.commitRecoveredPlan(next,expected:initialPlan,ownerID:self.referencePlaybackOwnerID,base:base,apply:apply)}
                guard let committed else{throw CancellationError()}
                if returnsToMPV {
                    // Return path verifies the newly current plan again before
                    // releasing the still-working native AV item.
                    self.referenceNativeRecoveryTask=nil;self.referenceNativeRecoveryTaskID=nil
                    self.returnFromStandbyPiPToMPV();return
                }
                self.mediaPreparationTask?.cancel();self.mediaPreparationTask=nil
                self.mediaPreparationGeneration &+= 1
                let generation=self.mediaPreparationGeneration,revision=context.planGeneration
                self.lastFailureReason=nil;self.errorMessage=nil;self.failedAttemptFenceActive=false
                self.wantsAutoplay=preservedIntent
                postCommitFence=self.referenceOwnerFence(for:av,allowsPlatformPiP:true);committedRevision=revision
                try await self.preparePlatformMedia(source:committed,using:av,generation:generation,preservesCurrentItem:true)
                guard !Task.isCancelled,let postCommitFence,self.referenceOwnerFenceIsCurrent(postCommitFence,for:av),
                      self.referencePlaybackContext===context,context.owns(ownerID:self.referencePlaybackOwnerID),context.planGeneration==revision,
                      av.currentReferenceNativeItem?.planGeneration==revision else{return}
                if self.wantsAutoplay {self.startPreparedPlayback(allowsDetachedSurface:self.allowsPlaybackRecoveryWithDetachedSurface)}
                self.syncRemotePlaybackControls(forceNowPlayingTimeUpdate:true)
            }catch{
                guard !Task.isCancelled,self.referenceNativeRecoveryTaskID==taskID,self.engine===av,
                      self.referencePlaybackContext===context,context.owns(ownerID:self.referencePlaybackOwnerID) else{return}
                if let postCommitFence,let committedRevision {
                    guard self.referenceOwnerFenceIsCurrent(postCommitFence,for:av),context.planGeneration==committedRevision else{return}
                }else{guard current() else{return}}
                if returnsToMPV {
                    self.needsRestoreMPVOnForeground=true
                    PlayerMetricsLog.diagnostic("referencePiPReturn=declaredRefreshFailed")
                    return
                }
                // No second AV-specific fetch, alternate codec or fabricated audio receipt.
                let reason: HLSBridgeFailureReason? = if case .terminal(let reason)=trigger {reason}else{nil}
                self.recordPlaybackFailure(message:error.localizedDescription,reason:reason)
                self.playbackPhase = .failed(self.errorMessage)
                self.onPlaybackFailureWithReason?(self.errorMessage,self.lastFailureReason)
                self.onPlaybackFailure?(self.errorMessage)
            }
        }
        return true
    }
    private func finishReferenceNativeRebuild(_ candidate:MPVPlayerRenderingEngine,context:ReferencePlaybackContext,preservedIntent:Bool){
        guard engine===candidate,context.owns(ownerID:referencePlaybackOwnerID) else{return}
        candidate.stop();lastFailureReason=nil;errorMessage=nil;failedAttemptFenceActive=false
        mediaPreparationTask?.cancel();mediaPreparationTask=nil
        wantsAutoplay=preservedIntent
        context.configureReferenceMPV(candidate,ownerCurrent:{[weak self,weak context] in
            guard let self,let context else{return false};return self.referencePlaybackContext===context && context.owns(ownerID:self.referencePlaybackOwnerID)
        })
        rebuildMediaAfterPlaybackInterruption(allowsDetachedSurface:allowsPlaybackRecoveryWithDetachedSurface)
    }

    var surfaceHostWindowScene: UIWindowScene? { surfaceView?.window?.windowScene }
    private let durationHint: TimeInterval?
    @ObservationIgnored private var resumeTime: TimeInterval
    @ObservationIgnored private var referenceHistoryBinding: MobileReferenceHistoryBinding?
    func configureReferenceHistory(_ coordinator: SharedReferenceHistoryCoordinator,
        catalog: DesktopCatalog, movie: Movie, cid: Int, mediaID: UUID, diagnosticsOwnerID: UUID? = nil,
        explicitResumeAuthorization: (@Sendable () -> Bool)? = nil, defaults: UserDefaults = .standard,
        ownerCurrent: @escaping @MainActor () -> Bool) {
        if let existing = referenceHistoryBinding, existing.coordinator === coordinator { return }
        _ = referenceHistoryBinding?.retirePendingResume()
        referenceHistoryBinding = .init(coordinator: coordinator, catalog: catalog, movie: movie, cid: cid,
            mediaID: mediaID, diagnosticsOwnerID: diagnosticsOwnerID,
            explicitResumeAuthorization: explicitResumeAuthorization, defaults: defaults,
            ownerCurrent: referenceHistoryOwnerWitness(ownerCurrent))
    }
    private func referenceHistoryOwnerWitness(_ current: @escaping @MainActor () -> Bool) -> @MainActor () -> Bool {
        { [weak self] in
            guard let self, !self.isTerminated,
                  self.referencePlaybackContext?.owns(ownerID: self.referencePlaybackOwnerID) == true else { return false }
            return current()
        }
    }
    /// The context was already transferred by the shared native owner. Move
    /// this single adjunct with it; do not mint a second history lease/writer.
    func takeReferenceHistoryBinding(from previous: PlayerStateViewModel,
                                     coordinator: SharedReferenceHistoryCoordinator,
                                     ownerCurrent: @escaping @MainActor () -> Bool) -> Bool {
        guard previous !== self, let context = referencePlaybackContext,
              previous.referencePlaybackContext === context, context.owns(ownerID: referencePlaybackOwnerID),
              let binding = previous.referenceHistoryBinding, binding.coordinator === coordinator,
              referenceHistoryBinding == nil else { return false }
        previous.referenceHistoryBinding = nil
        binding.rebindOwner(referenceHistoryOwnerWitness(ownerCurrent))
        referenceHistoryBinding = binding
        return true
    }
    /// The actual engine submission boundary, never an earlier UI claim.
    func validatedReferenceHistoryResumeTime(_ proposed: Double) -> Double {
        guard let binding = referenceHistoryBinding else { return proposed }
        let validated = binding.validateInitial(proposed)
        if validated != proposed { clearRejectedReferenceResume(proposed: proposed, validated: validated) }
        return validated
    }
    /// Synchronizes a delayed reference history resume target committed at `loadMedia`
    /// submission so `PlayerStateViewModel` reflects the exact native `start=` target
    /// without scheduling a duplicate post-ready deferred seek.
    func syncCommittedReferenceResumeTime(_ committed: Double) {
        guard committed.isFinite, committed >= 0 else { return }
        if committed != resumeTime {
            resumeTime = committed
            referenceSourceOverride = streamSource.withResumeTime(committed, preservingInitialDiagnostic: true)
        }
        if pendingStartupResume != nil, committed <= 0.25 { pendingStartupResume = nil }
        didApplyResumeTime = true
    }
    func takeReferenceNativeInitialAuthorization() -> (@Sendable () -> Bool)? {
        referenceHistoryBinding?.takeNativeInitialAuthorization()
    }
    func rejectReferenceNativeInitialTarget(_ target: Double) {
        guard referenceHistoryBinding != nil, resumeTime == target else { return }
        clearRejectedReferenceResume(proposed: target, validated: 0)
    }
    private func clearRejectedReferenceResume(proposed: Double, validated: Double) {
        resumeTime = validated
        referenceSourceOverride = streamSource.withResumeTime(validated, preservingInitialDiagnostic: true)
        if pendingStartupResume?.time == proposed { pendingStartupResume = nil }
        if validated <= 0.25 { didApplyResumeTime = true }
    }
    func referenceHistoryAncillaryProgressAllowed(bvid: String, cid: Int?) -> Bool {
        guard let binding = referenceHistoryBinding else { return referencePlaybackContext == nil }
        return binding.isCurrent && bvid == binding.movie.bvid && (cid == nil || cid == binding.cid)
    }
    @discardableResult func saveReferenceHistoryProgress(_ time: Double, duration: Double?,
                                                         bvid: String? = nil, cid: Int? = nil,closing:Bool=false) -> Bool {
        // The shared reference route can never fall through to the old writer
        // even if its history binding was not yet configured.
        guard let binding = referenceHistoryBinding else { return referencePlaybackContext != nil }
        guard bvid == nil || bvid == binding.movie.bvid, cid == nil || cid == binding.cid else { return true }
        if hasPresentedPlayback { binding.recordPresented() }
        binding.saveProgress(time,duration:duration,closing:closing)
        return true
    }
    private func invalidateReferenceHistoryResume() {
        if referenceHistoryBinding?.retirePendingResume() == true {
            clearRejectedReferenceResume(proposed: resumeTime, validated: 0)
        }
    }
    private func applyReferenceLateHistoryIfNeeded(snapshot: PlayerPlaybackSnapshot) -> Bool {
        guard let binding = referenceHistoryBinding, let pos = snapshot.currentTime, pos.isFinite,
              let duration = snapshot.duration ?? self.duration, duration.isFinite else { return false }
        if hasPresentedPlayback { binding.recordPresented() }
        guard let mpv = engine as? MPVPlayerRenderingEngine,
              let seek = binding.takeLate(ready: hasPresentedPlayback && engine.hasMedia,
                editingSeek: isUserSeeking, paused: !wantsAutoplay || !snapshot.isPlaying,
                position: pos, duration: duration) else { return false }
        // Queued authorization can still be revoked. Native observations,
        // not an optimistic UI assignment, own the actual resumed time.
        return mpv.applyReferenceLateHistorySeek(seek, diagnosticsOwnerID: binding.diagnosticsOwnerID) != nil
    }
    private let startupResumePolicy: PlayerStartupResumePolicy
    @ObservationIgnored private var engine: PlayerRenderingEngine
    @ObservationIgnored private var engineCallbackGeneration = 0
    @ObservationIgnored private var currentVideoGravity: AVLayerVideoGravity = .resizeAspect
    @ObservationIgnored private weak var surfaceView: VideoSurfaceContainerView?
    @ObservationIgnored private var surfaceAttachmentGeneration = 0
    @ObservationIgnored private weak var nativePlaybackController: AVPlayerViewController?
    @ObservationIgnored private var prefersNativePlaybackControls = true
    @ObservationIgnored private var timeObserver: Timer?
    @ObservationIgnored private var didApplyResumeTime = false
    @ObservationIgnored private var mediaPreparationTask: Task<Void, Never>?
    @ObservationIgnored private var isEnteringMediaPreparation = false
    @ObservationIgnored private var mediaPreparationGeneration = 0 {
        didSet { playbackClock.seekUndo.reset() }
    }
    var seekUndoScope: PlayerSeekUndoScope? {
        guard !isTerminated, engine.hasMedia, hasPresentedPlayback, canSeek else { return nil }
        return .mobile(generation: mediaPreparationGeneration, network: NetworkPathSnapshot.shared.networkGeneration)
    }
    @ObservationIgnored private var startupMediaWarmupTask: Task<Void, Never>?
    @ObservationIgnored private var scrubSeekTask: Task<Void, Never>?
    @ObservationIgnored private var scrubSeekGeneration = 0
    @ObservationIgnored private var pendingLivePreview: (progress: Double, duration: TimeInterval)?
    @ObservationIgnored private var liveScrubPreviewTask: Task<Void, Never>?
    @ObservationIgnored private var liveScrubPreviewGeneration = 0
    @ObservationIgnored private var lastLiveScrubDispatchedAt: CFTimeInterval = 0
    @ObservationIgnored private var userScrubOriginTime: TimeInterval?
    @ObservationIgnored private var didDispatchLiveScrubPreview = false
    @ObservationIgnored private var deferredStartupResumeTask: Task<Void, Never>?
    @ObservationIgnored private var startupResumeRetryTask: Task<Void, Never>?
    @ObservationIgnored private var startupResumeRetryGeneration = 0
    @ObservationIgnored private var resumeRecoveryWatchdogTask: Task<Void, Never>?
    @ObservationIgnored private var manualResumeFrameObservationTask: Task<Void, Never>?
    @ObservationIgnored private var recoveryTestRunnerStorage: PlaybackRecoveryTestRunner?
    @ObservationIgnored private var manualResumeRecoveryTiming: ManualResumeRecoveryTiming? {
        didSet {
            if manualResumeRecoveryTiming?.playRequestedAt == nil {
                manualResumeFrameObservationTask?.cancel()
                manualResumeFrameObservationTask = nil
            }
        }
    }
    static let presentedPlaybackStallPlayingGraceSeconds: TimeInterval = 0.8
    @ObservationIgnored private var presentedPlaybackNotPlayingSince: CFTimeInterval?
    #if DEBUG
        var debugPresentedPlaybackStallClockOverride: (() -> CFTimeInterval)?
        var debugHasPausedAppBackgroundSurfaceRecoveryWatchdog: Bool { appBackgroundResumeRecoveryTask != nil }
        func debugRefreshPlaybackState() { refreshPlaybackState() }
        func debugHandleAudioMediaServicesResetForTests() { handleAudioMediaServicesReset() }
        func debugTriggerRebuildMediaAfterPlaybackInterruption(allowsDetachedSurface: Bool = false) {
            rebuildMediaAfterPlaybackInterruption(allowsDetachedSurface: allowsDetachedSurface)
        }
    #endif
    private func currentMonotonicTimeForStallGrace() -> CFTimeInterval {
        #if DEBUG
            if let override = debugPresentedPlaybackStallClockOverride { return override() }
        #endif
        return CACurrentMediaTime()
    }
    @ObservationIgnored private var deferredBufferingIndicatorTask: Task<Void, Never>?
    @ObservationIgnored private var playbackRecoveryWatchdogTask: Task<Void, Never>?
    @ObservationIgnored private var preFileLoadWaitStartedAt: CFTimeInterval?
    @ObservationIgnored private var externalAudioWaitStartedAt: CFTimeInterval?
    @ObservationIgnored private var pausedForCacheDeferralStartedAt: CFTimeInterval?
    @ObservationIgnored private var lastDeferredWatchdogLogReason: String?
    @ObservationIgnored private var didRearmAfterGateExit = false
    @ObservationIgnored private var failedAttemptFenceActive = false
    @ObservationIgnored private var appBackgroundResumeRecoveryTask: Task<Void, Never>?
    @ObservationIgnored private var appBackgroundResumeRecoveryGeneration = 0
    @ObservationIgnored private var seekRecoveryWatchdogTask: Task<Void, Never>?
    @ObservationIgnored private var surfaceReadinessResetTask: Task<Void, Never>?
    @ObservationIgnored private var shouldResumePlaybackAfterAppBackground = false
    @ObservationIgnored private var needsPlaybackActivationWhenAppBecomesActive = false
    @ObservationIgnored private var isPlaybackStoppedForAppBackground = false
    @ObservationIgnored private var didPrepareStoppedAppBackgroundPlayback = false
    @ObservationIgnored private var appBackgroundPlaybackRestoreTime: TimeInterval?
    private struct RetainedPausedNativeBackground {
        let engineID: ObjectIdentifier
        let mediaGeneration: Int
        let pauseGeneration: Int
        let seekGeneration: UInt64
        let restoreTime: TimeInterval
        let backgroundedAt: CFTimeInterval = CACurrentMediaTime()
        var surfaceRestored = false
    }
    // The stream source is immutable for this view model. Engine/media generations
    // additionally fence re-preparation and native/AV handoffs within this owner.
    @ObservationIgnored private var retainedPausedNativeForBackground: RetainedPausedNativeBackground?
    @ObservationIgnored private var appBackgroundSurfaceRecoveryBaselineTime: TimeInterval?
    @ObservationIgnored private var appBackgroundSurfaceRecoveryLastRenderedTime: TimeInterval?
    @ObservationIgnored private var appBackgroundSurfaceRecoveryStableSampleCount = 0
    @ObservationIgnored private var shouldResumePlaybackAfterUserScrub = false
    private struct CommittedSeekRevealAudioPermit {
        let scrubGeneration: Int
        let seekIntentGeneration: UInt64
        let pauseGeneration: Int
        let engineGeneration: Int
        let externalAudioEpoch: UInt64
    }
    @ObservationIgnored private var committedSeekRevealAudioPermit: CommittedSeekRevealAudioPermit?
    // Captured before the first temporary scrub pause, not after its async seek.
    @ObservationIgnored private var scrubExternalAudioEpoch: UInt64?
    @ObservationIgnored private var surfaceReadinessConfirmationTask: Task<Void, Never>?
    @ObservationIgnored private var surfaceLayoutStabilizationTask: Task<Void, Never>?
    @ObservationIgnored private var surfaceMigrationTask: Task<Void, Never>?
    @ObservationIgnored private var isSurfaceMigrating = false
    @ObservationIgnored private var isNativePictureInPictureActive = false
    private(set) var isNativeFullScreenPresented = false {
        didSet { if isNativeFullScreenPresented != oldValue { isNativeFullScreenPresentedSubject.send(isNativeFullScreenPresented) } }
    }
    private(set) var engineBindingRevision = 0 {
        didSet { if engineBindingRevision != oldValue { engineBindingRevisionSubject.send(engineBindingRevision) } }
    }
    @ObservationIgnored private var allowsAutomaticPictureInPictureFromInline = true
    @ObservationIgnored private var shouldPausePlaybackAfterPictureInPictureStops = false
    @ObservationIgnored private var pictureInPictureStartRetryTask: Task<Void, Never>?
    @ObservationIgnored private var pictureInPictureInlineRecoveryTask: Task<Void, Never>?
    @ObservationIgnored private var pictureInPictureStartRetryGeneration = 0
    @ObservationIgnored private var pictureInPicturePossibleObservation: NSKeyValueObservation?
    @ObservationIgnored private var pictureInPictureMiniPlayerStartTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var pictureInPictureMiniPlayerFailureHandler: (@MainActor () -> Void)?
    @ObservationIgnored private var isTrackingMiniPlayerPictureInPictureStart = false
    @ObservationIgnored private var didReceiveMiniPlayerPictureInPictureWillStart = false
    @ObservationIgnored private var miniPlayerPictureInPictureIssueCount = 0
    @ObservationIgnored private var audioSessionCancellables = Set<AnyCancellable>()
    @ObservationIgnored private var appLifecycleCancellables = Set<AnyCancellable>()
    @ObservationIgnored private var isAppInBackgroundForNowPlaying = false
    @ObservationIgnored private var hasPublishedNowPlayingInCurrentBackgroundSession = false
    @ObservationIgnored private var airPlayRouteCancellable: AnyCancellable?
    @ObservationIgnored private var airPlayDirectSwitchTask: Task<String?, Never>?
    @ObservationIgnored private var airPlayDirectStreamURL: URL?
    @ObservationIgnored private var referenceAirPlaySwitchID:UUID?
    @ObservationIgnored private var referenceAirPlayRecoveryRevision:UInt64?
    @ObservationIgnored private var referenceAirPlayRecoveryContext:ObjectIdentifier?

    @ObservationIgnored private var audioInterruptionState = VideoListenAudioInterruptionState()
    @ObservationIgnored private var audioInterruptionIntent = PlaybackInterruptionIntent<String>()
    private var audioInterruptionItemKey: String {
        metricsID.isEmpty ? "\(title)|\(mediaPreparationGeneration)" : "\(metricsID)|\(mediaPreparationGeneration)"
    }
    @ObservationIgnored private var sponsorBlockSkipReportTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var sponsorBlockNoticeDismissTask: Task<Void, Never>?
    @ObservationIgnored private var pictureInPictureController: AVPictureInPictureController?
    @ObservationIgnored private var configuredPictureInPictureLayerID: ObjectIdentifier?
    @ObservationIgnored private var didConfigurePictureInPicture = false
    @ObservationIgnored private var isCustomPictureInPictureStarting = false
    @ObservationIgnored private var isSwappedToAVPlayerForMPVBackgroundPiP = false
    @ObservationIgnored private var needsRestoreMPVOnForeground = false
    @ObservationIgnored private var didFailStandbyPiPHandoff = false
    @ObservationIgnored private var standbyPiPPendingResumeTime: TimeInterval?
    @ObservationIgnored private var standbyPiPAnchor: MPVStandbyPictureInPictureAnchor?
    @ObservationIgnored private var standbyPiPArmTask: Task<Void, Never>?
    @ObservationIgnored private var standbyPiPHandoffTask: Task<Void, Never>?
    @ObservationIgnored private var standbyPiPReturnToMPVTask: Task<Void, Never>?
    @ObservationIgnored private var standbyPiPBackgroundGraceTask: Task<Void, Never>?
    @ObservationIgnored private var standbyPiPBackgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private(set) var isHybridMiniPlayerHandoffTarget = false
    @ObservationIgnored private var lastBackgroundPlaybackNowPlayingSyncAt: CFTimeInterval = 0
    @ObservationIgnored private var sponsorBlockSegments: [SponsorBlockSegment] = []
    @ObservationIgnored private var sponsorBlockSearchIndex = 0
    @ObservationIgnored private var skippedSponsorBlockIDs = Set<String>()
    @ObservationIgnored private var sponsorBlockReportedIDs = Set<String>()
    @ObservationIgnored private var ignoredStartupPlaybackTimeOutliers = 0
    @ObservationIgnored private var didRecordFirstFrameEvent = false
    @ObservationIgnored private var pendingEngineFirstFrameTime: TimeInterval?
    @ObservationIgnored private var forcedPlaybackTimeGuard: ForcedPlaybackTimeGuard?
    @ObservationIgnored private var pendingStartupResume: PendingStartupResume?
    @ObservationIgnored private var pendingResumeRecoveryMetric: PendingStartupResumeRecoveryMetric?
    @ObservationIgnored private var pendingSeekRecoveryMetric: PendingSeekRecoveryMetric?
    @ObservationIgnored private var pendingPausedSeekRecoveryMetric: PendingSeekRecoveryMetric?
    @ObservationIgnored private var lastSeekBufferReadyMetricID: UUID?
    @ObservationIgnored private var activeUserScrubSource: PlayerScrubInteractionSource?
    @ObservationIgnored private var activeUserScrubStartedAt: CFTimeInterval?
    @ObservationIgnored private var pendingUserSeekRevealTargetTime: TimeInterval?
    @ObservationIgnored private var pendingUserSeekRevealSettling = UserSeekRevealSettling()
    @ObservationIgnored private var pendingUserSeekRevealStartedAt: CFTimeInterval?
    @ObservationIgnored private var userSeekRevealDeadlineTask: Task<Void, Never>?
    @ObservationIgnored private var pendingUserSeekRevealDeadline: UserSeekRevealDeadline?
    #if DEBUG
        @ObservationIgnored private var debugSeekRevealState = RecoveryRevealDiagnosticState()
        @ObservationIgnored private var debugSeekRevealFields: [String: String] = [:]
        @ObservationIgnored private var debugSeekRevealTiming = RecoveryRevealTiming()
        @ObservationIgnored var debugPlaybackRecoveryWatchdogDelayOverride: UInt64?
        @ObservationIgnored var debugApplicationStateOverride: UIApplication.State?
        var debugHasPendingUserSeekRevealDeadline: Bool { userSeekRevealDeadlineTask != nil }
        func debugSuspendPeriodicPlaybackRefresh() {
            timeObserver?.invalidate()
            timeObserver = nil
        }
        func debugCancelSurfaceLayoutStabilization() {
            surfaceLayoutStabilizationTask?.cancel()
            surfaceLayoutStabilizationTask = nil
        }
    #endif
    @ObservationIgnored private var baselinePlaybackRate: BiliPlaybackRate = .x10
    @ObservationIgnored private var navigationAudioSuspension: NavigationAudioSuspension?
    @ObservationIgnored private(set) var isSuppressingAudioForStartupFirstFrame = false
    @ObservationIgnored private weak var seamlessPlaybackHandoffSource: PlayerStateViewModel?
    @ObservationIgnored private(set) var isStandbyPrewarm = false
    @ObservationIgnored private var referenceStandbyReceipt:SharedSpeculativePlaybackPlanReceipt?
    @ObservationIgnored private var referenceStandbyOwnerCurrent:(@MainActor @Sendable ()->Bool)?
    @ObservationIgnored private var referenceStandbySecurityOwner:(@Sendable()->Bool)?
    @ObservationIgnored private weak var referenceStandbyCatalog:DesktopCatalog?
    @ObservationIgnored private var referenceStandbyBound=false
    /// Actual shared READY receipt only. No foreground owner or audio focus
    /// is acquired in speculation; keep legacy planner entirely out.
    @discardableResult func prepareForReferenceStandbyPrewarm(receipt:SharedSpeculativePlaybackPlanReceipt,
        ownerCurrent:@escaping @MainActor @Sendable ()->Bool,securityOwner:@escaping @Sendable()->Bool,
        catalog:DesktopCatalog?=nil)->Bool {
        guard !isTerminated,referencePlaybackContext==nil,referenceStandbyReceipt==nil,
              engine is AVPlayerHLSBridgeEngine,!engine.hasMedia,mediaPreparationTask==nil,ownerCurrent(),securityOwner(),
              let source=ReferencePlaybackContext.speculativeAVSource(plan:receipt.plan,base:streamSource),
              ReferencePlaybackContext.matchesSpeculativeAVSource(source,streamSource),
              PlayURLMediaExpiration.isReusable(expirationDate:receipt.expiresAt),
              !SharedReferenceDASHPreparation.isSingleProgressive(receipt.plan) || catalog != nil else{return false}
        referenceStandbyReceipt=receipt;referenceStandbyOwnerCurrent=ownerCurrent;referenceStandbySecurityOwner=securityOwner
        referenceStandbyCatalog=catalog
        referenceSourceOverride=source
        prepareForStandbyPrewarm()
        return isStandbyPrewarm && !didFailStandbyPrewarm
    }
    /// Must precede actual READY claim. Hold only a completed, ready, paused
    /// and idle native bridge; no speculative HTTP initially crosses claim.
    @discardableResult func reserveReferenceStandbyForConfirmedTransfer()->Bool {
        guard !isTerminated,isStandbyPrewarm,isStandbyReady,!isStandbyPrewarmFailed,
              mediaPreparationTask==nil,referenceStandbyReceipt != nil,!referenceStandbyBound,
              let av=engine as? AVPlayerHLSBridgeEngine else{return false}
        return av.reserveReferenceStandbyForConfirmedTransfer()
    }
    /// FE calls only after real confirmed Catalog claim matches exact ready
    /// producer/order and binds this newly active ReferencePlaybackContext.
    @discardableResult func bindReferenceStandbyNativeItem(context:ReferencePlaybackContext,
        receipt:SharedSpeculativePlaybackPlanReceipt,expectedSource:PlayerStreamSource,ownerID:UUID)->Bool {
        guard !isTerminated,isStandbyPrewarm,isStandbyReady,!isStandbyPrewarmFailed,mediaPreparationTask==nil,
              !referenceStandbyBound,let stored=referenceStandbyReceipt,stored.matchesExactSpeculativeReceipt(receipt),
              ownerID==referencePlaybackOwnerID,context.owns(ownerID:ownerID),referencePlaybackContext==nil,
              context.receipt.initialHistorySourceCommitted,context.receipt.initialResumeTarget==0,
              context.receipt.catalogIfCurrent?.matchesForegroundSpeculativeReceipt(receipt,plan:context.currentPlan,
                trace:context.receipt.trace,ownerID:context.receipt.id)==true,
              let av=engine as? AVPlayerHLSBridgeEngine,
              ReferencePlaybackContext.matchesSpeculativeAVSource(streamSource,expectedSource) else{return false}
        referencePlaybackContext=context
        guard av.bindReferenceStandbyNativeItem(context:context,receipt:receipt,expectedSource:expectedSource,ownerID:ownerID)
        else{referencePlaybackContext=nil;return false}
        referenceStandbyBound=true
        referenceStandbyOwnerCurrent=nil;referenceStandbySecurityOwner=nil;referenceStandbyCatalog=nil
        return true
    }
    /// Clear speculation only after exact native/foreground admission. No play,
    /// audio activation, NowPlaying or foreground coordinator action here;
    /// existing confirmed stable-player installation owns those.
    @discardableResult func promoteReferenceStandby(shouldAutoplay:Bool,playbackRate:BiliPlaybackRate)->Bool {
        guard !isTerminated,isStandbyPrewarm,referenceStandbyReceipt != nil,referenceStandbyBound,
              let context=referencePlaybackContext,context.owns(ownerID:referencePlaybackOwnerID),
              let av=engine as? AVPlayerHLSBridgeEngine,av.currentReferenceNativeItem != nil else{return false}
        referenceStandbyReceipt=nil;referenceStandbyOwnerCurrent=nil;referenceStandbySecurityOwner=nil;referenceStandbyCatalog=nil;referenceStandbyBound=false
        isStandbyPrewarm=false;isStandbyReady=false;pendingEngineFirstFrameTime=nil
        engine.setStandbyPrewarmMode(false);engine.setTemporaryAudioSuppressed(true)
        setPlaybackRate(playbackRate);setPlaybackIntent(shouldAutoplay)
        isPreparing=false
        return true
    }

    @ObservationIgnored private(set) var isStandbyReady = false
    @ObservationIgnored private(set) var didFailStandbyPrewarm = false
    @ObservationIgnored private var lastUsablePlaybackSnapshotImage: UIImage?
    @ObservationIgnored private var currentSurfaceRevealHoldUntilNanoseconds: UInt64 = 0
    @ObservationIgnored private var sponsorBlockEnabled = false
    @ObservationIgnored private var onSponsorBlockSegmentSkipped: (@Sendable (SponsorBlockSkipEvent) async -> Void)?
    @ObservationIgnored private(set) var isTerminated = false
    @ObservationIgnored private var isStopping = false
    @ObservationIgnored private var isNetworkOfflineForPlayback = NetworkPathSnapshot.shared.networkUnavailable == true
    @ObservationIgnored private var deferredOfflineRecoveryReason: PlaybackRecoveryWatchdogReason?
    @ObservationIgnored private var lastBufferingPressureNotificationCount = 0
    @ObservationIgnored private var startupStallTask: Task<Void, Never>?
    @ObservationIgnored private var startupStallTaskGeneration: UInt64 = 0
    @ObservationIgnored private var startupStallPressureTask: Task<Void, Never>?
    @ObservationIgnored private var startupStallPressureTaskGeneration: UInt64 = 0
    @ObservationIgnored private var startupStallPressureRemainingNanoseconds: UInt64?
    @ObservationIgnored private var startupStallPressureStartedAt: CFTimeInterval?
    @ObservationIgnored private var didTriggerStartupStallPressure = false
    @ObservationIgnored private var lastPeriodicEngineDiagnosticsSyncTime: CFTimeInterval = 0
    @ObservationIgnored private var playbackStateRefreshInterval: TimeInterval = 1.0
    private let sponsorBlockPrerollTolerance: TimeInterval = 0.35
    private let sponsorBlockTailTolerance: TimeInterval = 0.12
    private let forcedPlaybackTimeGuardDuration: TimeInterval = 3.5
    private let forcedPlaybackTimeGuardTolerance: TimeInterval = 2.0
    private let forcedPlaybackTimeRollbackTolerance: TimeInterval = 0.08
    private let forcedPlaybackTimeSettleAdvance: TimeInterval = 0.16
    private let forcedPlaybackTimeForwardJumpTolerance: TimeInterval = 2.0
    private let startupResumeVerificationToleranceBefore: TimeInterval = 1.2
    private let maximumPlaybackRecoveryAttempts = 2
    private let deferredBufferingIndicatorDelayNanoseconds: UInt64 = 750_000_000
    private let appBackgroundResumeRecoveryDelayNanoseconds: UInt64 = 900_000_000
    private let appBackgroundVideoOutputRecoveryGraceDelayNanoseconds: UInt64 = 1_200_000_000
    private let appBackgroundPlayerItemRecoveryGraceDelayNanoseconds: UInt64 = 1_500_000_000
    private let stoppedAppBackgroundRefreshDelayNanoseconds: UInt64 = 650_000_000
    private let stoppedAppBackgroundPlayerItemDelayNanoseconds: UInt64 = 850_000_000
    private let stoppedAppBackgroundMediaRebuildDelayNanoseconds: UInt64 = 1_200_000_000
    private let seekCoalescingDelayNanoseconds: UInt64 = 45_000_000
    private let resumeRecoveryWatchdogDelayNanoseconds: UInt64 = 2_400_000_000
    private let seekRecoveryWatchdogDelayNanoseconds: UInt64 = 2_800_000_000
    private let userSeekRevealSettleDelay: CFTimeInterval = 0.02
    private let userSeekRevealMaximumWait: CFTimeInterval = 2.4
    private static let currentSurfaceReadinessConfirmationDelays: [UInt64] = [34_000_000, 90_000_000, 180_000_000]
    private static let surfaceLayoutStabilizationDelays: [UInt64] = [0, 16_000_000, 34_000_000, 84_000_000, 160_000_000,
    ]
    private static let surfaceHandoffReadinessResetDelayNanoseconds: UInt64 = 240_000_000
    private static let surfaceMigrationHoldNanoseconds: UInt64 = 700_000_000
    private static let currentSurfaceRevealSettleDelayNanoseconds: UInt64 = 380_000_000
    init(videoURL: URL?, audioURL: URL?, videoStream: DASHStream? = nil, audioStream: DASHStream? = nil,
        advertisedAudio: [DASHStream] = [],
        alternateVideoRenditions: [PlayerVideoRenditionSource] = [], title: String, authorName: String? = nil,
        referer: String, durationHint: TimeInterval? = nil, isLiveStream: Bool = false, isLiveHLS: Bool = false,
        liveHLSFormat: String? = nil, resumeTime: TimeInterval = 0,
        startupResumePolicy: PlayerStartupResumePolicy = .deferred, dynamicRange: BiliVideoDynamicRange = .sdr,
        cdnPreference: PlaybackCDNPreference = .automatic, requestedCDNPreference: PlaybackCDNPreference? = nil, metricsID: String? = nil,
        httpHeaders: [String: String]? = nil, artworkURL: URL? = nil,
        playbackContentMode: PlayerPlaybackContentMode = .video, liveFallbackURLs: [URL] = [],
        liveWarmStartup: LiveHLSWarmStartupPayload? = nil, engine: PlayerRenderingEngine? = nil,
        startupTapIntent: StartupTapIntent? = nil, resumeMeasurement: StartupResumeMeasurement? = nil,
        prefersBackupAudioURL: Bool = PlaybackAudioURLPolicy.defaultValue,
        liveDiagnosticProtocol: String? = nil, liveDiagnosticQuality: Int? = nil) {
        let resolvedMetricsID = metricsID?.isEmpty == false ? metricsID! : UUID().uuidString
        self.title = title
        self.authorName = authorName
        self.artworkURL = artworkURL
        self.metricsID = resolvedMetricsID
        self.originalStreamSource = PlayerStreamSource(
            metricsID: resolvedMetricsID, videoURL: videoURL, audioURL: audioURL, videoStream: videoStream,
            audioStream: audioStream, alternateVideoRenditions: alternateVideoRenditions, referer: referer,
            httpHeaders: httpHeaders ?? BiliHLSManifestBuilder.httpHeaders(referer: referer), title: title,
            durationHint: durationHint, isLiveStream: isLiveStream, isLiveHLS: isLiveHLS, liveHLSFormat: liveHLSFormat,
            resumeTime: resumeTime, dynamicRange: dynamicRange, cdnPreference: cdnPreference, requestedCDNPreference: requestedCDNPreference,
            playbackContentMode: playbackContentMode, advertisedAudio: advertisedAudio,
            liveFallbackURLs: liveFallbackURLs, liveWarmStartup: liveWarmStartup, startupTapIntent: startupTapIntent, resumeMeasurement: resumeMeasurement,
            prefersBackupAudioURL: prefersBackupAudioURL,
            liveDiagnosticProtocol: liveDiagnosticProtocol, liveDiagnosticQuality: liveDiagnosticQuality)
        self.durationHint = durationHint
        self.duration = durationHint
        self.playbackClock.update(time: 0, duration: durationHint, force: true)
        self.resumeTime = resumeTime
        self.startupResumePolicy = startupResumePolicy
        self.engine = engine ?? DefaultPlayerRenderingEngine.make(
            isLiveStream: isLiveStream,
            playbackContentMode: playbackContentMode,
            prefersAirPlay: DLNACastSessionManager.shared.isAirPlayRouteActive && playbackContentMode == .video)
        self.isAppInBackgroundForNowPlaying = UIApplication.shared.applicationState == .background
        super.init()
        durationSubject.send(durationHint)
        bindEngine(self.engine, restoreVolumeState: false)
        configureAudioSessionNotificationsIfNeeded()
        configureAppLifecycleNowPlayingNotifications()
        configureAirPlayRouteObservation()
        PlayerMetricsLog.logger.info(
            "created id=\(self.metricsID, privacy: .public) title=\(PlayerMetricsLog.shortTitle(title), privacy: .public) hasAudio=\((audioURL != nil), privacy: .public) resume=\(resumeTime, privacy: .public)"
        )
        PlayerMetricsLog.record(.playerCreated, metricsID: self.metricsID, title: title)
        ActivePlaybackCoordinator.shared.register(self)
        rescheduleTimeObserverIfNeeded(force: true)
    }
    isolated deinit {
        isTerminated = true
        ActivePlaybackCoordinator.shared.refreshDisplayWake()
        let nowPlayingPlayerID = ObjectIdentifier(self)
        Task { @MainActor in PlayerRemoteControlSession.shared.clearIfCurrentPlayerID(nowPlayingPlayerID) }
        engineCallbackGeneration &+= 1
        cancelReferenceNativeRecovery()
        cancelPreparationAndStartupTasks()
        scrubSeekTask?.cancel()
        scrubSeekTask = nil
        cancelLiveScrubPreview()
        cancelDeferredBufferingIndicator()
        cancelStartupResumeRetryTask()
        resumeRecoveryWatchdogTask?.cancel()
        resumeRecoveryWatchdogTask = nil
        manualResumeFrameObservationTask?.cancel()
        manualResumeFrameObservationTask = nil
        playbackRecoveryWatchdogTask?.cancel()
        playbackRecoveryWatchdogTask = nil
        cancelAppBackgroundResumeRecovery()
        seekRecoveryWatchdogTask?.cancel()
        seekRecoveryWatchdogTask = nil
        userSeekRevealDeadlineTask?.cancel()
        userSeekRevealDeadlineTask = nil
        surfaceReadinessResetTask?.cancel()
        surfaceReadinessResetTask = nil
        surfaceReadinessConfirmationTask?.cancel()
        surfaceReadinessConfirmationTask = nil
        surfaceLayoutStabilizationTask?.cancel()
        surfaceLayoutStabilizationTask = nil
        surfaceMigrationTask?.cancel()
        surfaceMigrationTask = nil
        cancelPictureInPictureStartRetryTask()
        pictureInPictureInlineRecoveryTask?.cancel()
        pictureInPictureInlineRecoveryTask = nil
        standbyPiPArmTask?.cancel()
        standbyPiPArmTask = nil
        standbyPiPHandoffTask?.cancel()
        standbyPiPHandoffTask = nil
        standbyPiPReturnToMPVTask?.cancel()
        standbyPiPReturnToMPVTask = nil
        standbyPiPBackgroundGraceTask?.cancel()
        standbyPiPBackgroundGraceTask = nil
        endStandbyPiPBackgroundTask()
        standbyPiPAnchor?.tearDown()
        standbyPiPAnchor = nil
        audioSessionCancellables.removeAll()
        appLifecycleCancellables.removeAll()
        airPlayRouteCancellable = nil
        airPlayDirectSwitchTask?.cancel()
        airPlayDirectSwitchTask = nil
        resolveAirPlayDirectStream = nil
        sponsorBlockSkipReportTasks.values.forEach { $0.cancel() }
        sponsorBlockSkipReportTasks.removeAll()
        sponsorBlockNoticeDismissTask?.cancel()
        sponsorBlockNoticeDismissTask = nil
        onPlaybackFailure = nil
        onPlaybackFailureWithReason = nil
        onExplicitRetryRequested = nil
        onExplicitReferenceReconnectReopen=nil;referenceReconnectReopenTarget=nil
        onAcceptedLocalAudioSeekRetired = nil
        onFirstFramePresented = nil
        onPlaybackEnded = nil
        onNextTrackRequested = nil
        onPreviousTrackRequested = nil
        onPictureInPictureDidStart = nil
        onPictureInPictureDidStop = nil
        onPictureInPictureFailedToStart = nil
        timeObserver?.invalidate()
        let engine = engine
        Task { @MainActor in
            Self.detachAndStopEngine(engine)
        }
    }
    private static func detachAndStopEngine(_ engine: any PlayerRenderingEngine) {
        engine.onPlaybackStateChange = nil
        engine.onPlaybackIntentChange = nil
        engine.onLoadingProgressChange = nil
        engine.onFirstFrame = nil
        engine.onExternalPlaybackActiveChange = nil
        (engine as? MPVPlayerRenderingEngine)?.onAcceptedLocalAudioSeekRetired = nil
        engine.stop()
        engine.setViewModel(nil)
    }
    private func cancelPreparationAndStartupTasks() {
        mediaPreparationTask?.cancel()
        mediaPreparationTask = nil
        startupMediaWarmupTask?.cancel()
        startupMediaWarmupTask = nil
        deferredStartupResumeTask?.cancel()
        deferredStartupResumeTask = nil
        cancelDeferredStandbyPictureInPictureArming()
    }
    private func cancelActivePlaybackTracking() {
        cancelDeferredBufferingIndicator()
        cancelStartupResumeRecoveryTracking()
        cancelSeekRecoveryTracking()
        playbackRecoveryWatchdogTask?.cancel()
        playbackRecoveryWatchdogTask = nil
    }
    private func configureAudioSessionNotificationsIfNeeded() {
        guard playbackContentMode == .audioOnly else { return }
        func observe(_ name: Notification.Name, _ action: @escaping (PlayerStateViewModel, Notification) -> Void) {
            NotificationCenter.default.publisher(for: name).receive(on: RunLoop.main)
                .sink { [weak self] notification in if let self { action(self, notification) } }
                .store(in: &audioSessionCancellables)
        }
        observe(AVAudioSession.interruptionNotification) { $0.handleAudioSessionInterruption($1) }
        if #available(iOS 27, *) {
            observe(AVAudioSession.didBecomeInactiveNotification) { player, notification in
                let signal = PlaybackAudioSessionEventDecoder.decodeDidBecomeInactive(userInfo: notification.userInfo)
                player.handleModernAudioSessionSignal(signal)
            }
            observe(AVAudioSession.resumptionRecommendationNotification) { player, notification in
                let signal = PlaybackAudioSessionEventDecoder.decodeResumptionRecommendation(
                    userInfo: notification.userInfo)
                player.handleModernAudioSessionSignal(signal)
            }
        }
        observe(AVAudioSession.routeChangeNotification) { $0.handleAudioRouteChange($1) }
        observe(AVAudioSession.mediaServicesWereResetNotification) { player, _ in
            player.handleAudioMediaServicesReset()
        }
    }
    private func configureAppLifecycleNowPlayingNotifications() {
        func observe(_ name: Notification.Name, _ action: @escaping @MainActor (PlayerStateViewModel) -> Void) {
            NotificationCenter.default.publisher(for: name).receive(on: RunLoop.main)
                .sink { [weak self] _ in
                    guard let self else { return }
                    action(self)
                }
                .store(in: &appLifecycleCancellables)
        }
        observe(UIApplication.willResignActiveNotification) {
            if $0.standbyPiPArmTask != nil { $0.syncStandbyPictureInPictureAnchorIfNeeded() }
        }
        observe(UIApplication.didEnterBackgroundNotification) {
            if $0.standbyPiPArmTask != nil { $0.syncStandbyPictureInPictureAnchorIfNeeded() }
            $0.setAppInBackgroundForNowPlaying(true)
        }
        observe(UIApplication.willEnterForegroundNotification) { $0.setAppInBackgroundForNowPlaying(false) }
        observe(UIApplication.didBecomeActiveNotification) { $0.handleAppDidBecomeActive() }
        observe(.biliPlaybackConnectivityDidChange) { $0.handlePlaybackConnectivityDidChange() }
    }
    func handleAppDidBecomeActive() {
        setAppInBackgroundForNowPlaying(false)
        guard needsPlaybackActivationWhenAppBecomesActive else { return }
        needsPlaybackActivationWhenAppBecomesActive = false
        guard !isTerminated, wantsAutoplay, !isPlaying, errorMessage == nil,
              allowsPlaybackInCurrentApplicationState
        else { return }
        play()
    }
    private func handlePlaybackConnectivityDidChange() {
        guard !isTerminated, !isLocalOfflineStreamSource else { return }
        let isOffline = NetworkPathSnapshot.shared.networkUnavailable == true
        let wasOffline = isNetworkOfflineForPlayback
        isNetworkOfflineForPlayback = isOffline
        if isOffline {
            if playbackRecoveryWatchdogTask != nil {
                deferredOfflineRecoveryReason = deferredOfflineRecoveryReason ?? (hasPresentedPlayback ? .stall : .firstFrame)
                playbackRecoveryWatchdogTask?.cancel()
                playbackRecoveryWatchdogTask = nil
                PlayerMetricsLog.record(
                    .playbackRecovery, metricsID: metricsID, title: title,
                    message: "stage=watchdogFrozenOffline reason=\(deferredOfflineRecoveryReason?.logTitle ?? "stall") attempt=\(recoveryAttemptCount)")
            }
            return
        }
        if referenceDeferredReconnect != nil,resumeReferenceDeferredReconnect(){return}
        guard wasOffline else { return }
        let pendingReason = deferredOfflineRecoveryReason
        deferredOfflineRecoveryReason = nil
        guard wantsAutoplay, ActivePlaybackCoordinator.shared.isActive(self) else { return }
        if engine.hasMedia, errorMessage == nil {
            if isBuffering || !hasPresentedPlayback || playbackPhase == .recovering || pendingReason != nil {
                let rearmReason = pendingReason ?? (hasPresentedPlayback ? .stall : .firstFrame)
                PlayerMetricsLog.record(
                    .playbackRecovery, metricsID: metricsID, title: title,
                    message: "stage=connectivityRestored action=rearm reason=\(rearmReason.logTitle) attempt=\(recoveryAttemptCount)")
                if surfaceView != nil || allowsPlaybackRecoveryWithDetachedSurface {
                    engine.play()
                    engine.setPlaybackRate(playbackRate.rawValue)
                    schedulePlaybackRecoveryWatchdog(reason: rearmReason)
                }
            }
        } else if !engine.hasMedia, mediaPreparationTask == nil, errorMessage == nil,
            canActivatePlayback(allowsDetachedSurface: allowsSameOwnerDetachedMPVPrepare)
        {
            prepareMediaAndPlay()
        }
    }
    func setAppInBackgroundForNowPlaying(_ isInBackground: Bool) {
        guard !isTerminated else { return }
        let didChange = isAppInBackgroundForNowPlaying != isInBackground
        isAppInBackgroundForNowPlaying = isInBackground
        if isInBackground {
            needsPlaybackActivationWhenAppBecomesActive = false
            if !hasPresentedPlayback { didSuspendDuringStartup = true }
            cancelStartupStallTimers(preservesPressureRemaining: true)
            cancelDeferredBufferingIndicator()
        } else {
            hasPublishedNowPlayingInCurrentBackgroundSession = false
            if !hasPresentedPlayback, wantsAutoplay, isBuffering, playbackPhase != .paused {
                scheduleStartupStallTimerIfNeeded()
            }
        }
        if didChange {
            rescheduleTimeObserverIfNeeded()
        }
        if didChange || !isInBackground {
            syncRemotePlaybackControls(forceNowPlayingTimeUpdate: isInBackground)
        }
    }
    private func handleModernAudioSessionSignal(_ signal: PlaybackAudioSessionSignal) {
        guard playbackContentMode == .audioOnly, !isTerminated else { return }
        let itemKey = audioInterruptionItemKey
        switch signal {
        case .systemInterruption, .appInactive, .unknownInactive:
            let hadPlaybackIntent = wantsAutoplay || isPlaying || playbackSnapshot().isPlaying
            if hadPlaybackIntent {
                audioInterruptionIntent.play(itemKey, rate: Float(playbackRate.rawValue))
                audioInterruptionIntent.interrupt(itemKey)
            }
            let shouldPause = audioInterruptionState.begin(hadPlaybackIntent: hadPlaybackIntent)
            recordAudioSessionEvent("ios27.inactive resumeIntent=\(hadPlaybackIntent)")
            if shouldPause {
                pause(retainingAppBackgroundResumeIntent: false)
            }
        case .recommendation(let shouldResume):
            let resumedRate = audioInterruptionIntent.finish(itemKey, allowed: shouldResume)
            let legacyResume = audioInterruptionState.end(systemAllowsResume: shouldResume)
            let effectiveResume = resumedRate != nil || legacyResume
            if effectiveResume { reactivateAudioSessionForListenPlayback() }
            recordAudioSessionEvent(
                "ios27.recommendation systemAllowsResume=\(shouldResume) resume=\(effectiveResume)")
            if effectiveResume { play() }
        case .outputLost:
            audioInterruptionIntent.cancel()
            audioInterruptionState.reset()
            recordAudioSessionEvent("ios27.outputLost action=pause")
            pauseForAudioRouteLoss()
        }
    }
    private func handleAudioSessionInterruption(_ notification: Notification) {
        guard playbackContentMode == .audioOnly,
            let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
            let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
        let itemKey = audioInterruptionItemKey
        switch type {
        case .began:
            let hadPlaybackIntent = wantsAutoplay || isPlaying || playbackSnapshot().isPlaying
            if hadPlaybackIntent {
                audioInterruptionIntent.play(itemKey, rate: Float(playbackRate.rawValue))
            }
            _ = audioInterruptionIntent.interrupt(itemKey)
            let shouldPause = audioInterruptionState.begin(hadPlaybackIntent: hadPlaybackIntent)
            recordAudioSessionEvent("interruption=began resumeIntent=\(hadPlaybackIntent)")
            if shouldPause { pause(retainingAppBackgroundResumeIntent: false) }
        case .ended:
            let rawOptions = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
            let systemAllowsResume = options.contains(.shouldResume)
            let resumedRate = audioInterruptionIntent.finish(itemKey, allowed: systemAllowsResume)
            let shouldResume = audioInterruptionState.end(systemAllowsResume: systemAllowsResume) || resumedRate != nil
            if shouldResume { reactivateAudioSessionForListenPlayback() }
            recordAudioSessionEvent(
                "interruption=ended systemAllowsResume=\(systemAllowsResume) resume=\(shouldResume)")
            if shouldResume { play() }
        @unknown default:
            audioInterruptionIntent.cancel()
            audioInterruptionState.reset()
        }
    }
    private func handleAudioRouteChange(_ notification: Notification) {
        guard playbackContentMode == .audioOnly,
            let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
            AVAudioSession.RouteChangeReason(rawValue: rawReason) == .oldDeviceUnavailable,
            let previousRoute = notification.userInfo?[AVAudioSessionRouteChangePreviousRouteKey]
                as? AVAudioSessionRouteDescription,
            previousRoute.outputs.contains(where: { Self.isPrivateListeningPort($0.portType) }) else { return }
        audioInterruptionIntent.cancel()
        audioInterruptionState.reset()
        recordAudioSessionEvent("route=oldDeviceUnavailable action=pause")
        pauseForAudioRouteLoss()
    }
    private func pauseForAudioRouteLoss() {
        pause(source: "audioRouteLoss")
        manualResumeRecoveryTiming = nil
        guard ActivePlaybackCoordinator.shared.isActive(self) else { return }
        if let mpvEngine = engine as? MPVPlayerRenderingEngine {
            mpvEngine.deactivateAudioSessionImmediatelyForRouteLoss()
        } else {
            PlaybackAudioSession.shared.deactivate(immediate: true) { _, _ in }
        }
    }
    private func handleAudioMediaServicesReset() {
        guard !isTerminated else { return }
        let shouldResume =
            wantsAutoplay || isPlaying || playbackSnapshot().isPlaying || audioInterruptionState.shouldResume
        let isActivePlayer = ActivePlaybackCoordinator.shared.isActive(self)
        PlayerMetricsLog.recordReleaseTerminalDiagnostic(
            event: "audioMediaServicesReset",
            metricsID: metricsID,
            message: "mode=\(playbackContentMode == .audioOnly ? "audioOnly" : "video") active=\(isActivePlayer ? 1 : 0) shouldResume=\(shouldResume ? 1 : 0) hasMedia=\(engine.hasMedia ? 1 : 0)")
        if playbackContentMode == .audioOnly {
            audioInterruptionIntent.cancel()
            audioInterruptionState.reset()
            wantsAutoplay = shouldResume
            reactivateAudioSessionForListenPlayback()
            recordAudioSessionEvent("mediaServices=reset resume=\(shouldResume)")
            rebuildMediaAfterPlaybackInterruption(allowsDetachedSurface: true)
            return
        }
        guard isActivePlayer, shouldResume, engine.hasMedia else { return }
        audioInterruptionIntent.cancel()
        audioInterruptionState.reset()
        wantsAutoplay = true
        PlayerMetricsLog.record(
            .playbackRecovery, metricsID: metricsID, title: title,
            message: "stage=mediaServicesResetRecovery mode=video resume=1")
        rebuildMediaAfterPlaybackInterruption(allowsDetachedSurface: allowsPlaybackRecoveryWithDetachedSurface)
    }
    private func reactivateAudioSessionForListenPlayback() {
        PlaybackAudioSession.shared.activate(force: true, when: { [weak self] in
                guard let self, !self.isTerminated else { return false }
                return ActivePlaybackCoordinator.shared.isActive(self) && self.wantsAutoplay
            }, completion: { [weak self] succeeded in
                self?.recordAudioSessionEvent("sessionActivation=\(succeeded ? "active" : "failed")")
            })
    }
    private func recordAudioSessionEvent(_ message: String) {
        PlayerMetricsLog.record(
            .playbackRecovery, metricsID: metricsID, title: title, message: "listenAudioSession \(message)")
    }
    private static func isPrivateListeningPort(_ portType: AVAudioSession.Port) -> Bool {
        switch portType {
        case .headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE: return true
        default: return false
        }
    }
    var canSeek: Bool { isSeekable || (duration ?? durationHint ?? 0) > 0 }
    var isPictureInPictureSupported: Bool {
        playbackContentMode == .video && isPictureInPictureEnabled && (engine.supportsPictureInPicture
                || (AVPictureInPictureController.isPictureInPictureSupported()
                    && (pictureInPictureController != nil || engine.pictureInPictureContentSource() != nil)))
    }
    var usesNativePlaybackControls: Bool { engine.usesNativePlaybackControls }
    var prefersLocalHLSWarmup: Bool { engine.prefersLocalHLSWarmup }
    var usesNativePlaybackSurfaceController: Bool { nativePlaybackController != nil }
    var displayDuration: TimeInterval? { duration ?? durationHint }
    var isLiveStream: Bool { streamSource.isLiveStream }
    var isUsingMPVEngine: Bool { engine is MPVPlayerRenderingEngine }
    var videoStreamURL: URL? { streamSource.videoURL }
    var audioStreamURL: URL? { streamSource.audioURL }
    var liveHLSStreamFormat: String? { streamSource.liveHLSFormat }
    var playbackContentMode: PlayerPlaybackContentMode { streamSource.playbackContentMode }
    var isAudioOnlyPlayback: Bool { playbackContentMode == .audioOnly }
    func shouldKeepDisplayAwake(isForegroundSurface: Bool) -> Bool {
        guard !isTerminated, !isStandbyPrewarm else { return false }
        return PlaybackDisplayWakePolicy.shouldKeepAwake(
            phase: playbackPhase, wantsPlayback: wantsAutoplay, hasPresentedVideo: hasPresentedPlayback,
            isLocalVideo: playbackContentMode == .video && !isExternalPlaybackActivePublished,
            isInPictureInPicture: isPictureInPictureActive, isForegroundSurface: isForegroundSurface)
    }
    func updateDisplayWakeIfActive() {
        let coordinator = ActivePlaybackCoordinator.shared
        if coordinator.isActive(self) { coordinator.refreshDisplayWake() }
    }

    fileprivate var isNowPlayingLiveStream: Bool { isLiveStream }
    var nowPlayingArtist: String {
        let trimmedName = authorName?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedName?.isEmpty == false ? trimmedName! : "CiliCili"
    }
    fileprivate var nowPlayingPlaybackState: MPNowPlayingPlaybackState {
        switch playbackPhase {
        case .ended, .failed: return .stopped
        case .playing: return .playing
        case .idle: return wantsAutoplay ? .playing : .stopped
        default: return (wantsAutoplay || isPlaying) ? .playing : .paused
        }
    }
    private var shouldPublishNowPlayingMetadata: Bool {
        PlayerNowPlayingPublicationPolicy.shouldPublish(
            isActive: ActivePlaybackCoordinator.shared.isActive(self), wantsAutoplay: wantsAutoplay,
            isPlaying: isPlaying, isTerminated: isTerminated, hasPlaybackFailure: errorMessage != nil,
            playbackContentMode: playbackContentMode, isLiveStream: isLiveStream,
            backgroundPlaybackEnabled: isBackgroundPlaybackEnabled,
            isAppInBackground: isAppInBackgroundForNowPlaying,
            retainsPausedSessionInBackground: hasPublishedNowPlayingInCurrentBackgroundSession
                && playbackPhase != .ended)
    }
    func setTrackNavigationAvailability(hasPrevious: Bool, hasNext: Bool) {
        guard canRequestPreviousTrack != hasPrevious || canRequestNextTrack != hasNext else { return }
        canRequestPreviousTrack = hasPrevious
        canRequestNextTrack = hasNext
        syncRemotePlaybackControls()
    }
    func setBackgroundPlaybackEnabled(_ isEnabled: Bool) {
        isBackgroundPlaybackEnabled = isEnabled
        engine.setBackgroundPlaybackEnabled(continuesPlaybackInBackground)
        syncRemotePlaybackControls()
    }
    private var continuesPlaybackInBackground: Bool {
        PlayerSystemMediaPresentationPolicy.continuesPlaybackInBackground(
            playbackContentMode: playbackContentMode, isLiveStream: isLiveStream,
            backgroundPlaybackEnabled: isBackgroundPlaybackEnabled)
    }
    var shouldContinuePlaybackInBackgroundForLifecycle: Bool { continuesPlaybackInBackground }
    func requestNextTrack() {
        guard canRequestNextTrack else { return }
        onNextTrackRequested?()
    }
    func requestPreviousTrack() {
        guard canRequestPreviousTrack else { return }
        onPreviousTrackRequested?()
    }
    func makePlaybackTransitionSnapshot() -> PlaybackTransitionSnapshot? {
        guard !isTerminated else { return nil }
        if let image = firstUsablePlaybackSnapshotImage(currentVideoFrameSnapshotImage(), currentSurfaceSnapshotImage())
        {
            rememberUsablePlaybackSnapshotImage(image)
            return PlaybackTransitionSnapshot(image: image, isVideoFrame: true)
        }
        guard let image = firstUsablePlaybackSnapshotImage(
                surfaceView?.makePlaybackTransitionSnapshotImage(), lastUsablePlaybackSnapshotImage) else { return nil }
        rememberUsablePlaybackSnapshotImage(image)
        return PlaybackTransitionSnapshot(image: image, isVideoFrame: false)
    }
    func makeCachedPlaybackTransitionSnapshot() -> PlaybackTransitionSnapshot? {
        guard !isTerminated, let image = lastUsablePlaybackSnapshotImage, !image.biliLooksLikeBlackFrame else {
            return nil
        }
        return PlaybackTransitionSnapshot(image: image, isVideoFrame: false)
    }
    func makeCurrentVideoFrameTransitionSnapshot() -> PlaybackTransitionSnapshot? { makePlaybackTransitionSnapshot() }
    func makeCurrentVisibleSurfaceTransitionSnapshot() -> PlaybackTransitionSnapshot? {
        guard !isTerminated else { return nil }
        guard let image = firstUsablePlaybackSnapshotImage(
                currentSurfaceSnapshotImage(), surfaceView?.makePlaybackTransitionSnapshotImage()) else { return nil }
        rememberUsablePlaybackSnapshotImage(image)
        return PlaybackTransitionSnapshot(image: image, isVideoFrame: false)
    }
    func isSeekRecoverySnapshotReadyForReveal() -> Bool {
        guard !isTerminated else { return false }
        let snapshot = engine.snapshot(durationHint: durationHint)
        if let targetTime = pendingUserSeekRevealTargetTime {
            let pending = userSeekRevealMetric(targetTime: targetTime)
            return isSeekRecoveryFrameReadyForReveal(pending: pending, snapshot: snapshot)
                || hasSeekRecoveryPausedTargetFrameForReveal(pending: pending, snapshot: snapshot)
        }
        guard let pending = pendingSeekRecoveryMetric else {
            return makeCurrentVisibleSurfaceTransitionSnapshot() != nil
        }
        return isSeekRecoveryFrameReadyForReveal(pending: pending, snapshot: snapshot)
            || hasSeekRecoveryPausedTargetFrameForReveal(pending: pending, snapshot: snapshot)
    }
    func makeCurrentVideoFrameSnapshotView() -> UIView? {
        guard !isTerminated, let image = firstUsablePlaybackSnapshotImage(
                currentVideoFrameSnapshotImage(), currentSurfaceSnapshotImage()) else { return nil }
        rememberUsablePlaybackSnapshotImage(image)
        let imageView = UIImageView(image: image)
        imageView.backgroundColor = .black
        imageView.contentMode = .scaleAspectFit
        imageView.clipsToBounds = true
        imageView.isOpaque = true
        imageView.frame = CGRect(origin: .zero, size: image.size)
        return imageView
    }
    func captureCurrentFrameImage() -> UIImage? { surfaceView?.makePlaybackTransitionSnapshotImage() }
    func captureVideoFrameImage() -> UIImage? {
        guard !isTerminated else { return nil }
        return firstUsablePlaybackSnapshotImage(engine.currentVideoFrameImage(), engine.currentSurfaceSnapshotImage())
    }
    private func currentVideoFrameSnapshotImage() -> UIImage? { isTerminated ? nil : engine.currentVideoFrameImage() }
    private func currentSurfaceSnapshotImage() -> UIImage? { isTerminated ? nil : engine.currentSurfaceSnapshotImage() }
    private func firstUsablePlaybackSnapshotImage(
        _ first: @autoclosure () -> UIImage?, _ second: @autoclosure () -> UIImage? = nil,
        _ third: @autoclosure () -> UIImage? = nil) -> UIImage? {
        // Snapshot reads can rasterize a UIKit surface or convert a video buffer
        // on main. Evaluate a fallback only if the preceding image is unusable.
        if let image = first(), !image.biliLooksLikeBlackFrame { return image }
        if let image = second(), !image.biliLooksLikeBlackFrame { return image }
        if let image = third(), !image.biliLooksLikeBlackFrame { return image }
        return nil
    }
    private func hasVisibleSeekRecoveryFrame(pending: PendingSeekRecoveryMetric, snapshot: PlayerPlaybackSnapshot)
        -> Bool {
        if let renderedVideoTime = snapshot.renderedVideoTime {
            guard isSeekRecoveryMatch(currentTime: renderedVideoTime, pending: pending) else {
                #if DEBUG
                    debugSeekRevealFields["blockingReason"] = "renderedTimeMismatch"
                #endif
                return false
            }
            return hasVisibleSeekRecoveryFrame()
        }
        if snapshot.requiresRenderedVideoTimeForRecovery {
            #if DEBUG
                debugSeekRevealFields["blockingReason"] = "renderedVideoTimeMissing"
            #endif
            return false
        }
        return hasVisibleSeekRecoveryFrame()
    }
    private func hasVisibleSeekRecoveryFrame() -> Bool {
        let surfaceImage = currentSurfaceSnapshotImage()
        if let image = firstUsablePlaybackSnapshotImage(surfaceImage) {
            rememberUsablePlaybackSnapshotImage(image)
            return true
        }
        // If the current drawable surface is capturable but black, do not trust the
        // cached video frame: it may still be the frame from before the seek.
        guard surfaceImage == nil else {
            #if DEBUG
                debugSeekRevealFields["blockingReason"] = "surfaceBlack"
            #endif
            return false
        }
        if let image = firstUsablePlaybackSnapshotImage(
            surfaceView?.makePlaybackTransitionSnapshotImage(), currentVideoFrameSnapshotImage()) {
            rememberUsablePlaybackSnapshotImage(image)
            return true
        }
        #if DEBUG
            debugSeekRevealFields["blockingReason"] = "noUsableSurfaceOrVideoSnapshot"
        #endif
        return false
    }
    private func rememberUsablePlaybackSnapshotImage(_ image: UIImage) {
        guard !image.biliLooksLikeBlackFrame else { return }
        lastUsablePlaybackSnapshotImage = image
    }
    func attachSurface(_ view: VideoSurfaceContainerView, prefersNativePlaybackControls: Bool = true,
        preservesReadinessDuringSurfaceHandoff: Bool = false) {
        guard !isTerminated else {
            view.setNativePlaybackControllerEnabled(false)
            return }
        self.prefersNativePlaybackControls = prefersNativePlaybackControls
        surfaceReadinessResetTask?.cancel()
        surfaceReadinessResetTask = nil
        let isNewSurface = surfaceView !== view
        let preservesActiveCustomPictureInPictureLayer =
            pictureInPictureController?.isPictureInPictureActive == true
            || isCustomPictureInPictureStarting
            || isSwappedToAVPlayerForMPVBackgroundPiP
        let usesNativePlaybackControls = engine.usesNativePlaybackControls && prefersNativePlaybackControls
            && !preservesActiveCustomPictureInPictureLayer
        let shouldAttachDirectSurface = (!usesNativePlaybackControls && nativePlaybackController != nil)
            || preservesActiveCustomPictureInPictureLayer
        if isNewSurface || shouldAttachDirectSurface {
            PlayerMetricsLog.diagnostic(
                "surface attach view=\(ObjectIdentifier(view).hashValue) isNew=\(isNewSurface) preserve=\(preservesReadinessDuringSurfaceHandoff) hasPresented=\(hasPresentedPlayback) ready=\(isPlaybackSurfaceReady) currentReady=\(isCurrentPlaybackSurfaceReadyForDisplay) engineHasMedia=\(engine.hasMedia)"
            )
            #if DEBUG
                onVideoDetailPlaybackDiagnosticSurfaceEvent?(.attached(
                        surfaceID: ObjectIdentifier(view), playerID: debugAVPlayerIdentity,
                        playerItemID: debugAVPlayerItemIdentity))
            #endif
            cancelUserSeekRevealDeadline(reason: "surfaceChanged")
            surfaceAttachmentGeneration &+= 1
            isCurrentPlaybackSurfaceReadyForDisplay =
                shouldPreservePlaybackReadinessDuringSurfaceHandoff(preservesReadinessDuringSurfaceHandoff)
        }
        surfaceView = view
        updateDisplayWakeIfActive()
        view.setVideoGravity(currentVideoGravity)
        view.setMirrorTransform(videoMirrorTransform)
        view.setAutomaticPictureInPictureFromInlineAllowed(allowsAutomaticPictureInPictureFromInline)
        view.setNativePlaybackControllerEnabled(usesNativePlaybackControls)
        if usesNativePlaybackControls {
            let controller = view.nativePlayerViewController
            nativePlaybackController = controller
            controller.delegate = self
            engine.attachNativePlaybackController(controller)
            releasePictureInPictureController()
            applyPictureInPicturePreferenceToNativePlaybackController()
        } else {
            if let nativePlaybackController {
                nativePlaybackController.delegate = nil
                nativePlaybackController.allowsPictureInPicturePlayback = false
                engine.detachNativePlaybackController(nativePlaybackController)
                self.nativePlaybackController = nil
            }
            engine.detachNativePlaybackController(view.nativePlayerViewController)
        }
        if isNewSurface || shouldAttachDirectSurface { engine.attachSurface(view.drawableView) }
        view.setPictureInPictureEnabled(isPictureInPictureEnabled)
        configurePictureInPictureIfNeeded()
        syncStandbyPictureInPictureAnchorIfNeeded()
        if isNewSurface || shouldAttachDirectSurface, engine.hasMedia { engine.refreshSurfaceLayout() }
        markSurfaceLayoutRefreshed()
        if isNewSurface || shouldAttachDirectSurface {
            scheduleCurrentSurfaceReadinessConfirmationIfNeeded(generation: surfaceAttachmentGeneration)
            schedulePendingEngineFirstFrameConsumptionIfNeeded(generation: surfaceAttachmentGeneration)
            // Only a return explicitly claimed by the route may complete on attach.
            let restored = completeDeferredNavigationReturnIfPossible()
            if !restored || !engine.hasMedia {
                schedulePlaybackActivationAfterSurfaceAttachIfNeeded(generation: surfaceAttachmentGeneration)
            }
            stabilizeSurfaceLayoutAfterGeometryChange()
        }
    }
    func attachNativePlaybackController(_ controller: AVPlayerViewController) {
        guard !isTerminated else { return }
        if nativePlaybackController !== controller {
            nativePlaybackController?.delegate = nil
            isNativePictureInPictureActive = false
        }
        nativePlaybackController = controller
        controller.delegate = self
        engine.attachNativePlaybackController(controller)
        applyPictureInPicturePreferenceToNativePlaybackController()
        configurePictureInPictureIfNeeded()
        if engine.hasMedia { engine.refreshSurfaceLayout() }
    }
    func detachNativePlaybackController(_ controller: AVPlayerViewController) {
        if !isTerminated { engine.detachNativePlaybackController(controller) }
        if nativePlaybackController === controller {
            controller.delegate = nil
            nativePlaybackController = nil
            isNativePictureInPictureActive = false
            syncPictureInPictureState()
        }
    }
    func setVideoGravity(_ gravity: AVLayerVideoGravity) {
        guard !isTerminated else { return }
        let nextMode = PlayerVideoAspectMode(videoGravity: gravity)
        if videoAspectMode != nextMode { videoAspectMode = nextMode }
        let changed = currentVideoGravity != gravity
        currentVideoGravity = gravity
        surfaceView?.setVideoGravity(gravity)
        guard changed else { return }
        engine.setVideoGravity(gravity)
        engine.refreshSurfaceLayout()
        markSurfaceLayoutRefreshed()
    }
    func setVideoAspectMode(_ mode: PlayerVideoAspectMode) {
        guard !isTerminated else { return }
        if videoAspectMode != mode { videoAspectMode = mode }
        setVideoGravity(mode.videoGravity)
    }
    func setVideoMirrorTransform(_ transform: PlayerVideoMirrorTransform) {
        guard !isTerminated else { return }
        guard videoMirrorTransform != transform else { return }
        videoMirrorTransform = transform
        surfaceView?.setMirrorTransform(transform)
    }
    func toggleHorizontalMirror() {
        var next = videoMirrorTransform
        next.toggleHorizontal()
        setVideoMirrorTransform(next)
    }
    func toggleVerticalMirror() {
        var next = videoMirrorTransform
        next.toggleVertical()
        setVideoMirrorTransform(next)
    }
    func resetVideoMirrorTransform() {
        setVideoMirrorTransform(.identity)
    }
    func setFullscreenScreenLocked(_ locked: Bool) {
        guard isFullscreenScreenLocked != locked else { return }
        isFullscreenScreenLocked = locked
        let scene = surfaceHostWindowScene ?? UIApplication.shared.playbackDetailForegroundKeyWindow?.windowScene
        VideoFullscreenOrientationLease.shared.setOrientationLocked(locked, in: scene)
    }
    var isExternalPlaybackActive: Bool { engine.isExternalPlaybackActive }
    var usesLocalHLSBridgeForPlayback: Bool { engineDiagnostics.usesLocalHLSBridge }
    /// Recalls external AirPlay video to local display in-place (preserving direct MP4 with zero rebuffer),
    /// pauses local playback to avoid audio/video split if system audio route lingers on TV,
    /// and suppresses automatic re-engagement until user re-enters the cast page or connects a new AirPlay route.
    func exitAirPlayExternalPlaybackToLocal() {
        guard !isTerminated else { return }
        suppressesAutomaticAirPlayExternalPlayback = true
        referenceAirPlaySwitchID=nil
        airPlayDirectSwitchTask?.cancel()
        airPlayDirectSwitchTask = nil
        isSwitchingAirPlayDirectStream = false
        engine.setExternalPlaybackAllowed(false)
        isExternalPlaybackActivePublished = engine.isExternalPlaybackActive
        pause(source: "airPlayExit")
        if referencePlaybackContext != nil,isUsingAirPlayDirectStream {
            if !returnReferenceAirPlayToLocal(preservedIntent:false) {
                airPlayDirectStreamErrorMessage="无法恢复原播放线路，请重试播放"
            }
        }
    }
    /// Re-enables AirPlay external playback eligibility when user explicitly re-enters the cast page or chooses AirPlay.
    func resumeAirPlayExternalPlaybackEligibility() {
        guard !isTerminated else { return }
        suppressesAutomaticAirPlayExternalPlayback = false
        referenceAirPlayReturnPending=false
        if referenceReturningCastPermit != nil {cancelReferenceNativeRecovery()}
        if isUsingAirPlayDirectStream && !usesLocalHLSBridgeForPlayback {
            engine.setExternalPlaybackAllowed(true)
            isExternalPlaybackActivePublished = engine.isExternalPlaybackActive
        }
    }
    @discardableResult func switchToExternalDirectStream(url: URL, headers: [String: String]) -> Bool {
        guard referencePlaybackContext == nil, !isTerminated else { return false }
        suppressesAutomaticAirPlayExternalPlayback = false
        let switched = engine.switchToExternalDirectStream(url: url, headers: headers)
        if switched {
            airPlayDirectStreamURL = url
            isUsingAirPlayDirectStream = true
            airPlayDirectStreamErrorMessage = nil
            engineDiagnostics = engine.diagnostics
            isExternalPlaybackActivePublished = engine.isExternalPlaybackActive
        }
        return switched
    }
    private func recordAirPlayResolvedQualityMetadata(
        from media: BiliAPIClient.CastResolvedMedia,
        requestedQuality: Int?
    ) {
        airPlayDirectStreamQuality = media.actualQuality ?? requestedQuality
        airPlayDirectStreamQualityTitle = media.qualityTitle
        if !media.availableQualities.isEmpty {
            airPlayAvailableQualities = media.availableQualities
        }
    }
    /// Stage one shared Catalog projection in a detached native AV candidate.
    /// No old renderer is paused/stopped before actual candidate readiness and
    /// exact current owner, seek, intent, network, plan and signed permit checks.
    private func switchReferenceAirPlay(preferredQuality:Int?,forceFresh:Bool=false,
        preservedIntentOverride:Bool?=nil) async throws -> BiliAPIClient.CastResolvedMedia {
        guard !isTerminated,!isAudioOnlyPlayback,!isPictureInPictureActive,!isCustomPictureInPictureStarting,
              !isAppInBackground,mediaPreparationTask==nil,referenceNativeRecoveryTask==nil,
              let context=referencePlaybackContext,let fence=referenceOwnerFence(for:engine),engine.hasMedia else{throw PlayerEngineError.unsupportedMedia}
        let old=engine,revision=context.planGeneration,id=UUID()
        let hadAirPlayRoute=DLNACastSessionManager.shared.isAirPlayRouteActive
        referenceAirPlaySwitchID=id
        suppressesAutomaticAirPlayExternalPlayback=false
        isSwitchingAirPlayDirectStream=true;airPlayDirectStreamErrorMessage=nil
        defer{if referenceAirPlaySwitchID==id{referenceAirPlaySwitchID=nil;isSwitchingAirPlayDirectStream=false}}
        let current:@MainActor @Sendable ()->Bool={[weak self,weak old,weak context] in
            guard let self,let old,let context else{return false}
            return !Task.isCancelled && !self.isAppInBackground && !self.suppressesAutomaticAirPlayExternalPlayback
                && (!hadAirPlayRoute || DLNACastSessionManager.shared.isAirPlayRouteActive)
                && self.referenceAirPlaySwitchID==id && self.referencePlaybackContext===context
                && context.planGeneration==revision && self.referenceOwnerFenceIsCurrent(fence,for:old)
                && !self.isUserSeeking && !self.isCustomPictureInPictureStarting
        }
        let media=try await resolveReferenceCastProjection(preferredQuality:preferredQuality,
            forceFresh:forceFresh,additionalOwnerFence:current)
        guard current(),let permit=media.referenceCastPermit,permit.isCurrent() else{throw CatalogError.changedScope}
        let candidate=AVPlayerHLSBridgeEngine()
        var adopted=false
        defer{if !adopted{candidate.discardStagedReferenceCastItem()}}
        try await candidate.stageReferenceCastItem(media:media,base:streamSource,ownerCurrent:current)
        guard current(),permit.isCurrent() else{throw CatalogError.changedScope}
        let position=currentTime.isFinite ? max(0,currentTime):0
        try await candidate.stageReferenceCastPosition(position,permit:permit,ownerCurrent:current)
        guard current(),permit.isCurrent(),
              candidate.commitStagedReferenceCastItem(permit:permit,ownerID:referencePlaybackOwnerID,planGeneration:revision)
        else{throw CatalogError.changedScope}
        // From here to candidate binding there is no suspension point. Keep the
        // original current canonical plan untouched; only native presentation changes.
        let intent=preservedIntentOverride ?? wantsAutoplay
        mediaPreparationGeneration &+= 1
        cancelActivePlaybackTracking()
        errorMessage=nil;lastFailureReason=nil;failedAttemptFenceActive=false
        if let frame=old.currentVideoFrameImage(){rememberUsablePlaybackSnapshotImage(frame)}
        isCurrentPlaybackSurfaceReadyForDisplay=false
        old.onPlaybackStateChange=nil;old.onPlaybackIntentChange=nil;old.onLoadingProgressChange=nil
        old.onFirstFrame=nil;old.onExternalPlaybackActiveChange=nil;(old as? MPVPlayerRenderingEngine)?.onAcceptedLocalAudioSeekRetired=nil;old.setViewModel(nil)
        old.stop()
        releasePictureInPictureController()
        engine=candidate;adopted=true
        bindEngine(candidate,restoreVolumeState:true)
        candidate.setVideoGravity(currentVideoGravity)
        candidate.setPictureInPictureEnabled(isPictureInPictureEnabled)
        candidate.setAutomaticPictureInPictureFromInlineAllowed(allowsAutomaticPictureInPictureFromInline)
        if let view=surfaceView {
            candidate.attachSurface(view.drawableView)
            attachSurface(view,prefersNativePlaybackControls:prefersNativePlaybackControls)
        }
        airPlayDirectStreamURL=media.url;isUsingAirPlayDirectStream=true
        recordAirPlayResolvedQualityMetadata(from:media,requestedQuality:preferredQuality)
        if position>0.25{_ = updatePlaybackTime(position,force:true,countsAsNaturalPlayback:false)}
        if timeObserver==nil{startTimeObserver()}
        candidate.setExternalPlaybackAllowed(true)
        wantsAutoplay=intent
        if intent{candidate.play()}else{candidate.pause()}
        isExternalPlaybackActivePublished=candidate.isExternalPlaybackActive
        syncRemotePlaybackControls(forceNowPlayingTimeUpdate:true)
        return media
    }
    /// An actual terminal cast item may spend one fresh same-quality cast
    /// projection per canonical owner revision. This is not DASH recovery.
    private func retryCurrentReferenceAirPlayProjection(av:AVPlayerHLSBridgeEngine,permit:ReferenceCastPermit,
        reason:HLSBridgeFailureReason?,preservedIntent:Bool)->Bool {
        guard let context=referencePlaybackContext,context.owns(ownerID:referencePlaybackOwnerID),
              av.currentReferenceCastPermit===permit,av.hasCurrentReferenceFailedCastItem,
              let reason,[.urlExpired,.rangeUnsupported,.serverUnavailable,.timeout,.network,.terminalStall].contains(reason.category),
              let quality=airPlayDirectStreamQuality,quality>0,DLNACastSessionManager.shared.isAirPlayRouteActive,
              referenceAirPlayRecoveryContext != ObjectIdentifier(context) || referenceAirPlayRecoveryRevision != context.planGeneration,
              airPlayDirectSwitchTask==nil,referenceAirPlaySwitchID==nil,
              let fence=referenceOwnerFence(for:av) else{return false}
        referenceAirPlayRecoveryContext=ObjectIdentifier(context);referenceAirPlayRecoveryRevision=context.planGeneration
        let task=Task<String?,Never>{@MainActor [weak self,weak av,weak context] in
            guard let self else{return nil}
            defer{if !Task.isCancelled{self.airPlayDirectSwitchTask=nil}}
            guard let av,let context else{return nil}
            do {
                _=try await self.switchReferenceAirPlay(preferredQuality:quality,forceFresh:true,
                    preservedIntentOverride:preservedIntent)
                return nil
            } catch {
                guard !Task.isCancelled,self.referencePlaybackContext===context,
                      self.referenceOwnerFenceIsCurrent(fence,for:av),av.matchesReferenceCastItem(permit) else{return nil}
                self.recordPlaybackFailure(message:reason.playbackMessage,reason:reason)
                self.playbackPhase = .failed(self.errorMessage)
                self.onPlaybackFailureWithReason?(self.errorMessage,self.lastFailureReason)
                self.onPlaybackFailure?(self.errorMessage)
                return error.localizedDescription
            }
        }
        airPlayDirectSwitchTask=task
        return true
    }
    private func ensureReferenceAirPlay(preferredQuality:Int?) async -> String? {
        if let av=engine as? AVPlayerHLSBridgeEngine,let permit=av.currentReferenceCastPermit,
           permit.isCurrent(),isUsingAirPlayDirectStream,!av.hasCurrentReferenceFailedCastItem,
           preferredQuality==nil || airPlayDirectStreamQuality==preferredQuality {
            suppressesAutomaticAirPlayExternalPlayback=false
            av.setExternalPlaybackAllowed(true);airPlayDirectStreamErrorMessage=nil;return nil
        }
        if let existing=airPlayDirectSwitchTask{return await existing.value}
        let task=Task<String?,Never>{@MainActor [weak self] in
            guard let self else{return nil}
            do{_ = try await self.switchReferenceAirPlay(preferredQuality:preferredQuality);return nil}
            catch{guard !Task.isCancelled,!self.isTerminated else{return nil};return error.localizedDescription}
        }
        airPlayDirectSwitchTask=task
        let result=await task.value
        // Exit/quality/replacement may already have retired this operation.
        if !task.isCancelled {airPlayDirectSwitchTask=nil;airPlayDirectStreamErrorMessage=result}
        return result
    }
    @discardableResult func ensureAirPlayDirectStreamIfNeeded(preferredQuality: Int? = nil) async -> String? {
        if referencePlaybackContext != nil{return await ensureReferenceAirPlay(preferredQuality:preferredQuality)}
        guard !isTerminated, !isAudioOnlyPlayback else { return nil }
        suppressesAutomaticAirPlayExternalPlayback = false
        if isUsingAirPlayDirectStream && !usesLocalHLSBridgeForPlayback {
            if preferredQuality == nil || airPlayDirectStreamQuality == preferredQuality {
                engine.setExternalPlaybackAllowed(true)
                isExternalPlaybackActivePublished = engine.isExternalPlaybackActive
                airPlayDirectStreamErrorMessage = nil
                return nil
            }
        }
        if let existingTask = airPlayDirectSwitchTask {
            return await existingTask.value
        }
        guard let resolver = resolveAirPlayDirectStream else { return nil }
        isSwitchingAirPlayDirectStream = true
        airPlayDirectStreamErrorMessage = nil
        let task = Task<String?, Never> { @MainActor [weak self] in
            guard let self else { return nil }
            defer {
                self.isSwitchingAirPlayDirectStream = false
                self.airPlayDirectSwitchTask = nil
            }
            do {
                let media = try await resolver(preferredQuality)
                guard !Task.isCancelled, !self.isTerminated else { return nil }
                self.airPlayDirectStreamURL = media.url
                self.recordAirPlayResolvedQualityMetadata(from: media, requestedQuality: preferredQuality)
                if self.engine.hasMedia {
                    self.mediaPreparationTask?.cancel()
                    self.mediaPreparationTask = nil
                    let switched = self.switchToExternalDirectStream(url: media.url, headers: [:])
                    if !switched {
                        let message = "当前画面暂无法准备隔空播放，请稍后重试"
                        self.airPlayDirectStreamErrorMessage = message
                        return message
                    }
                    return nil
                }
                self.isUsingAirPlayDirectStream = true
                if self.mediaPreparationTask != nil {
                    self.mediaPreparationTask?.cancel()
                    self.mediaPreparationTask = nil
                    self.mediaPreparationGeneration &+= 1
                    self.prepareMediaAndPlay()
                }
                return nil
            } catch {
                guard !Task.isCancelled, !self.isTerminated else { return nil }
                let message = error.localizedDescription
                self.airPlayDirectStreamErrorMessage = message
                return message
            }
        }
        airPlayDirectSwitchTask = task
        return await task.value
    }
    func switchAirPlayDirectStreamQuality(
        preferredQuality: Int,
        resolveMedia: ((_ preferredQuality: Int) async throws -> BiliAPIClient.CastResolvedMedia)? = nil
    ) async throws -> BiliAPIClient.CastResolvedMedia {
        if referencePlaybackContext != nil {
            airPlayDirectSwitchTask?.cancel();airPlayDirectSwitchTask=nil
            return try await switchReferenceAirPlay(preferredQuality:preferredQuality)
        }
        guard !isTerminated, !isAudioOnlyPlayback else {throw BiliAPIError.emptyPlayURL}
        airPlayDirectSwitchTask?.cancel()
        airPlayDirectSwitchTask = nil
        isSwitchingAirPlayDirectStream = true
        airPlayDirectStreamErrorMessage = nil
        defer { isSwitchingAirPlayDirectStream = false }

        let media: BiliAPIClient.CastResolvedMedia
        if let resolveMedia {
            media = try await resolveMedia(preferredQuality)
        } else if let resolver = resolveAirPlayDirectStream {
            media = try await resolver(preferredQuality)
        } else {
            throw BiliAPIError.emptyPlayURL
        }
        guard !Task.isCancelled, !isTerminated else {
            throw CancellationError()
        }

        airPlayDirectStreamURL = media.url
        recordAirPlayResolvedQualityMetadata(from: media, requestedQuality: preferredQuality)
        if engine.hasMedia {
            mediaPreparationTask?.cancel()
            mediaPreparationTask = nil
            let switched = switchToExternalDirectStream(url: media.url, headers: [:])
            if !switched {
                let message = "当前画面暂无法切换清晰度，请稍后重试"
                airPlayDirectStreamErrorMessage = message
                throw NSError(
                    domain: "cc.bili.cast.airplay",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: message]
                )
            }
        } else {
            isUsingAirPlayDirectStream = true
            if mediaPreparationTask != nil {
                mediaPreparationTask?.cancel()
                mediaPreparationTask = nil
                mediaPreparationGeneration &+= 1
                prepareMediaAndPlay()
            }
        }
        return media
    }
    /// Reverse an actual cast item to the same canonical local playback
    /// owner. Only a real expired declaration may spend the common exact
    /// refresh slot; the old AV object remains until a valid plan is ready.
    @discardableResult private func returnReferenceAirPlayToLocal(preservedIntent:Bool)->Bool {
#if canImport(Libmpv)
        guard !isTerminated,isUsingAirPlayDirectStream,let av=engine as? AVPlayerHLSBridgeEngine,
              let permit=av.currentReferenceCastPermit,let context=referencePlaybackContext,
              context.owns(ownerID:referencePlaybackOwnerID),!isUserSeeking else{return false}
        if referenceReturningCastPermit===permit,referenceNativeRecoveryTask != nil{return true}
        guard referenceNativeRecoveryTask==nil else{return false}
        guard UIApplication.shared.applicationState != .background,!isPictureInPictureActive else {
            referenceAirPlayReturnPending=true
            return true
        }
        referenceAirPlayReturnPending=false
        guard let fence=referenceOwnerFence(for:av) else{return false}
        let initialPlan=context.currentPlan,revision=context.planGeneration,recovery=context.recoveryOwner
        let base=streamSource
        let current:@MainActor @Sendable ()->Bool={[weak self,weak av,weak context,weak permit] in
            guard let self,let av,let context,let permit,
                  self.referencePlaybackContext===context,self.referenceOwnerFenceIsCurrent(fence,for:av),
                  context.recoveryOwner===recovery,context.planGeneration==revision,av.matchesReferenceCastItem(permit),
                  self.isUsingAirPlayDirectStream,!self.isUserSeeking,!self.isPictureInPictureActive,
                  UIApplication.shared.applicationState != .background,
                  self.suppressesAutomaticAirPlayExternalPlayback || DLNACastSessionManager.shared.airPlayRouteName==nil else{return false}
            return true
        }
        guard current() else{return false}
        let position=max(av.snapshot(durationHint:durationHint).currentTime ?? currentTime,0)
        let selectedEngine=context.receipt.enginePreference
        let localSource:PlayerStreamSource? = selectedEngine == .avPlayer
            ? context.sourceForAVTransition(base:base,position:position,mode:.video)
            : context.sourceForPlatformTransition(base:base,position:position,mode:.video)
        if let source=localSource,selectedEngine != .avPlayer || AVPlayerHLSBridgeEngine.canPrepareStreamSource(source) {
            finishReferenceAirPlayReturn(av:av,permit:permit,context:context,source:source,preservedIntent:preservedIntent)
            return true
        }
        guard let ticket=recovery.reserveDeclaredRefresh(plan:initialPlan,trigger:.expiredSignedManifest,
            ownerCurrent:current(),actualNativeTerminal:false) else {
            airPlayDirectStreamErrorMessage="无法恢复原播放线路，请重试播放"
            return false
        }
        let taskID=UUID();referenceNativeRecoveryTaskID=taskID;referenceReturningCastPermit=permit
        referenceNativeRecoveryTask=Task{@MainActor [weak self,weak av,weak context,weak permit] in
            defer{recovery.abandonDeclaredRefresh(ticket)}
            guard let self,let av,let context,let permit else{return}
            defer{
                if self.referenceNativeRecoveryTaskID==taskID{
                    self.referenceNativeRecoveryTask=nil;self.referenceNativeRecoveryTaskID=nil;self.referenceReturningCastPermit=nil
                }
            }
            do {
                let resolved=try await recovery.resolveDeclaredRefresh(ticket,ownerCurrent:current)
                guard current(),!Task.isCancelled else{return}
                let position=max(av.snapshot(durationHint:self.durationHint).currentTime ?? self.currentTime,0)
                if selectedEngine == .avPlayer,
                   !context.canPrepareRecoveredAVTransition(resolved.plan,base:base,position:position){return}
                var canonical:PlayerStreamSource?
                guard context.commitRecoveredPlan(resolved.plan,expected:initialPlan,ownerID:self.referencePlaybackOwnerID,
                    base:base,apply:{replacement in
                        guard current(),replacement.playbackContentMode == .video,position.isFinite,
                              self.commitReferenceRecoveredSource(expected:base,replacement:replacement,fence:fence,engine:av) else{return false}
                        canonical=replacement.withResumeTime(position);return true
                    },beforePublish:{
                        guard let canonical else{return}
                        self.referenceNativeRecoveryTask=nil;self.referenceNativeRecoveryTaskID=nil;self.referenceReturningCastPermit=nil
                        self.finishReferenceAirPlayReturn(av:av,permit:permit,context:context,source:canonical,preservedIntent:preservedIntent)
                    }) != nil else{return}
            }catch{
                guard current(),!Task.isCancelled else{return}
                self.airPlayDirectStreamErrorMessage=error.localizedDescription
            }
        }
        return true
#else
        return false
#endif
    }
    private func finishReferenceAirPlayReturn(av:AVPlayerHLSBridgeEngine,permit:ReferenceCastPermit,
        context:ReferencePlaybackContext,source:PlayerStreamSource,preservedIntent:Bool) {
        guard !isTerminated,engine===av,context.owns(ownerID:referencePlaybackOwnerID),
              av.matchesReferenceCastItem(permit),UIApplication.shared.applicationState != .background,
              !isPictureInPictureActive,source.playbackContentMode == .video else{return}
        referenceAirPlayReturnPending=false
        airPlayDirectStreamURL=nil;isUsingAirPlayDirectStream=false
        airPlayDirectStreamErrorMessage=nil;airPlayDirectStreamQuality=nil;airPlayDirectStreamQualityTitle=nil;airPlayAvailableQualities=[]
        av.setExternalPlaybackAllowed(false)
        wantsAutoplay=preservedIntent
        errorMessage=nil;lastFailureReason=nil;failedAttemptFenceActive=false
        performReturnToMPV(source:source,returnTime:source.resumeTime,shouldResume:preservedIntent,
            diagnosticPrefix:"referenceAirPlay",enginePreference:context.receipt.enginePreference)
    }
    private func configureAirPlayRouteObservation() {
        airPlayRouteCancellable = DLNACastSessionManager.shared.$airPlayRouteName
            .removeDuplicates()
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] routeName in
                guard let self, !self.isTerminated else { return }
                guard routeName != nil else {
                    // System AirPlay route cleared: lift suppression so future Control Center AirPlay works normally.
                    self.suppressesAutomaticAirPlayExternalPlayback = false
                    if self.referencePlaybackContext != nil {
                        self.referenceAirPlaySwitchID=nil
                        self.airPlayDirectSwitchTask?.cancel();self.airPlayDirectSwitchTask=nil
                        if self.isUsingAirPlayDirectStream {
                            self.engine.setExternalPlaybackAllowed(false)
                            if !self.returnReferenceAirPlayToLocal(preservedIntent:self.wantsAutoplay || self.isPlaying) {
                                self.airPlayDirectStreamErrorMessage="无法恢复原播放线路，请重试播放"
                            }
                        }
                    }
                    return
                }
                self.referenceAirPlayReturnPending=false
                if self.referenceReturningCastPermit != nil {self.cancelReferenceNativeRecovery()}
                guard !self.isAudioOnlyPlayback, !self.suppressesAutomaticAirPlayExternalPlayback else { return }
                guard ActivePlaybackCoordinator.shared.isActive(self) || self.engine.hasMedia || self.wantsAutoplay else {
                    return
                }
                Task { @MainActor [weak self] in
                    _ = await self?.ensureAirPlayDirectStreamIfNeeded()
                }
            }
    }
    func setContentOverlay(_ overlay: AnyView?) {
        guard !isTerminated else { return }
        engine.setContentOverlay(overlay)
        engine.refreshSurfaceLayout()
        markSurfaceLayoutRefreshed()
    }
    func setDanmakuControls(isEnabled: Bool, onToggle: (() -> Void)?, onShowSettings: (() -> Void)?) {
        guard !isTerminated else { return }
        engine.setDanmakuControls(isEnabled: isEnabled, onToggle: onToggle, onShowSettings: onShowSettings)
    }
    func setQualityControls(_ controls: PlayerQualityControls?) {
        guard !isTerminated else { return }
        engine.setQualityControls(controls)
    }
    func detachSurface(_ view: VideoSurfaceContainerView, preservesReadinessDuringSurfaceHandoff: Bool = false) {
        guard surfaceView === view else { return }
        PlayerMetricsLog.diagnostic(
            "surface detach view=\(ObjectIdentifier(view).hashValue) preserve=\(preservesReadinessDuringSurfaceHandoff) hasPresented=\(hasPresentedPlayback) ready=\(isPlaybackSurfaceReady) currentReady=\(isCurrentPlaybackSurfaceReadyForDisplay) engineHasMedia=\(engine.hasMedia)"
        )
        #if DEBUG
            onVideoDetailPlaybackDiagnosticSurfaceEvent?(.detached(
                    surfaceID: ObjectIdentifier(view), playerID: debugAVPlayerIdentity,
                    playerItemID: debugAVPlayerItemIdentity))
        #endif
        cancelUserSeekRevealDeadline(reason: "surfaceDetached")
        surfaceAttachmentGeneration &+= 1
        surfaceReadinessConfirmationTask?.cancel()
        surfaceReadinessConfirmationTask = nil
        surfaceLayoutStabilizationTask?.cancel()
        surfaceLayoutStabilizationTask = nil
        let preservesReadiness = shouldPreservePlaybackReadinessDuringSurfaceHandoff(
            preservesReadinessDuringSurfaceHandoff)
        isCurrentPlaybackSurfaceReadyForDisplay = preservesReadiness
        if !isTerminated {
            scheduleSurfaceReadinessResetIfNeeded(generation: surfaceAttachmentGeneration,
                delayNanoseconds: preservesReadiness ? Self.surfaceHandoffReadinessResetDelayNanoseconds : 180_000_000)
        }
        playbackRecoveryWatchdogTask?.cancel()
        playbackRecoveryWatchdogTask = nil
        if !isTerminated {
            engine.setContentOverlay(nil)
            engine.setDanmakuControls(isEnabled: false, onToggle: nil, onShowSettings: nil)
            engine.setQualityControls(nil)
            engine.detachNativePlaybackController(view.nativePlayerViewController)
            engine.detachSurface(view.drawableView)
        }
        view.setNativePlaybackControllerEnabled(false)
        if nativePlaybackController === view.nativePlayerViewController {
            nativePlaybackController?.delegate = nil
            nativePlaybackController = nil
            isNativePictureInPictureActive = false
        }
        surfaceView = nil
        updateDisplayWakeIfActive()
        syncStandbyPictureInPictureAnchorIfNeeded()
    }
    func beginSurfaceMigrationHold() {
        guard !isTerminated, hasPresentedPlayback, engine.hasMedia else { return }
        isSurfaceMigrating = true
        surfaceMigrationTask?.cancel()
        surfaceMigrationTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.surfaceMigrationHoldNanoseconds)
            guard let self, !Task.isCancelled else { return }
            self.isSurfaceMigrating = false
            self.surfaceMigrationTask = nil
        }
    }
    func endSurfaceMigrationHold() {
        surfaceMigrationTask?.cancel()
        surfaceMigrationTask = nil
        isSurfaceMigrating = false
    }
    private func shouldPreservePlaybackReadinessDuringSurfaceHandoff(_ requested: Bool) -> Bool {
        requested && hasPresentedPlayback && isPlaybackSurfaceReady && engine.hasMedia && errorMessage == nil
            && !isTerminated
    }
    private func scheduleSurfaceReadinessResetIfNeeded(generation: Int, delayNanoseconds: UInt64 = 180_000_000) {
        surfaceReadinessResetTask?.cancel()
        guard hasPresentedPlayback, isPlaybackSurfaceReady else {
            isPlaybackSurfaceReady = false
            isCurrentPlaybackSurfaceReadyForDisplay = false
            surfaceReadinessResetTask = nil
            return }
        surfaceReadinessResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNanoseconds)
            guard let self, !Task.isCancelled, !self.isTerminated, self.surfaceAttachmentGeneration == generation,
                self.surfaceView == nil else { return }
            self.isPlaybackSurfaceReady = false
            self.isCurrentPlaybackSurfaceReadyForDisplay = false
            self.surfaceReadinessResetTask = nil
        }
    }
    private func scheduleCurrentSurfaceReadinessConfirmationIfNeeded(generation: Int) {
        surfaceReadinessConfirmationTask?.cancel()
        guard hasPresentedPlayback, isPlaybackSurfaceReady, hasCurrentSurface(generation: generation),
            !confirmCurrentSurfaceReady(generation: generation) else {
            surfaceReadinessConfirmationTask = nil
            return }
        surfaceReadinessConfirmationTask = Task { @MainActor [weak self] in
            defer { self?.clearSurfaceReadinessConfirmationTaskIfCurrent(generation: generation) }
            for delay in Self.currentSurfaceReadinessConfirmationDelays {
                try? await Task.sleep(nanoseconds: delay)
                guard let self, !Task.isCancelled, !self.isTerminated, self.hasCurrentSurface(generation: generation),
                    self.hasPresentedPlayback, self.isPlaybackSurfaceReady else { return }
                self.refreshSurfaceLayout()
                if self.confirmCurrentSurfaceReady(generation: generation) { return }
            }
            guard let self, !Task.isCancelled, !self.isTerminated, self.hasCurrentSurface(generation: generation),
                self.hasPresentedPlayback, self.isPlaybackSurfaceReady else { return }
            self.refreshSurfaceLayout()
            _ = self.confirmCurrentSurfaceReady(generation: generation)
        }
    }
    private func confirmCurrentSurfaceReady(generation: Int) -> Bool {
        guard !isAwaitingAppBackgroundSurfaceRecovery, hasCurrentSurface(generation: generation) else { return false }
        if let image = firstUsablePlaybackSnapshotImage(
            currentSurfaceSnapshotImage(), surfaceView?.makePlaybackTransitionSnapshotImage(),
            currentVideoFrameSnapshotImage()) {
            rememberUsablePlaybackSnapshotImage(image)
        } else if canTrustCurrentPlaybackSurfaceWithoutSnapshot(generation: generation) {
            PlayerMetricsLog.diagnostic(
                "surface ready trustedWithoutSnapshot generation=\(generation) hasPresented=\(hasPresentedPlayback) ready=\(isPlaybackSurfaceReady) phase=\(playbackPhase)"
            )
        } else { return false }
        isCurrentPlaybackSurfaceReadyForDisplay = true
        return true
    }
    private func canTrustCurrentPlaybackSurfaceWithoutSnapshot(generation: Int) -> Bool {
        hasCurrentSurface(generation: generation) && hasPresentedPlayback && isPlaybackSurfaceReady && engine.hasMedia
            && errorMessage == nil && !isPreparing && playbackPhase != .waitingForFirstFrame
    }
    func validateCurrentPlaybackSurfaceReadyForReveal() -> Bool {
        guard !isTerminated, surfaceView != nil else { return false }
        if makeCurrentVisibleSurfaceTransitionSnapshot() != nil {
            isCurrentPlaybackSurfaceReadyForDisplay = true
            PlayerMetricsLog.diagnostic(
                "surface reveal visibleSnapshot generation=\(surfaceAttachmentGeneration) layoutGeneration=\(surfaceLayoutGeneration)"
            )
            return true
        }
        guard canTrustCurrentPlaybackSurfaceWithoutSnapshot(generation: surfaceAttachmentGeneration),
            DispatchTime.now().uptimeNanoseconds >= currentSurfaceRevealHoldUntilNanoseconds else { return false }
        isCurrentPlaybackSurfaceReadyForDisplay = true
        PlayerMetricsLog.diagnostic(
            "surface reveal trustedAfterSettle generation=\(surfaceAttachmentGeneration) layoutGeneration=\(surfaceLayoutGeneration) phase=\(playbackPhase)"
        )
        return true
    }
    private func clearSurfaceReadinessConfirmationTaskIfCurrent(generation: Int) {
        guard hasCurrentSurface(generation: generation) else { return }
        surfaceReadinessConfirmationTask = nil
    }
    func refreshSurfaceLayout() {
        guard !isTerminated, surfaceView != nil else { return }
        engine.refreshSurfaceLayout()
        if let drawableView = surfaceView?.drawableView {
            standbyPiPAnchor?.reattachIfNeeded(to: drawableView)
        }
        if standbyPiPArmTask == nil {
            syncStandbyPictureInPictureAnchorIfNeeded()
        }
        markSurfaceLayoutRefreshed()
    }
    func stabilizeSurfaceLayoutAfterGeometryChange() {
        guard !isTerminated, surfaceView != nil else { return }
        holdCurrentSurfaceRevealForGeometrySettle()
        surfaceLayoutStabilizationTask?.cancel()
        let generation = surfaceAttachmentGeneration
        surfaceLayoutStabilizationTask = Task { @MainActor [weak self] in
            defer { if self?.surfaceAttachmentGeneration == generation { self?.surfaceLayoutStabilizationTask = nil } }
            for delay in Self.surfaceLayoutStabilizationDelays {
                if delay > 0 { try? await Task.sleep(nanoseconds: delay) } else { await Task.yield() }
                guard let self, !Task.isCancelled, !self.isTerminated, self.hasCurrentSurface(generation: generation)
                else { return }
                self.refreshSurfaceLayout()
            }
        }
    }
    private func holdCurrentSurfaceRevealForGeometrySettle() {
        let holdUntil = DispatchTime.now().uptimeNanoseconds + Self.currentSurfaceRevealSettleDelayNanoseconds
        currentSurfaceRevealHoldUntilNanoseconds = max(currentSurfaceRevealHoldUntilNanoseconds, holdUntil)
    }
    private func hasCurrentSurface(generation: Int) -> Bool {
        surfaceAttachmentGeneration == generation && surfaceView != nil
    }
    private func canActivatePlayback(allowsDetachedSurface: Bool = false) -> Bool {
        !isTerminated && (allowsDetachedSurface || surfaceView != nil) && hasPlaybackActivationAuthority
            && allowsPlaybackInCurrentApplicationState
    }
    private func canActivatePlayback(generation: Int, allowsDetachedSurface: Bool = false) -> Bool {
        !isTerminated && (allowsDetachedSurface || hasCurrentSurface(generation: generation))
            && hasPlaybackActivationAuthority && allowsPlaybackInCurrentApplicationState
    }
    private var currentApplicationState: UIApplication.State {
        #if DEBUG
            return debugApplicationStateOverride ?? UIApplication.shared.applicationState
        #else
            return UIApplication.shared.applicationState
        #endif
    }
    private var allowsSameOwnerDetachedMPVPrepare: Bool {
        isUsingMPVEngine && !isLiveStream && playbackContentMode == .video
            && !isStandbyPrewarm && !DLNACastSessionManager.shared.isAirPlayRouteActive
    }
    private var allowsPlaybackRecoveryWithDetachedSurface: Bool {
        playbackContentMode == .audioOnly || isPictureInPictureActive || engine.isPictureInPictureActive
            || isExternalPlaybackActive
            || (continuesPlaybackInBackground
                && (isAppInBackgroundForNowPlaying || engine.isVideoSurfaceSuspendedForBackgroundPlayback
                    || currentApplicationState != .active))
    }
    private var hasPlaybackActivationAuthority: Bool {
        ActivePlaybackCoordinator.shared.isActive(self) || hasPendingSeamlessPlaybackHandoff
    }
    private var hasPendingSeamlessPlaybackHandoff: Bool {
        guard let source = seamlessPlaybackHandoffSource else { return false }
        return source !== self && !source.isTerminated
    }
    nonisolated static func allowsPlaybackInApplicationState(
        _ applicationState: UIApplication.State,
        playbackContentMode: PlayerPlaybackContentMode,
        isPictureInPictureActive: Bool,
        isExternalPlaybackActive: Bool,
        continuesPlaybackInBackground: Bool
    ) -> Bool {
        playbackContentMode == .audioOnly || applicationState == .active
            || isPictureInPictureActive || isExternalPlaybackActive
            || continuesPlaybackInBackground
    }
    private var allowsPlaybackInCurrentApplicationState: Bool {
        Self.allowsPlaybackInApplicationState(
            currentApplicationState,
            playbackContentMode: playbackContentMode,
            isPictureInPictureActive: isPictureInPictureActive || engine.isPictureInPictureActive,
            isExternalPlaybackActive: isExternalPlaybackActive,
            continuesPlaybackInBackground: continuesPlaybackInBackground)
    }
    private func markSurfaceLayoutRefreshed() {
        guard surfaceView != nil else { return }
        surfaceLayoutGeneration &+= 1
    }
    func playbackSnapshot() -> PlayerPlaybackSnapshot { engine.snapshot(durationHint: duration ?? durationHint) }
    func preferVideoRenditionInCurrentItem(_ variant: PlayVariant) -> Bool {
        guard streamSource.audioURL == variant.audioURL, streamSource.dynamicRange == variant.dynamicRange,
            Self.videoCodecFamily(streamSource.videoStream) == Self.videoCodecFamily(variant.videoStream),
            let videoURL = variant.videoURL, currentHLSVideoRenditionURLs.contains(videoURL),
            let bandwidth = variant.videoStream?.bandwidth ?? variant.bandwidth, bandwidth > 0 else { return false }
        let multiplier = PlaybackEnvironment.current.shouldPreferConservativePlayback ? 0.96 : 1.08
        engine.setPreferredPeakBitRate(Double(bandwidth) * multiplier)
        PlayerMetricsLog.record(.qualitySupplement, metricsID: metricsID, title: title,
            message: "manualInPlace q\(variant.quality) peak=\(Int((Double(bandwidth) * multiplier).rounded()))")
        return true
    }
    private var currentHLSVideoRenditionURLs: Set<URL> {
        var urls = Set<URL>()
        if let videoURL = streamSource.videoURL { urls.insert(videoURL) }
        streamSource.alternateVideoRenditions.forEach { urls.insert($0.videoURL) }
        return urls
    }
    private static func videoCodecFamily(_ stream: DASHStream?) -> String? {
        if let codecid = stream?.codecid {
            switch codecid {
            case 7: return "avc"
            case 12: return "hevc"
            case 13: return "av1"
            default: break
            }
        }
        let codec = (stream?.codecs ?? "").lowercased()
        if codec.contains("avc1") || codec.contains("avc3") { return "avc" }
        if codec.contains("hvc1") || codec.contains("hev1") || codec.contains("dvh1") || codec.contains("dvhe") {
            return "hevc"
        }
        if codec.contains("av01") { return "av1" }
        return nil
    }
    var hasPendingAppBackgroundRecovery: Bool {
        isAwaitingAppBackgroundSurfaceRecovery || isPlaybackStoppedForAppBackground
            || shouldResumePlaybackAfterAppBackground || isPictureInPictureActive
            || engine.isVideoSurfaceSuspendedForBackgroundPlayback || engine.needsMediaRecovery
    }

    nonisolated static func expectsForegroundLocalVideoDisplay(
        playbackContentMode: PlayerPlaybackContentMode,
        isAppInBackgroundForNowPlaying: Bool,
        isVideoSurfaceSuspendedForBackgroundPlayback: Bool,
        applicationState: UIApplication.State,
        isPictureInPictureActive: Bool,
        isExternalPlaybackActive: Bool,
        hasPendingSeamlessPlaybackHandoff: Bool,
        isSwappedToAVPlayerForMPVBackgroundPiP: Bool,
        isStandbyPrewarm: Bool
    ) -> Bool {
        guard playbackContentMode == .video else { return false }
        guard !isAppInBackgroundForNowPlaying,
            !isVideoSurfaceSuspendedForBackgroundPlayback,
            applicationState == .active
        else { return false }
        guard !isPictureInPictureActive,
            !isExternalPlaybackActive,
            !hasPendingSeamlessPlaybackHandoff,
            !isSwappedToAVPlayerForMPVBackgroundPiP,
            !isStandbyPrewarm
        else { return false }
        return true
    }

    var expectsForegroundLocalVideoDisplay: Bool {
        expectsForegroundLocalVideoDisplay(ignoringTemporaryApplicationState: false)
    }

    private func expectsForegroundLocalVideoDisplay(ignoringTemporaryApplicationState: Bool) -> Bool {
        Self.expectsForegroundLocalVideoDisplay(
            playbackContentMode: playbackContentMode,
            isAppInBackgroundForNowPlaying: !ignoringTemporaryApplicationState && isAppInBackgroundForNowPlaying,
            isVideoSurfaceSuspendedForBackgroundPlayback:
                !ignoringTemporaryApplicationState && engine.isVideoSurfaceSuspendedForBackgroundPlayback,
            applicationState: ignoringTemporaryApplicationState ? .active : currentApplicationState,
            isPictureInPictureActive: isPictureInPictureActive || engine.isPictureInPictureActive,
            isExternalPlaybackActive: isExternalPlaybackActive,
            hasPendingSeamlessPlaybackHandoff: hasPendingSeamlessPlaybackHandoff,
            isSwappedToAVPlayerForMPVBackgroundPiP: isSwappedToAVPlayerForMPVBackgroundPiP
                || standbyPiPHandoffTask != nil || standbyPiPReturnToMPVTask != nil
                || isHybridMiniPlayerHandoffTarget,
            isStandbyPrewarm: isStandbyPrewarm)
    }

    var allowsRecoveredPlaybackResume: Bool {
        wantsAutoplay && allowsPlaybackInCurrentApplicationState
    }

    private var canBypassStartupFirstFrameAudioSuppression: Bool {
        !expectsForegroundLocalVideoDisplay
            && allowsPlaybackInCurrentApplicationState
            && !isStandbyPrewarm
            && navigationAudioSuspension == nil
            && !hasPendingSeamlessPlaybackHandoff
            && !isUserSeeking
    }

    private func releaseStartupFirstFrameAudioSuppressionIfNeeded() {
        guard isSuppressingAudioForStartupFirstFrame else { return }
        guard !isStandbyPrewarm,
            navigationAudioSuspension == nil,
            !hasPendingSeamlessPlaybackHandoff,
            !isUserSeeking
        else { return }
        isSuppressingAudioForStartupFirstFrame = false
        engine.setTemporaryAudioSuppressed(false)
    }

    func recoverPlaybackAfterTransientInactive() {
        guard !isTerminated, ActivePlaybackCoordinator.shared.isActive(self) else { return }
        if timeObserver == nil { startTimeObserver() }
        if engine.isVideoSurfaceSuspendedForBackgroundPlayback {
            engine.restoreVideoSurfaceAfterBackgroundPlayback()
            if surfaceView != nil { refreshSurfaceLayout() }
        } else if surfaceView != nil, expectsForegroundLocalVideoDisplay, !engine.isCurrentVideoSurfaceHealthyForDisplay {
            engine.recoverSurfaceForSeekResume()
            refreshSurfaceLayout()
        }
        guard errorMessage == nil else { return }
        let restored = completeDeferredNavigationReturnIfPossible()
        if engine.needsMediaRecovery {
            rebuildMediaAfterPlaybackInterruption(allowsDetachedSurface: allowsPlaybackRecoveryWithDetachedSurface)
            return
        }
        guard engine.hasMedia else {
            if wantsAutoplay { prepareMediaAndPlay() }
            return
        }
        if !restored, wantsAutoplay, !isPlaying {
            startPreparedPlayback()
        }
    }

    func recoverPlaybackAfterAppResume() {
        defer { retainedPausedNativeForBackground = nil }
        guard !isTerminated else { return }
        setAppInBackgroundForNowPlaying(false)
        guard ActivePlaybackCoordinator.shared.isActive(self) else { return }
        if referenceAirPlayReturnPending,returnReferenceAirPlayToLocal(preservedIntent:wantsAutoplay || isPlaying){return}
        let hadPendingStandbyPiPGrace = standbyPiPBackgroundGraceTask != nil
        standbyPiPBackgroundGraceTask?.cancel()
        standbyPiPBackgroundGraceTask = nil
        if hadPendingStandbyPiPGrace {
            engine.restoreVideoSurfaceAfterBackgroundPlayback()
        }
        if needsRestoreMPVOnForeground, !isPictureInPictureActive,
            UIApplication.shared.applicationState != .background
        {
            scheduleReturnFromStandbyPiPToMPV(immediate: true)
            return
        }
        let baselineSurfaceGeneration = surfaceAttachmentGeneration
        if timeObserver == nil { startTimeObserver() }
        var needsActiveSurfaceRecovery = false
        if hasCurrentSurface(generation: baselineSurfaceGeneration) {
            if playbackContentMode == .video, !isPictureInPictureActive, !engine.isPictureInPictureActive,
                !isExternalPlaybackActive, !isStandbyPrewarm, !hasPendingSeamlessPlaybackHandoff,
                !isSwappedToAVPlayerForMPVBackgroundPiP, !isHybridMiniPlayerHandoffTarget
            {
                engine.recoverSurface()
                refreshSurfaceLayout()
            }
            if expectsForegroundLocalVideoDisplay, !engine.isCurrentVideoSurfaceHealthyForDisplay, wantsAutoplay {
                needsActiveSurfaceRecovery = true
                beginAppBackgroundSurfaceRecovery(at: currentTime)
                isBuffering = true
                playbackPhase = .recovering
            }
        }
        configurePictureInPictureIfNeeded()
        invalidatePictureInPicturePlaybackState()
        schedulePlaybackRecoveryWatchdog(reason: hasPresentedPlayback ? .stall : .firstFrame)
        guard errorMessage == nil else { return }
        if currentRetainedPausedNativeBackground != nil,
            lastFailureReason?.category == .externalAudioExhausted || engine.lastFailureReason?.category == .externalAudioExhausted {
            return
        }
        let restored = completeDeferredNavigationReturnIfPossible()
        if engine.needsMediaRecovery {
            rebuildMediaAfterPlaybackInterruption(allowsDetachedSurface: allowsPlaybackRecoveryWithDetachedSurface)
            return }
        guard engine.hasMedia else {
            if wantsAutoplay { prepareMediaAndPlay() }
            return }
        if wantsAutoplay {
            if !restored { startPreparedPlayback() }
            if needsActiveSurfaceRecovery {
                scheduleAppBackgroundResumeRecovery(from: currentTime)
            }
        } else {
            refreshPlaybackState()
        }
    }
    /// A user-paused native item is not a playback interrupted by backgrounding.
    /// Keep the same media owner and use only the mandatory surface/audio-session
    /// suspend; a genuine media failure still enters the existing recovery path.
    private var permitsRetainedPausedNativeBackground: Bool {
        !isTerminated && ActivePlaybackCoordinator.shared.isActive(self)
            && !audioInterruptionState.isActive && navigationAudioSuspension == nil
            && !isSurfaceMigrating && !isUserSeeking && scrubSeekTask == nil && liveScrubPreviewTask == nil
            && pendingUserSeekRevealTargetTime == nil
            && !isPictureInPictureActive && !engine.isPictureInPictureActive
            && !isCustomPictureInPictureStarting && !isSwappedToAVPlayerForMPVBackgroundPiP
            && !needsRestoreMPVOnForeground && standbyPiPHandoffTask == nil && standbyPiPReturnToMPVTask == nil
            && !isHybridMiniPlayerHandoffTarget && !isExternalPlaybackActive
            && !hasPendingSeamlessPlaybackHandoff && !isStandbyPrewarm
            && mediaPreparationTask == nil && !wantsAutoplay && !isPlaying
    }
    var shouldRetainPausedNativeBackgroundMedia: Bool {
        guard engine.canRetainPausedMediaAcrossAppBackground, permitsRetainedPausedNativeBackground,
            playbackContentMode == .video, !isLiveStream,
            !isPlaybackStoppedForAppBackground, !shouldResumePlaybackAfterAppBackground,
            hasPresentedPlayback, playbackPhase == .paused, !isPreparing,
            engine.hasMedia, !engine.needsMediaRecovery, errorMessage == nil
        else { return false }
        return !playbackSnapshot().isPlaying
    }
    private var currentRetainedPausedNativeBackground: RetainedPausedNativeBackground? {
        guard let retained = retainedPausedNativeForBackground,
            ObjectIdentifier(engine) == retained.engineID,
            mediaPreparationGeneration == retained.mediaGeneration,
            explicitPauseGeneration == retained.pauseGeneration,
            explicitSeekGeneration == retained.seekGeneration,
            permitsRetainedPausedNativeBackground else { return nil }
        return retained
    }
    var hasRetainedPausedNativeBackgroundSurface: Bool {
        currentRetainedPausedNativeBackground?.surfaceRestored == true && engine.hasMedia && !engine.needsMediaRecovery
            && errorMessage == nil
    }
    private func promoteFailedRetainedPausedNativeBackgroundIfNeeded() {
        guard currentApplicationState != .background,
            let retained = currentRetainedPausedNativeBackground,
            engine.needsMediaRecovery || !engine.hasMedia else { return }
        guard lastFailureReason?.category != .externalAudioExhausted,
            engine.lastFailureReason?.category != .externalAudioExhausted else { return }
        retainedPausedNativeForBackground = nil
        isPlaybackStoppedForAppBackground = true
        didPrepareStoppedAppBackgroundPlayback = false
        appBackgroundPlaybackRestoreTime = retained.restoreTime
        beginAppBackgroundSurfaceRecovery(at: retained.restoreTime)
        PlayerMetricsLog.record(.resumeDecision, metricsID: metricsID, title: title,
            message: "appBackgroundResume mode=retainedUserPause action=pausedMediaRecovery")
    }

    @discardableResult func pauseForAppBackground(pausesActivePictureInPicture: Bool = false) -> Bool {
        recoveryTestRunnerStorage?.cancel(reason: "播放页面离开或播放器停止", pausePlayback: false)
        manualResumeRecoveryTiming = nil
        #if DEBUG
            debugManualPauseStartedAt = nil
        #endif
        guard !isTerminated else { return false }
        // 系统全屏展示会让内嵌播放器视图消失，SwiftUI 生命周期会把这误判为
        // 应用退后台并暂停/回收渲染表面（真机黑屏根因）；仅在应用仍处前台活跃时忽略。
        // 真正熄屏/退后台时 applicationState != .active，必须走正常后台恢复链路。
        guard !Self.shouldIgnoreNativeFullscreenBackgroundPause(
            isNativeFullScreenPresented: isNativeFullScreenPresented,
            applicationState: currentApplicationState
        ) else { return false }
        guard ActivePlaybackCoordinator.shared.isActive(self) else { return false }
        isAppInBackgroundForNowPlaying = true
        rescheduleTimeObserverIfNeeded()
        syncPictureInPictureState()
        if isPictureInPictureActive, !pausesActivePictureInPicture {
            if canBypassStartupFirstFrameAudioSuppression { releaseStartupFirstFrameAudioSuppressionIfNeeded() }
            syncRemotePlaybackControls(forceNowPlayingTimeUpdate: true)
            return false
        }
        if isExternalPlaybackActive {
            if canBypassStartupFirstFrameAudioSuppression { releaseStartupFirstFrameAudioSuppressionIfNeeded() }
            engine.setBackgroundPlaybackEnabled(true)
            let now = CACurrentMediaTime()
            if now - lastBackgroundPlaybackNowPlayingSyncAt > 0.2 {
                lastBackgroundPlaybackNowPlayingSyncAt = now
                syncRemotePlaybackControls(forceNowPlayingTimeUpdate: true)
            }
            return false
        }
        // A watchdog failure may have already released every media object.
        // The standard background pause can then return without pausing, even
        // though the logical resume is awaiting retry. Retire that exact
        // failed token only for a confirmed background transition and no
        // actual playback; active PiP/external modes above are untouched.
        if currentApplicationState == .background, let token = streamSource.resumeMeasurement,
           errorMessage != nil, !wantsAutoplay, !isPlaying, !isPreparing, !playbackSnapshot().isPlaying {
            StartupTapMeasurementLedger.shared.invalidateResumeMeasurement(token,reason:"background",onlyIfAwaitingRetry:true)
        }
        if continuesPlaybackInBackground {
            if canBypassStartupFirstFrameAudioSuppression { releaseStartupFirstFrameAudioSuppressionIfNeeded() }
            // Audio-only playback and opted-in recorded-video playback stay active.
            // Detach video presentation sinks immediately unless auto-inline PiP will
            // handle backgrounding, so AVPlayer keeps audio running without stalling.
            engine.setBackgroundPlaybackEnabled(true)
            let allowsAutoInlineSystemPictureInPicture =
                engine.canHandOffToSystemPictureInPicture
                && isPictureInPictureEnabled && allowsAutomaticPictureInPictureFromInline
                && AVPictureInPictureController.isPictureInPictureSupported()
            if !allowsAutoInlineSystemPictureInPicture { engine.suspendVideoSurfaceForBackgroundPlayback() }
            let now = CACurrentMediaTime()
            if now - lastBackgroundPlaybackNowPlayingSyncAt > 0.2 {
                lastBackgroundPlaybackNowPlayingSyncAt = now
                syncRemotePlaybackControls(forceNowPlayingTimeUpdate: true)
            }
            return false
        }
        if standbyPiPArmTask != nil {
            syncStandbyPictureInPictureAnchorIfNeeded()
        }
        if !isPictureInPictureActive,
            !continuesPlaybackInBackground,
            !engine.canHandOffToSystemPictureInPicture,
            isPictureInPictureEnabled,
            allowsAutomaticPictureInPictureFromInline,
            standbyPiPAnchor?.isPrepared == true,
            standbyPiPAnchor?.desiredPlaying == true
        {
            engine.suspendVideoSurfaceForBackgroundPlayback()
            if standbyPiPBackgroundGraceTask == nil {
                standbyPiPBackgroundGraceTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 450_000_000)
                    guard let self, !Task.isCancelled, !self.isTerminated else { return }
                    self.standbyPiPBackgroundGraceTask = nil
                    guard !self.isPictureInPictureActive,
                        !self.isCustomPictureInPictureStarting,
                        !self.isSwappedToAVPlayerForMPVBackgroundPiP,
                        UIApplication.shared.applicationState == .background
                    else { return }
                    self.standbyPiPAnchor?.setPlaying(false)
                    _ = self.performStandardAppBackgroundPause()
                }
            }
            return false
        }
        return performStandardAppBackgroundPause()
    }
    private func performStandardAppBackgroundPause() -> Bool {
        #if DEBUG
            engine.debugRecoveryEvent("sessionEnded", fields: ["reason": "systemTransition"])
        #endif
        // Retain the paused-recovery path if recorded-video background audio is disabled.
        if !isLiveStream {
            if isPlaybackStoppedForAppBackground {
                didPrepareStoppedAppBackgroundPlayback = false
                cancelAppBackgroundResumeRecovery()
                beginAppBackgroundSurfaceRecovery(at: appBackgroundPlaybackRestoreTime ?? currentTime)
                return true
            }
            // The session coordinator and view host may both receive the same
            // background transition. Do not reclassify a retained item on the
            // second notification, even if it failed while backgrounded.
            if let retained = currentRetainedPausedNativeBackground {
                if retained.surfaceRestored {
                    // Foreground was delivered to the session but not consumed by
                    // the view host. A new background must suspend output again.
                    retainedPausedNativeForBackground?.surfaceRestored = false
                    if engine.hasMedia, !engine.needsMediaRecovery, errorMessage == nil {
                        engine.pauseForAppBackground()
                    }
                }
                return true
            }
            retainedPausedNativeForBackground = nil
            if shouldRetainPausedNativeBackgroundMedia {
                let snapshotTime = playbackSnapshot().currentTime ?? currentTime
                let target = snapshotTime.isFinite ? max(snapshotTime, 0) : (currentTime.isFinite ? max(currentTime, 0) : 0)
                retainedPausedNativeForBackground = RetainedPausedNativeBackground(
                    engineID: ObjectIdentifier(engine), mediaGeneration: mediaPreparationGeneration,
                    pauseGeneration: explicitPauseGeneration, seekGeneration: explicitSeekGeneration,
                    restoreTime: target)
                didPrepareStoppedAppBackgroundPlayback = false
                appBackgroundPlaybackRestoreTime = nil
                cancelAppBackgroundResumeRecovery()
                cancelAppBackgroundSurfaceRecovery()
                engine.pauseForAppBackground()
                PlayerMetricsLog.record(.resumeDecision, metricsID: metricsID, title: title,
                    message: "appBackgroundStop mode=retainedUserPause action=surfaceOnly networkGeneration=\(NetworkPathSnapshot.shared.networkGeneration)")
                // The lifecycle host retains the existing frame snapshot, but
                // must not enter its interrupted-playback seek/rebuild ladder.
                return true
            }
            let snapshot = playbackSnapshot()
            let shouldStop = wantsAutoplay || isPlaying || isPreparing || snapshot.isPlaying || engine.hasMedia
            guard shouldStop else {
                appBackgroundPlaybackRestoreTime = nil
                cancelAppBackgroundSurfaceRecovery()
                return false
            }
            let snapshotTime = snapshot.currentTime ?? currentTime
            let restoreTime = snapshotTime.isFinite ? max(snapshotTime, 0) : nil
            isPlaybackStoppedForAppBackground = true
            didPrepareStoppedAppBackgroundPlayback = false
            appBackgroundPlaybackRestoreTime = restoreTime
            beginAppBackgroundSurfaceRecovery(at: restoreTime)
            pause(retainingAppBackgroundResumeIntent: false, usesAppBackgroundPause: true,
                preservesAppBackgroundSurfaceRecovery: true)
            PlayerMetricsLog.record(.resumeDecision, metricsID: metricsID, title: title, message:
                    "appBackgroundStop mode=manual time=\(String(format: "%.2fs", restoreTime ?? currentTime)) appState=\(UIApplication.shared.applicationState.rawValue)"
            )
            return true
        }
        if shouldResumePlaybackAfterAppBackground {
            let snapshot = playbackSnapshot()
            if wantsAutoplay || isPlaying || snapshot.isPlaying { pause(retainingAppBackgroundResumeIntent: true) }
            return true
        }
        let snapshot = playbackSnapshot()
        let shouldResume = wantsAutoplay || isPlaying || snapshot.isPlaying
        guard shouldResume else {
            appBackgroundPlaybackRestoreTime = nil
            cancelAppBackgroundSurfaceRecovery()
            return false
        }
        let snapshotTime = snapshot.currentTime ?? currentTime
        let restoreTime = snapshotTime.isFinite ? max(snapshotTime, 0) : nil
        appBackgroundPlaybackRestoreTime = restoreTime
        beginAppBackgroundSurfaceRecovery(at: restoreTime)
        shouldResumePlaybackAfterAppBackground = true
        pause(retainingAppBackgroundResumeIntent: true)
        return true
    }
    nonisolated static func shouldIgnoreNativeFullscreenBackgroundPause(
        isNativeFullScreenPresented: Bool,
        applicationState: UIApplication.State
    ) -> Bool {
        isNativeFullScreenPresented && applicationState == .active
    }
    func restoreVideoSurfaceForAppForegroundIfNeeded() {
        guard !isTerminated else { return }
        setAppInBackgroundForNowPlaying(false)
        if referenceAirPlayReturnPending,returnReferenceAirPlayToLocal(preservedIntent:wantsAutoplay || isPlaying){return}
        let hadPendingStandbyPiPGrace = standbyPiPBackgroundGraceTask != nil
        standbyPiPBackgroundGraceTask?.cancel()
        standbyPiPBackgroundGraceTask = nil
        if needsRestoreMPVOnForeground, !isPictureInPictureActive,
            UIApplication.shared.applicationState != .background
        {
            scheduleReturnFromStandbyPiPToMPV(immediate: true)
            return
        }
        let retained = currentRetainedPausedNativeBackground
        if retained == nil { retainedPausedNativeForBackground = nil }
        let needsForegroundSurfaceRestore = continuesPlaybackInBackground
            || hadPendingStandbyPiPGrace
            || retained?.surfaceRestored == false
            || engine.isVideoSurfaceSuspendedForBackgroundPlayback
        if needsForegroundSurfaceRestore {
            engine.restoreVideoSurfaceAfterBackgroundPlayback()
            if surfaceView != nil { refreshSurfaceLayout() }
            if currentRetainedPausedNativeBackground != nil {
                retainedPausedNativeForBackground?.surfaceRestored = true
            }
            if hasRetainedPausedNativeBackgroundSurface, !continuesPlaybackInBackground, !hadPendingStandbyPiPGrace {
                PlayerMetricsLog.record(.resumeDecision, metricsID: metricsID, title: title,
                    message: "appBackgroundResume mode=retainedUserPause action=surfaceOnly networkGeneration=\(NetworkPathSnapshot.shared.networkGeneration)")
            }
        }
        promoteFailedRetainedPausedNativeBackgroundIfNeeded()
        if completeDeferredNavigationReturnIfPossible(), !engine.hasMedia, wantsAutoplay {
            prepareMediaAndPlay()
        }
    }
    @discardableResult func prepareStoppedPlaybackAfterAppBackgroundIfNeeded() -> Bool {
        // An engine failure can arrive between foreground surface restoration
        // and the host's asynchronous stopped-recovery decision.
        promoteFailedRetainedPausedNativeBackgroundIfNeeded()
        guard isPlaybackStoppedForAppBackground,
            lastFailureReason?.category != .externalAudioExhausted else { return false }
        setAppInBackgroundForNowPlaying(false)
        guard !isTerminated, ActivePlaybackCoordinator.shared.isActive(self) else { return false }
        syncPictureInPictureState()
        guard !isPictureInPictureActive else { return false }
        guard !didPrepareStoppedAppBackgroundPlayback else { return true }
        didPrepareStoppedAppBackgroundPlayback = true
        if timeObserver == nil { startTimeObserver() }
        let restoreTime = max(
            appBackgroundPlaybackRestoreTime ?? engine.snapshot(durationHint: durationHint).currentTime ?? currentTime,
            0)
        if restoreTime > 0.25 { updatePlaybackTime(restoreTime, force: true, countsAsNaturalPlayback: false) }
        guard !engine.needsMediaRecovery, engine.hasMedia else {
            PlayerMetricsLog.record(.playbackRecovery, metricsID: metricsID, title: title, message:
                    "stage=foregroundPausedMediaRebuild status=started target=\(String(format: "%.2fs", restoreTime))")
            rebuildMediaAfterPlaybackInterruption()
            return true
        }
        if engine.isVideoSurfaceSuspendedForBackgroundPlayback {
            engine.restoreVideoSurfaceAfterBackgroundPlayback()
        }
        let didRefreshVideoOutput = engine.refreshVideoOutputForPlaybackRecovery()
        let restoredTime = engine.seek(toTime: restoreTime) ?? restoreTime
        let didWarmPausedPlayback = engine.warmPausedPlaybackForRecovery()
        refreshSurfaceLayout()
        // Keep the existing AVPlayerItem and its buffered ranges whenever the
        // engine can refresh or preroll it. Replacing the item here discards the
        // useful media that survived a short lock and moves all startup work to
        // the user's later play tap.
        if !didRefreshVideoOutput, !didWarmPausedPlayback {
            guard let rebuiltTime = engine.rebuildPlayerItemForPlaybackRecovery(at: restoreTime) else {
                PlayerMetricsLog.record(.playbackRecovery, metricsID: metricsID, title: title, message:
                        "stage=foregroundPausedMediaRebuild status=started reason=warm-unavailable target=\(String(format: "%.2fs", restoreTime))"
                )
                rebuildMediaAfterPlaybackInterruption()
                return true
            }
            appBackgroundSurfaceRecoveryBaselineTime = rebuiltTime
            resetAppBackgroundSurfaceRecoverySamples()
            updatePlaybackTime(rebuiltTime, force: true, countsAsNaturalPlayback: false)
            _ = engine.warmPausedPlaybackForRecovery()
            refreshSurfaceLayout()
            schedulePausedAppBackgroundSurfaceRecoveryWatchdog(at: rebuiltTime)
            PlayerMetricsLog.record(.playbackRecovery, metricsID: metricsID, title: title, message:
                    "stage=foregroundPausedPlayerItem status=fallback bridge=reused target=\(String(format: "%.2fs", rebuiltTime))"
            )
            return true
        }
        appBackgroundSurfaceRecoveryBaselineTime = restoredTime
        resetAppBackgroundSurfaceRecoverySamples()
        updatePlaybackTime(restoredTime, force: true, countsAsNaturalPlayback: false)
        schedulePausedAppBackgroundSurfaceRecoveryWatchdog(at: restoredTime)
        PlayerMetricsLog.record(.playbackRecovery, metricsID: metricsID, title: title, message:
                "stage=foregroundPausedWarm status=ready item=retained output=\(didRefreshVideoOutput ? "refreshed" : "unchanged") preroll=\(didWarmPausedPlayback ? "started" : "unavailable") target=\(String(format: "%.2fs", restoredTime))"
        )
        return true
    }
    @discardableResult func resumePlaybackAfterAppBackgroundIfNeeded() -> Bool {
        guard shouldResumePlaybackAfterAppBackground else { return false }
        setAppInBackgroundForNowPlaying(false)
        shouldResumePlaybackAfterAppBackground = false
        if !isTerminated, ActivePlaybackCoordinator.shared.isActive(self) { syncPictureInPictureState() }
        guard !isTerminated, ActivePlaybackCoordinator.shared.isActive(self), !isPictureInPictureActive,
            errorMessage == nil else {
            cancelAppBackgroundSurfaceRecovery()
            return false
        }
        let restoreTime = max(
            appBackgroundPlaybackRestoreTime ?? engine.snapshot(durationHint: durationHint).currentTime ?? currentTime,
            0)
        appBackgroundPlaybackRestoreTime = nil
        if restoreTime > 0.25 { updatePlaybackTime(restoreTime, force: true, countsAsNaturalPlayback: false) }
        wantsAutoplay = true
        if timeObserver == nil { startTimeObserver() }
        if engine.needsMediaRecovery {
            rebuildMediaAfterPlaybackInterruption()
            return true
        }
        guard engine.hasMedia else {
            prepareMediaAndPlay()
            return true
        }
        // A long lock can suspend the decoder while the AVPlayerItem remains ready.
        // Rebind the layer and seek back to the current frame before resuming, which
        // makes AVPlayer request a fresh drawable without changing the media source.
        engine.recoverSurface()
        refreshSurfaceLayout()
        if restoreTime > 0.25, let restoredTime = engine.seek(toTime: restoreTime) {
            updatePlaybackTime(restoredTime, force: true, countsAsNaturalPlayback: false)
        }
        startPreparedPlayback()
        scheduleAppBackgroundResumeRecovery(from: restoreTime)
        PlayerMetricsLog.record(.resumeDecision, metricsID: metricsID, title: title,
            message: "appBackgroundResume surface=rebound time=\(String(format: "%.2fs", restoreTime))")
        return true
    }
    func isAppBackgroundSurfaceRecoveryReadyForReveal() -> Bool {
        guard isAwaitingAppBackgroundSurfaceRecovery else { return isCurrentPlaybackSurfaceReadyForDisplay }
        guard expectsForegroundLocalVideoDisplay else {
            resetAppBackgroundSurfaceRecoverySamples()
            return false
        }
        guard !isTerminated, ActivePlaybackCoordinator.shared.isActive(self), engine.hasMedia, errorMessage == nil,
            surfaceView != nil, let renderedTime = engine.currentRenderedVideoTime(), renderedTime.isFinite else {
            resetAppBackgroundSurfaceRecoverySamples()
            return false
        }
        let baseline = appBackgroundSurfaceRecoveryBaselineTime ?? currentTime
        guard renderedTime >= max(baseline - 0.5, 0) else {
            resetAppBackgroundSurfaceRecoverySamples()
            return false
        }
        if let previousRenderedTime = appBackgroundSurfaceRecoveryLastRenderedTime,
            renderedTime > previousRenderedTime + 0.008 {
            appBackgroundSurfaceRecoveryStableSampleCount += 1
        } else if appBackgroundSurfaceRecoveryLastRenderedTime == nil {
            appBackgroundSurfaceRecoveryStableSampleCount = 1
        }
        appBackgroundSurfaceRecoveryLastRenderedTime = renderedTime
        return appBackgroundSurfaceRecoveryStableSampleCount >= 2
    }
    func isStoppedAppBackgroundSurfaceRecoveryReadyForReveal() -> Bool {
        guard isAwaitingAppBackgroundSurfaceRecovery else { return isCurrentPlaybackSurfaceReadyForDisplay }
        guard !isTerminated, ActivePlaybackCoordinator.shared.isActive(self), engine.hasMedia, errorMessage == nil,
            surfaceView != nil else { return false }
        if makeCurrentVisibleSurfaceTransitionSnapshot() != nil { return true }
        guard let renderedTime = engine.currentRenderedVideoTime(), renderedTime.isFinite else { return false }
        let baseline = appBackgroundSurfaceRecoveryBaselineTime ?? currentTime
        return renderedTime >= max(baseline - 0.5, 0)
    }
    func finishAppBackgroundSurfaceRecoveryReveal() {
        guard isAwaitingAppBackgroundSurfaceRecovery else { return }
        isAwaitingAppBackgroundSurfaceRecovery = false
        appBackgroundSurfaceRecoveryBaselineTime = nil
        resetAppBackgroundSurfaceRecoverySamples()
        guard !isTerminated, surfaceView != nil else { return }
        isCurrentPlaybackSurfaceReadyForDisplay = true
        isPlaybackSurfaceReady = true
        isPreparing = false
        isBuffering = false
        playbackPhase = wantsAutoplay ? .playing : (engine.hasMedia ? .paused : .idle)
        PlayerMetricsLog.record(
            .resumeDecision, metricsID: metricsID, title: title, message: "appBackgroundResume surface=visible")
    }
    func cancelAppBackgroundSurfaceRecovery() {
        isAwaitingAppBackgroundSurfaceRecovery = false
        appBackgroundSurfaceRecoveryBaselineTime = nil
        resetAppBackgroundSurfaceRecoverySamples()
    }
    private func beginAppBackgroundSurfaceRecovery(at baselineTime: TimeInterval?) {
        isAwaitingAppBackgroundSurfaceRecovery = hasPresentedPlayback
        appBackgroundSurfaceRecoveryBaselineTime = baselineTime
        resetAppBackgroundSurfaceRecoverySamples()
        if isAwaitingAppBackgroundSurfaceRecovery { isCurrentPlaybackSurfaceReadyForDisplay = false }
    }
    private func resetAppBackgroundSurfaceRecoverySamples() {
        appBackgroundSurfaceRecoveryLastRenderedTime = nil
        appBackgroundSurfaceRecoveryStableSampleCount = 0
    }
    private func resetPlaybackRecoveryWaitTracking() {
        preFileLoadWaitStartedAt = nil
        externalAudioWaitStartedAt = nil
        pausedForCacheDeferralStartedAt = nil
        lastDeferredWatchdogLogReason = nil
        didRearmAfterGateExit = false
        failedAttemptFenceActive = false
        deferredOfflineRecoveryReason = nil
    }
    var isLocalOfflineStreamSource: Bool {
        streamSource.videoURL?.isFileURL == true || streamSource.audioURL?.isFileURL == true
    }
    private func schedulePlaybackRecoveryWatchdog(reason: PlaybackRecoveryWatchdogReason, overrideDelay: UInt64? = nil) {
        guard !isTerminated, wantsAutoplay, engine.hasMedia, errorMessage == nil,
            ActivePlaybackCoordinator.shared.isActive(self) else { return }
        if reason == .firstFrame, hasPresentedPlayback { return }
        if !isLocalOfflineStreamSource, NetworkPathSnapshot.shared.networkUnavailable == true {
            isNetworkOfflineForPlayback = true
            deferredOfflineRecoveryReason = reason
            playbackRecoveryWatchdogTask?.cancel()
            playbackRecoveryWatchdogTask = nil
            PlayerMetricsLog.record(
                .playbackRecovery, metricsID: metricsID, title: title,
                message: "stage=watchdogFrozenOffline reason=\(reason.logTitle) attempt=\(recoveryAttemptCount)")
            return
        }
        playbackRecoveryWatchdogTask?.cancel()
        let baselineTime = engine.snapshot(durationHint: durationHint).currentTime ?? currentTime
        let baselineAttempt = recoveryAttemptCount
        let baselineMediaPreparationGeneration = mediaPreparationGeneration
        let baselineSurfaceGeneration = surfaceAttachmentGeneration
        let initialWatchdogReason: PlaybackRecoveryWatchdogReason =
            (reason == .firstFrame && !expectsForegroundLocalVideoDisplay) ? .stall : reason
        #if DEBUG
            let delay =
                overrideDelay ?? debugPlaybackRecoveryWatchdogDelayOverride
                ?? initialWatchdogReason.delay(for: streamSource.dynamicRange)
        #else
            let delay = overrideDelay ?? initialWatchdogReason.delay(for: streamSource.dynamicRange)
        #endif
        playbackRecoveryWatchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard let self, !Task.isCancelled, !self.isTerminated, self.wantsAutoplay, self.engine.hasMedia,
                self.errorMessage == nil, self.mediaPreparationGeneration == baselineMediaPreparationGeneration,
                (self.allowsPlaybackRecoveryWithDetachedSurface
                    || self.hasCurrentSurface(generation: baselineSurfaceGeneration)),
                ActivePlaybackCoordinator.shared.isActive(self) else { return }
            let resolvedReason: PlaybackRecoveryWatchdogReason
            switch reason {
            case .firstFrame:
                guard !self.hasPresentedPlayback else { return }
                if self.expectsForegroundLocalVideoDisplay {
                    resolvedReason = .firstFrame
                } else {
                    let needsMediaRebuild = self.engine.needsMediaRecovery
                    let snapshotTime =
                        self.engine.snapshot(durationHint: self.durationHint).currentTime ?? self.currentTime
                    guard needsMediaRebuild || abs(snapshotTime - baselineTime) < 0.25 else { return }
                    resolvedReason = .stall
                }
            case .stall:
                let surfaceUnhealthy =
                    self.expectsForegroundLocalVideoDisplay && !self.engine.isCurrentVideoSurfaceHealthyForDisplay
                let needsMediaRebuild = self.engine.needsMediaRecovery
                guard self.isBuffering || self.playbackPhase == .recovering
                    || (!self.hasPresentedPlayback && self.playbackPhase == .waitingForFirstFrame)
                    || surfaceUnhealthy || needsMediaRebuild
                else { return }
                let snapshotTime = self.engine.snapshot(durationHint: self.durationHint).currentTime ?? self.currentTime
                guard surfaceUnhealthy || needsMediaRebuild || abs(snapshotTime - baselineTime) < 0.25 else { return }
                resolvedReason = .stall
            }
            guard self.recoveryAttemptCount == baselineAttempt else { return }
            let waitState = self.engine.startupWaitState
            let now = CACurrentMediaTime()
            if (waitState.reason == .preFileLoad || waitState.reason == .initialExternalAudioOpen), self.preFileLoadWaitStartedAt == nil {
                self.preFileLoadWaitStartedAt = now
            } else if waitState.reason == .externalAudio, self.externalAudioWaitStartedAt == nil {
                self.externalAudioWaitStartedAt = now
            } else if waitState.reason == .pausedForCache, self.pausedForCacheDeferralStartedAt == nil {
                self.pausedForCacheDeferralStartedAt = now
            }
            let isSurfaceHealthy =
                !self.expectsForegroundLocalVideoDisplay || self.engine.isCurrentVideoSurfaceHealthyForDisplay
            if !self.engine.needsMediaRecovery {
                switch PlaybackRecoveryWatchdogPolicy.decision(
                    reason: resolvedReason,
                    wantsAutoplay: self.wantsAutoplay,
                    hasPresentedPlayback: self.hasPresentedPlayback,
                    waitState: waitState,
                    isSurfaceHealthy: isSurfaceHealthy,
                    now: now,
                    preFileLoadWaitStartedAt: self.preFileLoadWaitStartedAt,
                    externalAudioWaitStartedAt: self.externalAudioWaitStartedAt,
                    pausedForCacheDeferralStartedAt: self.pausedForCacheDeferralStartedAt,
                    wasDeferredForWaitGate: self.lastDeferredWatchdogLogReason != nil,
                    didRearmAfterGateExit: self.didRearmAfterGateExit
                ) {
                case .skip:
                    self.playbackRecoveryWatchdogTask = nil
                    return
                case let .deferCheck(nextDelay, deferReason):
                    if self.lastDeferredWatchdogLogReason != deferReason {
                        self.lastDeferredWatchdogLogReason = deferReason
                        PlayerMetricsLog.record(
                            .playbackRecovery,
                            metricsID: self.metricsID,
                            title: self.title,
                            message: "stage=watchdogDeferred reason=\(deferReason) recoveryAction=none attempt=\(self.recoveryAttemptCount) generation=\(baselineMediaPreparationGeneration)")
                    }
                    self.schedulePlaybackRecoveryWatchdog(reason: resolvedReason, overrideDelay: nextDelay)
                    return
                case let .rearmNormalWatchdog(rearmReason):
                    self.didRearmAfterGateExit = true
                    self.lastDeferredWatchdogLogReason = nil
                    PlayerMetricsLog.record(
                        .playbackRecovery,
                        metricsID: self.metricsID,
                        title: self.title,
                        message: "stage=watchdogRearmed reason=\(rearmReason) recoveryAction=none attempt=\(self.recoveryAttemptCount) generation=\(baselineMediaPreparationGeneration)")
                    // Re-arm once with the normal reason-specific SDR/HDR watchdog delay so
                    // post-unpause decode/present has its full window before any recoverSurface().
                    self.schedulePlaybackRecoveryWatchdog(reason: resolvedReason)
                    return
                case .proceed:
                    self.lastDeferredWatchdogLogReason = nil
                }
            }
            if !self.isLocalOfflineStreamSource, NetworkPathSnapshot.shared.networkUnavailable == true {
                self.isNetworkOfflineForPlayback = true
                self.deferredOfflineRecoveryReason = resolvedReason
                self.playbackRecoveryWatchdogTask = nil
                return
            }
            self.performPlaybackRecovery(
                reason: resolvedReason, baselineTime: baselineTime, surfaceGeneration: baselineSurfaceGeneration)
        }
    }
    private func awaitAppBackgroundRecoveryStep(
        delay: UInt64, recoveryGeneration: Int, mediaGeneration: Int, surfaceGeneration: Int) async -> Bool {
        try? await Task.sleep(nanoseconds: delay)
        guard !Task.isCancelled, canContinueAppBackgroundResumeRecovery(
                mediaPreparationGeneration: mediaGeneration, surfaceGeneration: surfaceGeneration) else {
            clearAppBackgroundResumeRecoveryTaskIfCurrent(generation: recoveryGeneration)
            return false
        }
        return true
    }
    private func resumeEngineForRecovery(surfaceGeneration: Int) {
        guard canActivatePlayback(generation: surfaceGeneration) else { return }
        engine.play()
        engine.setPlaybackRate(playbackRate.rawValue)
    }
    private func isBackgroundRecoveryStillStalled(near targetTime: TimeInterval, recoveryGeneration: Int) -> Bool {
        if isAppBackgroundSurfaceRecoveryReadyForReveal() {
            finishAppBackgroundSurfaceRecoveryReveal()
            clearAppBackgroundResumeRecoveryTaskIfCurrent(generation: recoveryGeneration)
            return false
        }
        let playbackTime = engine.snapshot(durationHint: durationHint).currentTime ?? currentTime
        guard isAwaitingAppBackgroundSurfaceRecovery || abs(playbackTime - targetTime) < 0.25 else {
            clearAppBackgroundResumeRecoveryTaskIfCurrent(generation: recoveryGeneration)
            return false
        }
        return true
    }
    private func scheduleAppBackgroundResumeRecovery(from baselineTime: TimeInterval) {
        cancelAppBackgroundResumeRecovery()
        let recoveryGen = appBackgroundResumeRecoveryGeneration
        let mediaGen = mediaPreparationGeneration
        let surfaceGen = surfaceAttachmentGeneration
        appBackgroundResumeRecoveryTask = Task { @MainActor [weak self] in
            guard let self, await self.awaitAppBackgroundRecoveryStep(
                    delay: self.appBackgroundResumeRecoveryDelayNanoseconds, recoveryGeneration: recoveryGen,
                    mediaGeneration: mediaGen, surfaceGeneration: surfaceGen),
                self.isBackgroundRecoveryStillStalled(near: baselineTime, recoveryGeneration: recoveryGen)
            else { return }
            let didRefresh = self.engine.refreshVideoOutputForPlaybackRecovery()
            self.resetAppBackgroundSurfaceRecoverySamples()
            self.refreshSurfaceLayout()
            if baselineTime > 0.25, let restoredTime = self.engine.seek(toTime: baselineTime) {
                self.updatePlaybackTime(restoredTime, force: true, countsAsNaturalPlayback: false)
            }
            self.resumeEngineForRecovery(surfaceGeneration: surfaceGen)
            PlayerMetricsLog.record(.playbackRecovery, metricsID: self.metricsID, title: self.title, message:
                    "stage=videoOutputRefresh status=\(didRefresh ? "applied" : "unavailable") reason=app-background-resume baseline=\(String(format: "%.2fs", baselineTime))"
            )
            guard await self.awaitAppBackgroundRecoveryStep(
                    delay: self.appBackgroundVideoOutputRecoveryGraceDelayNanoseconds, recoveryGeneration: recoveryGen,
                    mediaGeneration: mediaGen, surfaceGeneration: surfaceGen),
                self.isBackgroundRecoveryStillStalled(near: baselineTime, recoveryGeneration: recoveryGen)
            else { return }
            guard let restoredTime = self.engine.rebuildPlayerItemForPlaybackRecovery(at: baselineTime) else {
                self.startFullAppBackgroundMediaRebuild(
                    reason: "player-item-unavailable", baselineTime: baselineTime, recoveryGeneration: recoveryGen)
                return }
            self.appBackgroundSurfaceRecoveryBaselineTime = restoredTime
            self.resetAppBackgroundSurfaceRecoverySamples()
            self.updatePlaybackTime(restoredTime, force: true, countsAsNaturalPlayback: false)
            self.refreshSurfaceLayout()
            self.resumeEngineForRecovery(surfaceGeneration: surfaceGen)
            PlayerMetricsLog.record(.playbackRecovery, metricsID: self.metricsID, title: self.title, message:
                    "stage=playerItemRebuild status=applied bridge=reused target=\(String(format: "%.2fs", restoredTime))"
            )
            guard await self.awaitAppBackgroundRecoveryStep(
                    delay: self.appBackgroundPlayerItemRecoveryGraceDelayNanoseconds, recoveryGeneration: recoveryGen,
                    mediaGeneration: mediaGen, surfaceGeneration: surfaceGen),
                self.isBackgroundRecoveryStillStalled(near: restoredTime, recoveryGeneration: recoveryGen)
            else { return }
            self.startFullAppBackgroundMediaRebuild(
                reason: "player-item-no-frame", baselineTime: restoredTime, recoveryGeneration: recoveryGen)
        }
    }
    private func schedulePausedAppBackgroundSurfaceRecoveryWatchdog(at restoreTime: TimeInterval) {
        cancelAppBackgroundResumeRecovery()
        let recoveryGen = appBackgroundResumeRecoveryGeneration
        let mediaGen = mediaPreparationGeneration
        let surfaceGen = surfaceAttachmentGeneration
        appBackgroundResumeRecoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self, !Task.isCancelled,
                self.appBackgroundResumeRecoveryGeneration == recoveryGen,
                !self.isTerminated,
                self.isPlaybackStoppedForAppBackground,
                self.isAwaitingAppBackgroundSurfaceRecovery,
                self.errorMessage == nil,
                self.mediaPreparationGeneration == mediaGen,
                self.hasCurrentSurface(generation: surfaceGen),
                ActivePlaybackCoordinator.shared.isActive(self)
            else { return }
            self.clearAppBackgroundResumeRecoveryTaskIfCurrent(generation: recoveryGen)
            guard !self.isStoppedAppBackgroundSurfaceRecoveryReadyForReveal() else { return }
            PlayerMetricsLog.record(.playbackRecovery, metricsID: self.metricsID, title: self.title, message:
                    "stage=foregroundPausedMediaRebuild status=started reason=surface-stalled-black target=\(String(format: "%.2fs", restoreTime))")
            PlayerMetricsLog.recordReleaseTerminalDiagnostic(
                event: "foregroundSurfaceWatchdog",
                metricsID: self.metricsID,
                message: "stage=foregroundPausedMediaRebuild reason=surface-stalled-black target=\(String(format: "%.2fs", restoreTime))")
            self.rebuildMediaAfterPlaybackInterruption()
        }
    }
    private func scheduleStoppedAppBackgroundResumeRecovery(from baselineTime: TimeInterval) {
        cancelAppBackgroundResumeRecovery()
        playbackRecoveryWatchdogTask?.cancel()
        playbackRecoveryWatchdogTask = nil
        let recoveryGen = appBackgroundResumeRecoveryGeneration
        let mediaGen = mediaPreparationGeneration
        let surfaceGen = surfaceAttachmentGeneration
        let isHDR = streamSource.dynamicRange.isHDR
        let refreshDelay = isHDR ? 1_400_000_000 : stoppedAppBackgroundRefreshDelayNanoseconds
        let itemDelay = isHDR ? 1_800_000_000 : stoppedAppBackgroundPlayerItemDelayNanoseconds
        let mediaDelay = isHDR ? 2_400_000_000 : stoppedAppBackgroundMediaRebuildDelayNanoseconds
        appBackgroundResumeRecoveryTask = Task { @MainActor [weak self] in
            guard let self, await self.awaitAppBackgroundRecoveryStep(
                    delay: refreshDelay, recoveryGeneration: recoveryGen, mediaGeneration: mediaGen,
                    surfaceGeneration: surfaceGen),
                !self.finishStoppedBackgroundResumeIfAdvanced(from: baselineTime, generation: recoveryGen)
            else { return }
            let didRefresh = self.engine.refreshVideoOutputForPlaybackRecovery()
            self.refreshSurfaceLayout()
            if baselineTime > 0.25, let restoredTime = self.engine.seek(toTime: baselineTime) {
                self.updatePlaybackTime(restoredTime, force: true, countsAsNaturalPlayback: false)
            }
            self.resumeEngineForRecovery(surfaceGeneration: surfaceGen)
            PlayerMetricsLog.record(.playbackRecovery, metricsID: self.metricsID, title: self.title, message:
                    "stage=manualResumeVideoOutput status=\(didRefresh ? "applied" : "unavailable") baseline=\(String(format: "%.2fs", baselineTime))"
            )
            guard await self.awaitAppBackgroundRecoveryStep(
                    delay: itemDelay, recoveryGeneration: recoveryGen, mediaGeneration: mediaGen,
                    surfaceGeneration: surfaceGen),
                !self.finishStoppedBackgroundResumeIfAdvanced(from: baselineTime, generation: recoveryGen)
            else { return }
            guard let restoredTime = self.engine.rebuildPlayerItemForPlaybackRecovery(at: baselineTime) else {
                self.startFullAppBackgroundMediaRebuild(
                    reason: "manual-resume-player-item-unavailable", baselineTime: baselineTime,
                    recoveryGeneration: recoveryGen)
                return }
            self.updatePlaybackTime(restoredTime, force: true, countsAsNaturalPlayback: false)
            self.refreshSurfaceLayout()
            self.resumeEngineForRecovery(surfaceGeneration: surfaceGen)
            PlayerMetricsLog.record(.playbackRecovery, metricsID: self.metricsID, title: self.title, message:
                    "stage=manualResumePlayerItem status=applied bridge=reused target=\(String(format: "%.2fs", restoredTime))"
            )
            guard await self.awaitAppBackgroundRecoveryStep(
                    delay: mediaDelay, recoveryGeneration: recoveryGen, mediaGeneration: mediaGen,
                    surfaceGeneration: surfaceGen),
                !self.finishStoppedBackgroundResumeIfAdvanced(from: restoredTime, generation: recoveryGen)
            else { return }
            self.startFullAppBackgroundMediaRebuild(
                reason: "manual-resume-player-item-no-frame", baselineTime: restoredTime,
                recoveryGeneration: recoveryGen)
        }
    }
    private func finishStoppedBackgroundResumeIfAdvanced(from baselineTime: TimeInterval, generation: Int) -> Bool {
        guard hasPlaybackAdvancedAfterStoppedBackgroundResume(from: baselineTime) else { return false }
        finishAppBackgroundSurfaceRecoveryReveal()
        clearAppBackgroundResumeRecoveryTaskIfCurrent(generation: generation)
        return true
    }
    private func hasPlaybackAdvancedAfterStoppedBackgroundResume(from baselineTime: TimeInterval) -> Bool {
        if let renderedTime = engine.currentRenderedVideoTime(), renderedTime.isFinite,
            renderedTime > baselineTime + 0.008
        { return true }
        guard !expectsForegroundLocalVideoDisplay || engine.isCurrentVideoSurfaceHealthyForDisplay else { return false }
        let playbackTime = engine.snapshot(durationHint: durationHint).currentTime ?? currentTime
        return playbackTime.isFinite && playbackTime > baselineTime + 0.2
    }
    private func startFullAppBackgroundMediaRebuild(reason: String, baselineTime: TimeInterval, recoveryGeneration: Int)
    {
        clearAppBackgroundResumeRecoveryTaskIfCurrent(generation: recoveryGeneration)
        PlayerMetricsLog.record(.playbackRecovery, metricsID: metricsID, title: title, message:
                "stage=mediaRebuild status=started reason=app-background-\(reason) baseline=\(String(format: "%.2fs", baselineTime))"
        )
        rebuildMediaAfterPlaybackInterruption()
    }
    private func cancelAppBackgroundResumeRecovery() {
        appBackgroundResumeRecoveryGeneration &+= 1
        appBackgroundResumeRecoveryTask?.cancel()
        appBackgroundResumeRecoveryTask = nil
    }
    private func clearAppBackgroundResumeRecoveryTaskIfCurrent(generation: Int) {
        guard generation == appBackgroundResumeRecoveryGeneration else { return }
        appBackgroundResumeRecoveryTask = nil
    }
    private func canContinueAppBackgroundResumeRecovery(mediaPreparationGeneration: Int, surfaceGeneration: Int) -> Bool
    {
        !isTerminated && wantsAutoplay && engine.hasMedia && errorMessage == nil && !isUserSeeking
            && expectsForegroundLocalVideoDisplay
            && self.mediaPreparationGeneration == mediaPreparationGeneration
            && canActivatePlayback(generation: surfaceGeneration)
    }
    private func performPlaybackRecovery(
        reason: PlaybackRecoveryWatchdogReason, baselineTime: TimeInterval, surfaceGeneration: Int) {
        let shouldRecoverLocalVideoSurface = expectsForegroundLocalVideoDisplay
        let resolvedReason: PlaybackRecoveryWatchdogReason =
            (reason == .firstFrame && !shouldRecoverLocalVideoSurface) ? .stall : reason
        let allowsDetachedSurface = !shouldRecoverLocalVideoSurface && allowsPlaybackRecoveryWithDetachedSurface
        guard canActivatePlayback(generation: surfaceGeneration, allowsDetachedSurface: allowsDetachedSurface) else {
            playbackRecoveryWatchdogTask = nil
            return }
        if !isLocalOfflineStreamSource, NetworkPathSnapshot.shared.networkUnavailable == true {
            isNetworkOfflineForPlayback = true
            deferredOfflineRecoveryReason = resolvedReason
            playbackRecoveryWatchdogTask = nil
            return
        }
        let waitState = engine.startupWaitState
        if (waitState.reason == .preFileLoad || waitState.reason == .initialExternalAudioOpen || waitState.reason == .externalAudio), !engine.needsMediaRecovery {
            // Neither a stuck pre-FILE_LOADED open nor an expired external-audio wait
            // can be healed by `recoverSurface()`. Fail closed with explicit failureType.
            playbackRecoveryWatchdogTask = nil
            failPlaybackRecovery(reason: resolvedReason, waitState: waitState)
            return
        }
        guard recoveryAttemptCount < maximumPlaybackRecoveryAttempts else {
            playbackRecoveryWatchdogTask = nil
            failPlaybackRecovery(reason: resolvedReason, waitState: waitState)
            return }
        recoveryAttemptCount += 1
        playbackPhase = .recovering
        isPreparing = false
        isBuffering = true
        PlayerMetricsLog.logger.info(
            "playbackRecovery id=\(self.metricsID, privacy: .public) reason=\(resolvedReason.logTitle, privacy: .public) attempt=\(self.recoveryAttemptCount, privacy: .public) baseline=\(baselineTime, format: .fixed(precision: 2), privacy: .public) localSurface=\(shouldRecoverLocalVideoSurface, privacy: .public) needsMediaRebuild=\(self.engine.needsMediaRecovery, privacy: .public)"
        )
        if engine.needsMediaRecovery {
            playbackRecoveryWatchdogTask = nil
            PlayerMetricsLog.record(.playbackRecovery, metricsID: metricsID, title: title, message:
                    "stage=mediaRebuild status=started reason=\(resolvedReason.logTitle) attempt=\(recoveryAttemptCount) localSurface=\(shouldRecoverLocalVideoSurface) baseline=\(String(format: "%.2fs", baselineTime))"
            )
            rebuildMediaAfterPlaybackInterruption(allowsDetachedSurface: allowsDetachedSurface)
            return
        }
        if shouldRecoverLocalVideoSurface {
            performLocalVideoSurfaceRecovery(reason: resolvedReason, baselineTime: baselineTime)
        } else {
            performTransportOnlyPlaybackRecovery(reason: resolvedReason, baselineTime: baselineTime)
        }
        schedulePlaybackRecoveryWatchdog(reason: resolvedReason)
    }
    private func performLocalVideoSurfaceRecovery(
        reason: PlaybackRecoveryWatchdogReason, baselineTime: TimeInterval) {
        PlayerMetricsLog.record(.playbackRecovery, metricsID: metricsID, title: title, message:
                "stage=surfaceRecover status=started reason=\(reason.logTitle) attempt=\(recoveryAttemptCount) baseline=\(String(format: "%.2fs", baselineTime))"
        )
        engine.recoverSurface()
        refreshSurfaceLayout()
        configurePictureInPictureIfNeeded()
        engine.play()
        engine.setPlaybackRate(playbackRate.rawValue)
    }
    private func performTransportOnlyPlaybackRecovery(
        reason: PlaybackRecoveryWatchdogReason, baselineTime: TimeInterval) {
        PlayerMetricsLog.record(.playbackRecovery, metricsID: metricsID, title: title, message:
                "stage=transportRecover status=started reason=\(reason.logTitle) attempt=\(recoveryAttemptCount) baseline=\(String(format: "%.2fs", baselineTime))"
        )
        engine.play()
        engine.setPlaybackRate(playbackRate.rawValue)
        if isPictureInPictureActive || engine.isPictureInPictureActive {
            invalidatePictureInPicturePlaybackState()
        }
    }
    private func failPlaybackRecovery(
        reason: PlaybackRecoveryWatchdogReason,
        waitState: PlayerStartupWaitState = .none
    ) {
        let failureType = PlaybackRecoveryWatchdogPolicy.failureType(for: reason, waitState: waitState)
        let message: String
        let category: HLSBridgeRemoteFailureCategory
        // Never synthesize `DASHAudioRecovery.exhausted` from a VM watchdog timeout;
        // only an engine-verified `.audioRecovery(.exhausted)` may suppress fallback.
        switch waitState.reason {
        case .preFileLoad:
            message = "播放地址打开超时"
            category = .timeout
        case .initialExternalAudioOpen:
            if referencePlaybackContext != nil {
                // This is a VM wait timeout, not a current native terminal
                // receipt; never authorize a compatibility downgrade or fake
                // audio exhaustion for the shared reference owner.
                message="独立音轨初始打开超时";category = .timeout
            }else{
                message=DASHAudioRecovery.exhausted;category = .externalAudioExhausted
            }
        case .externalAudio:
            message = "音轨加载超时"
            category = .timeout
        case .pausedForCache:
            message = reason == .firstFrame ? "播放首帧缓冲超时" : "播放缓冲长时间无进展"
            category = .timeout
        case .none:
            message = reason == .firstFrame ? "播放首帧长时间无响应" : "播放长时间无进展"
            category = .terminalStall
        }
        // Keep layer=.local so local watchdog/open/audio-wait timeouts are never
        // misrecorded as CDN/source failures when actual network input is unknown.
        let failureHost = waitState.reason == .initialExternalAudioOpen
            ? streamSource.audioURL?.host?.lowercased()
            : streamSource.videoURL?.host?.lowercased()
        let failureReason = HLSBridgeFailureReason(
            layer: .local,
            category: category,
            statusCode: nil,
            urlHost: failureHost,
            rangeDescription: nil,
            underlyingDescription: PlayerPerformanceCopyTextFormatter.redactedDiagnosticText(
                "\(failureType): \(message)"))
        PlayerMetricsLog.logger.error(
            "playbackRecoveryFailed id=\(self.metricsID, privacy: .public) failureType=\(failureType, privacy: .public) recoveryAction=none reason=\(reason.logTitle, privacy: .public) attempts=\(self.recoveryAttemptCount, privacy: .public)"
        )
        PlayerMetricsLog.record(
            .playbackRecovery,
            metricsID: metricsID,
            title: title,
            message: "stage=failed failureType=\(failureType) recoveryAction=none reason=\(reason.logTitle) attempts=\(recoveryAttemptCount)")
        // Fence stale engine callbacks and cancel pending startup audio/playback work
        // BEFORE reporting failure so late readiness can never unpause after VM failure.
        let intentBeforeFailure = wantsAutoplay || isPlaying
        wantsAutoplay = false
        failedAttemptFenceActive = true
        mediaPreparationGeneration &+= 1
        mediaPreparationTask?.cancel()
        mediaPreparationTask = nil
        // This exact resume attempt failed, but the logical open may still
        // recover on the same CID. End the old measurement attempt before the
        // ordinary native pause; do not let that internal pause classify the
        // user's open as a manual interruption. Actual pause/fences remain.
        if let token = streamSource.resumeMeasurement {
            StartupTapMeasurementLedger.shared.recordAttemptFailure(token.tap,bvid:token.tap.bvid,
                cid:token.cid,attempt:token.attempt,reason:"watchdog:"+failureType)
        }
        engine.pause()
        engine.cancelPendingStartupRecovery()
        recordPlaybackFailure(message: message, reason: failureReason)
        cancelDeferredBufferingIndicator()
        resetPlaybackRecoveryWaitTracking()
        failedAttemptFenceActive = true
        isPreparing = false
        isBuffering = false
        isPlaying = false
        playbackPhase = .failed(message)
        PlayerMetricsLog.record(.failed, metricsID: metricsID, title: title, message: message)
        failurePlaybackIntentSnapshot = (
            intent: intentBeforeFailure, engineCallbackGeneration: engineCallbackGeneration)
        defer { failurePlaybackIntentSnapshot = nil }
        if !recoverReferencePlaybackFailure(reason: failureReason, preservedIntent: intentBeforeFailure) {
            onPlaybackFailureWithReason?(message, failureReason)
            onPlaybackFailure?(message)
        }
    }
    private func acceptFirstFramePresentationFallback(currentTime playbackTime: TimeInterval?, source: String) -> Bool {
        guard !isTerminated, !hasPresentedPlayback, !isPlaybackSurfaceReady, engine.hasMedia, errorMessage == nil,
            surfaceView != nil, ActivePlaybackCoordinator.shared.isActive(self) else { return false }
        guard let image = firstUsablePlaybackSnapshotImage(
                currentSurfaceSnapshotImage(), surfaceView?.makePlaybackTransitionSnapshotImage()) else { return false }
        rememberUsablePlaybackSnapshotImage(image)
        let resolvedTime = max(playbackTime ?? currentTime, 0)
        if resolvedTime > 0 {
            _ = updatePlaybackTime(resolvedTime, force: currentTime <= 0, countsAsNaturalPlayback: false)
        }
        markPlaybackSurfaceReady()
        recordFirstFrameIfNeeded(currentTime: resolvedTime, source: source)
        return true
    }
    private func scheduleDeferredBufferingIndicator() {
        guard deferredBufferingIndicatorTask == nil else { return }
        let baselineTime = currentTime
        let baselineAttempt = recoveryAttemptCount
        let baselineMediaPreparationGeneration = mediaPreparationGeneration
        let baselineSurfaceGeneration = surfaceAttachmentGeneration
        deferredBufferingIndicatorTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: self.deferredBufferingIndicatorDelayNanoseconds)
            guard !Task.isCancelled, !self.isTerminated, self.hasPresentedPlayback, self.wantsAutoplay,
                self.engine.hasMedia, !self.isAppInBackgroundForNowPlaying,
                self.recoveryAttemptCount == baselineAttempt,
                self.mediaPreparationGeneration == baselineMediaPreparationGeneration,
                (self.allowsPlaybackRecoveryWithDetachedSurface
                    || self.hasCurrentSurface(generation: baselineSurfaceGeneration)) else {
                self.deferredBufferingIndicatorTask = nil
                return }
            let snapshot = self.engine.snapshot(durationHint: self.durationHint)
            if let snapshotTime = snapshot.currentTime, snapshotTime > baselineTime + 0.18 {
                _ = self.updatePlaybackTime(snapshotTime)
                self.playbackPhase = snapshot.isPlaying ? .playing : self.playbackPhase
                self.deferredBufferingIndicatorTask = nil
                return }
            if !self.isBuffering {
                self.rebufferCount += 1
                self.bufferingCount += 1
                self.lastBufferingElapsedMilliseconds = self.elapsedMilliseconds()
                self.notifyBufferingPressureIfNeeded(reason: "rebuffer")
            }
            self.isPreparing = false
            self.isBuffering = true
            self.playbackPhase = .buffering
            PlayerMetricsLog.record(
                .buffering, metricsID: self.metricsID, title: self.title,
                message: "\(self.elapsedMessage()) phase=rebuffer count=\(self.rebufferCount)")
            self.schedulePlaybackRecoveryWatchdog(reason: .stall)
            self.deferredBufferingIndicatorTask = nil
        }
    }
    private func cancelDeferredBufferingIndicator() {
        deferredBufferingIndicatorTask?.cancel()
        deferredBufferingIndicatorTask = nil
    }
    private func scheduleStartupStallTimerIfNeeded() {
        guard !isTerminated, !hasPresentedPlayback, wantsAutoplay, engine.hasMedia,
            !isAppInBackgroundForNowPlaying, !isUserSeeking, !didTriggerStartupStallPressure,
            playbackPhase != .paused
        else { return }
        let baselineMediaPreparationGeneration = mediaPreparationGeneration
        let baselineSurfaceGeneration = surfaceAttachmentGeneration
        let stallDelay = PlaybackBufferingAccountingPolicy.startupStallThresholdNanoseconds(
            for: streamSource.dynamicRange)
        let pressureDelay = PlaybackBufferingAccountingPolicy.startupStallPressureThresholdNanoseconds(
            for: streamSource.dynamicRange)
        let extraPressureDelay = pressureDelay > stallDelay ? pressureDelay - stallDelay : 0
        if startupStallCount > 0 {
            let remaining = startupStallPressureRemainingNanoseconds ?? extraPressureDelay
            scheduleStartupStallPressureTimerIfNeeded(
                delayNanoseconds: remaining,
                mediaPreparationGeneration: baselineMediaPreparationGeneration,
                surfaceGeneration: baselineSurfaceGeneration)
            return
        }
        guard startupStallTask == nil else { return }
        startupStallTaskGeneration &+= 1
        let token = startupStallTaskGeneration
        startupStallTask = Task { @MainActor [weak self] in
            defer {
                if self?.startupStallTaskGeneration == token { self?.startupStallTask = nil }
            }
            try? await Task.sleep(nanoseconds: stallDelay)
            guard let self, !Task.isCancelled, self.startupStallTaskGeneration == token,
                !self.isTerminated, !self.hasPresentedPlayback,
                self.wantsAutoplay, self.engine.hasMedia, !self.isAppInBackgroundForNowPlaying,
                !self.isUserSeeking, self.playbackPhase != .paused,
                self.mediaPreparationGeneration == baselineMediaPreparationGeneration,
                (self.allowsPlaybackRecoveryWithDetachedSurface
                    || self.hasCurrentSurface(generation: baselineSurfaceGeneration))
            else { return }
            self.startupStallCount += 1
            self.bufferingCount += 1
            self.lastBufferingElapsedMilliseconds = self.elapsedMilliseconds()
            PlayerMetricsLog.record(
                .buffering, metricsID: self.metricsID, title: self.title,
                message: "\(self.elapsedMessage()) phase=startupStall count=\(self.startupStallCount) rawStartup=\(self.startupBufferCount)")
            self.startupStallPressureRemainingNanoseconds = extraPressureDelay
            self.scheduleStartupStallPressureTimerIfNeeded(
                delayNanoseconds: extraPressureDelay,
                mediaPreparationGeneration: baselineMediaPreparationGeneration,
                surfaceGeneration: baselineSurfaceGeneration)
        }
    }
    private func scheduleStartupStallPressureTimerIfNeeded(
        delayNanoseconds: UInt64,
        mediaPreparationGeneration baselineMediaPreparationGeneration: Int,
        surfaceGeneration baselineSurfaceGeneration: Int
    ) {
        guard !didTriggerStartupStallPressure, startupStallPressureTask == nil,
            !isTerminated, !hasPresentedPlayback, wantsAutoplay, engine.hasMedia,
            !isAppInBackgroundForNowPlaying, !isUserSeeking, playbackPhase != .paused
        else { return }
        startupStallPressureRemainingNanoseconds = delayNanoseconds
        startupStallPressureStartedAt = CACurrentMediaTime()
        startupStallPressureTaskGeneration &+= 1
        let pressureToken = startupStallPressureTaskGeneration
        startupStallPressureTask = Task { @MainActor [weak self] in
            defer {
                if self?.startupStallPressureTaskGeneration == pressureToken {
                    self?.startupStallPressureTask = nil
                    self?.startupStallPressureStartedAt = nil
                }
            }
            if delayNanoseconds > 0 { try? await Task.sleep(nanoseconds: delayNanoseconds) }
            guard let self, !Task.isCancelled, self.startupStallPressureTaskGeneration == pressureToken,
                !self.isTerminated, !self.hasPresentedPlayback,
                self.wantsAutoplay, self.engine.hasMedia, !self.isAppInBackgroundForNowPlaying,
                !self.isUserSeeking, self.playbackPhase != .paused,
                self.mediaPreparationGeneration == baselineMediaPreparationGeneration,
                (self.allowsPlaybackRecoveryWithDetachedSurface
                    || self.hasCurrentSurface(generation: baselineSurfaceGeneration))
            else { return }
            self.startupStallPressureRemainingNanoseconds = 0
            self.didTriggerStartupStallPressure = true
            self.notifyBufferingPressureIfNeeded(reason: "startupStall")
        }
    }
    private func cancelStartupStallTimers(preservesPressureRemaining: Bool = false) {
        startupStallTaskGeneration &+= 1
        startupStallTask?.cancel()
        startupStallTask = nil
        if preservesPressureRemaining, let startedAt = startupStallPressureStartedAt,
            let remaining = startupStallPressureRemainingNanoseconds
        {
            let elapsedNs = UInt64(max(0, (CACurrentMediaTime() - startedAt) * 1_000_000_000))
            startupStallPressureRemainingNanoseconds = remaining > elapsedNs ? remaining - elapsedNs : 0
        } else if !preservesPressureRemaining {
            startupStallPressureRemainingNanoseconds = nil
        }
        startupStallPressureStartedAt = nil
        startupStallPressureTaskGeneration &+= 1
        startupStallPressureTask?.cancel()
        startupStallPressureTask = nil
    }
    private func clearMediaPreparationTaskIfCurrent(_ generation: Int) {
        guard generation == mediaPreparationGeneration else { return }
        mediaPreparationTask = nil
    }
    private func rebuildMediaAfterPlaybackInterruption(allowsDetachedSurface: Bool = false,explicitReferenceRetry:Bool=false) {
        guard !isTerminated,referenceDeferredReconnect==nil else{return}
        if referencePlaybackContext != nil,let av=engine as? AVPlayerHLSBridgeEngine,av.currentReferenceCastPermit != nil {
            if !av.isExternalPlaybackActive,DLNACastSessionManager.shared.airPlayRouteName==nil {
                _=returnReferenceAirPlayToLocal(preservedIntent:wantsAutoplay || isPlaying)
            }
            return
        }
        let mpvEngineForRecovery = engine as? MPVPlayerRenderingEngine
        let isClosedLocalVideoRangeRelay = mpvEngineForRecovery?.hasClosedLocalVideoRangeRelayWithoutFailure == true
        if isClosedLocalVideoRangeRelay {
            PlayerMetricsLog.recordReleaseTerminalDiagnostic(
                event: "videoRangeRelayClosedRecovery",
                metricsID: metricsID,
                message: "stage=rebuildMediaAfterPlaybackInterruption reason=videoRangeRelayClosed referenceContext=\(referencePlaybackContext != nil ? 1 : 0)")
        }
        if let context=referencePlaybackContext,!explicitReferenceRetry,engine.needsMediaRecovery {
            // MPV needsMediaRecovery means either an actual failed native media owner
            // (`hasFailedCurrentMedia` / `lastFailureReason != nil`) or a closed local
            // loopback `videoRangeRelay` (OS/bridge lifecycle rebuild, like AV's dead
            // local HLS listener). Never swallow a closed local relay with a silent
            // return, and never duplicate the common owner transaction for an actual failed item.
            let actualTerminal = (mpvEngineForRecovery != nil && !isClosedLocalVideoRangeRelay)
                || (engine as? AVPlayerHLSBridgeEngine)?.hasCurrentReferenceFailedNativeItem == true
            if actualTerminal {
                if referenceNativeRecoveryTask != nil || recoverReferencePlaybackFailure(reason:engine.lastFailureReason,preservedIntent:wantsAutoplay || isPlaying){return}
                // A native terminal callback can be queued behind this UI
                // observation. Only an already issued exact native owner may
                // publish terminal here; otherwise leave the prior intent for
                // the real callback to consume, not an invented paused intent.
                let hasTerminalWitness:Bool
                if let mpv=mpvEngineForRecovery {
                    hasTerminalWitness=context.ownsNativeSubmission(ownerID:referencePlaybackOwnerID,attempt:mpv.referenceNativeAttempt)
                }else{hasTerminalWitness=(engine as? AVPlayerHLSBridgeEngine)?.currentReferenceTerminalItem != nil}
                if hasTerminalWitness,ActivePlaybackCoordinator.shared.isActive(self),let reason=engine.lastFailureReason,errorMessage==nil {
                    recordPlaybackFailure(message:reason.playbackMessage,reason:reason)
                    wantsAutoplay=false;isPlaying=false;isPreparing=false;isBuffering=false
                    playbackPhase = .failed(errorMessage)
                    return
                }
                if mpvEngineForRecovery != nil, engine.lastFailureReason == nil, ActivePlaybackCoordinator.shared.isActive(self) {
                    // `hasFailedCurrentMedia == true` without a classified `lastFailureReason`
                    // (e.g. deferred paused local-audio retirement) has no pending remote
                    // terminal callback to consume — fall through to genuine media rebuild.
                    PlayerMetricsLog.recordReleaseTerminalDiagnostic(
                        event: "mpvNeedsRecoveryWithoutFailureReason",
                        metricsID: metricsID,
                        message: "stage=rebuildMediaAfterPlaybackInterruption reason=needsMediaRecoveryNoFailureReason referenceContext=1")
                } else {
                    return // pending exact callback retains its original playback intent
                }
            }
        }
        // Terminal exact-track exhaustion is owned by the bounded PlayURL recovery,
        // not surface/background rebuild. Explicit Retry clears the reason first.
        guard lastFailureReason?.category != .externalAudioExhausted else { return }
        guard mediaPreparationTask == nil else { return }
        cancelAppBackgroundResumeRecovery()
        let baselineSurfaceGeneration = surfaceAttachmentGeneration
        let shouldPreserveSuspendedVideoSurface = engine.isVideoSurfaceSuspendedForBackgroundPlayback
        guard allowsDetachedSurface || hasCurrentSurface(generation: baselineSurfaceGeneration),
            ActivePlaybackCoordinator.shared.isActive(self) else { return }
        let preservesActiveSessionItem = engine.hasMedia
            && (isPictureInPictureActive || engine.isPictureInPictureActive || isExternalPlaybackActive)
        let restoreTime = currentTime
        isPreparing = false
        failedAttemptFenceActive = false
        if !isCurrentPlaybackSurfaceReadyForDisplay || isAwaitingAppBackgroundSurfaceRecovery || !hasPresentedPlayback {
            isBuffering = true
            playbackPhase = .recovering
        }
        mediaPreparationGeneration &+= 1
        let preparationGeneration = mediaPreparationGeneration
        mediaPreparationTask = Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            do {
                let preparationSource = self.streamSourceForPreparation()
                try await self.preparePlatformMedia(source: preparationSource, using: self.engine,
                    generation: preparationGeneration, preservesCurrentItem: preservesActiveSessionItem)
                let liveAllowsDetachedSurface =
                    !self.expectsForegroundLocalVideoDisplay && self.allowsPlaybackRecoveryWithDetachedSurface
                guard !Task.isCancelled, !self.isTerminated, preparationGeneration == self.mediaPreparationGeneration,
                    liveAllowsDetachedSurface || self.hasCurrentSurface(generation: baselineSurfaceGeneration),
                    ActivePlaybackCoordinator.shared.isActive(self) else {
                    self.clearMediaPreparationTaskIfCurrent(preparationGeneration)
                    return }
                self.clearMediaPreparationTaskIfCurrent(preparationGeneration)
                let shouldKeepVideoSurfaceSuspended =
                    (shouldPreserveSuspendedVideoSurface || self.engine.isVideoSurfaceSuspendedForBackgroundPlayback)
                    && !self.expectsForegroundLocalVideoDisplay
                if shouldKeepVideoSurfaceSuspended {
                    self.engine.suspendVideoSurfaceForBackgroundPlayback()
                }
                if restoreTime > 0, let time = self.engine.seek(toTime: restoreTime) {
                    self.updatePlaybackTime(time, force: true, countsAsNaturalPlayback: false)
                }
                if self.wantsAutoplay {
                    if self.canActivatePlayback(allowsDetachedSurface: liveAllowsDetachedSurface) {
                        self.startPreparedPlayback(allowsDetachedSurface: liveAllowsDetachedSurface)
                    } else {
                        self.isBuffering = false
                        self.refreshPlaybackState()
                    }
                } else {
                    _ = self.engine.warmPausedPlaybackForRecovery()
                    if self.expectsForegroundLocalVideoDisplay { self.refreshSurfaceLayout() }
                    self.refreshPlaybackState()
                }
            } catch {
                if error is ReferencePlatformPreparationRetired {
                    self.clearMediaPreparationTaskIfCurrent(preparationGeneration)
                    return
                }
                let liveAllowsDetachedSurface =
                    !self.expectsForegroundLocalVideoDisplay && self.allowsPlaybackRecoveryWithDetachedSurface
                guard !Task.isCancelled, !self.isTerminated, preparationGeneration == self.mediaPreparationGeneration,
                    liveAllowsDetachedSurface || self.hasCurrentSurface(generation: baselineSurfaceGeneration),
                    ActivePlaybackCoordinator.shared.isActive(self) else {
                    self.clearMediaPreparationTaskIfCurrent(preparationGeneration)
                    return }
                self.clearMediaPreparationTaskIfCurrent(preparationGeneration)
                if shouldPreserveSuspendedVideoSurface, !self.expectsForegroundLocalVideoDisplay,
                    !self.engine.isVideoSurfaceSuspendedForBackgroundPlayback
                {
                    self.engine.suspendVideoSurfaceForBackgroundPlayback()
                }
                self.recordPlaybackFailure(message: error.localizedDescription, reason: self.engine.lastFailureReason)
                self.isPreparing = false
                self.onPlaybackFailureWithReason?(self.errorMessage, self.lastFailureReason)
                self.onPlaybackFailure?(self.errorMessage)
            }
        }
    }
    func play() {
        guard !isTerminated,referenceStandbyReceipt==nil else { return }
        syncPictureInPictureState()
        #if DEBUG
            if let pauseStartedAt = debugManualPauseStartedAt, !isPlaybackStoppedForAppBackground, !isUserSeeking,
                hasPresentedPlayback, engine.hasMedia, allowsPlaybackInCurrentApplicationState {
                engine.debugBeginRecoveryTrace(
                    type: "manualResume", at: CACurrentMediaTime(), fields: ["pauseStartedAt": String(pauseStartedAt)])
            }
            debugManualPauseStartedAt = nil
        #endif
        guard allowsPlaybackInCurrentApplicationState else {
            if currentApplicationState == .inactive {
                wantsAutoplay = true
                needsPlaybackActivationWhenAppBecomesActive = true
                PlayerMetricsLog.diagnostic("playerPlayDeferredInactive id=\(metricsID) hasMedia=\(engine.hasMedia)")
            } else {
                needsPlaybackActivationWhenAppBecomesActive = false
                _ = pauseForAppBackground()
            }
            return }
        needsPlaybackActivationWhenAppBecomesActive = false
        if needsRestoreMPVOnForeground, !isPictureInPictureActive,
            UIApplication.shared.applicationState != .background
        {
            wantsAutoplay = true
            ActivePlaybackCoordinator.shared.activate(self)
            scheduleReturnFromStandbyPiPToMPV(immediate: true)
            return
        }
        promoteFailedRetainedPausedNativeBackgroundIfNeeded()
        let retainedBackgroundPause = currentRetainedPausedNativeBackground
        retainedPausedNativeForBackground = nil
        let isRestartingStoppedBackgroundPlayback = isPlaybackStoppedForAppBackground
        let stoppedBackgroundResumeTime: TimeInterval? = isRestartingStoppedBackgroundPlayback
            ? max(appBackgroundPlaybackRestoreTime ?? engine.snapshot(durationHint: durationHint).currentTime
                    ?? currentTime, 0) : nil
        if isRestartingStoppedBackgroundPlayback { _ = prepareStoppedPlaybackAfterAppBackgroundIfNeeded() }
        shouldResumePlaybackAfterAppBackground = false
        appBackgroundPlaybackRestoreTime = nil
        isPlaybackStoppedForAppBackground = false
        didPrepareStoppedAppBackgroundPlayback = false
        if !isRestartingStoppedBackgroundPlayback { cancelAppBackgroundSurfaceRecovery() }
        cancelAppBackgroundResumeRecovery()
        if showsExplicitPlaybackStartControl {
            isAwaitingInitialManualPlayback = false
            isAwaitingRelatedVideoReturnPlayback = false
            onExplicitPlaybackStartRequested?()
        }
        restoreAudioAfterCancelledNavigation(callerStartsPlayback: true)
        ActivePlaybackCoordinator.shared.activate(self)
        wantsAutoplay = true
        errorMessage = nil
        lastFailureReason = nil
        syncRemotePlaybackControls()
        syncStandbyPictureInPictureAnchorIfNeeded()
        let hasPlayableSource =
            playbackContentMode == .audioOnly ? streamSource.audioURL != nil : streamSource.videoURL != nil
        guard hasPlayableSource else {
            recordPlaybackFailure(message: (playbackContentMode == .audioOnly
                    ? PlayerEngineError.missingAudioURL : PlayerEngineError.missingVideoURL).localizedDescription,
                reason: nil)
            isPreparing = false
            syncRemotePlaybackControls()
            return }
        if !engine.hasMedia {
            prepareMediaAndPlay()
            return }
        if referenceNativeRecoveryTask != nil {
            isPreparing = false
            isBuffering = true
            playbackPhase = .recovering
            return }
        if mediaPreparationTask != nil {
            isPreparing = true
            isBuffering = hasPresentedPlayback
            playbackPhase = hasPresentedPlayback ? .buffering : .preparing
            return }
        if !isLocalOfflineStreamSource, !isLiveStream, hasExpiredSignedPlaybackDeclaration {
            failedAttemptFenceActive = false
            isPreparing = false
            isBuffering = true
            playbackPhase = .recovering
            if refreshExpiredReferenceMPVDeclarationIfNeeded(preservedIntent: true) {
                return
            }
            if referencePlaybackContext == nil {
                let expiredReason = HLSBridgeFailureReason(
                    layer: .remoteRange, category: .urlExpired, statusCode: 403,
                    urlHost: streamSource.videoURL?.host?.lowercased(),
                    rangeDescription: nil, underlyingDescription: "signedPlaybackDeclarationExpired")
                onPlaybackFailureWithReason?(expiredReason.playbackMessage, expiredReason)
                return
            }
        }
        if engine.needsMediaRecovery {
            failedAttemptFenceActive = false
            isPreparing = false
            isBuffering = true
            playbackPhase = .recovering
            rebuildMediaAfterPlaybackInterruption(allowsDetachedSurface: allowsPlaybackRecoveryWithDetachedSurface)
            return
        }
        failedAttemptFenceActive = false
        startPausedSeekRecoveryForPlaybackIfNeeded()
        startPreparedPlayback()
        syncStandbyPictureInPictureAnchorIfNeeded()
        if let stoppedBackgroundResumeTime {
            scheduleStoppedAppBackgroundResumeRecovery(from: stoppedBackgroundResumeTime)
        } else if let retainedBackgroundPause {
            let baselineTime = max(engine.snapshot(durationHint: durationHint).currentTime ?? retainedBackgroundPause.restoreTime, 0)
            scheduleRetainedBackgroundResumeProgressGuard(
                from: baselineTime,
                backgroundDuration: max(0, CACurrentMediaTime() - retainedBackgroundPause.backgroundedAt))
        }
    }
    var standbyPreviewAVPlayer: AVPlayer? { engine.danmakuSyncPlayer }
    var isStandbyPrewarmFailed: Bool { didFailStandbyPrewarm || engine.needsMediaRecovery || errorMessage != nil }
    /// Silently preloads and decodes the standby next video offscreen without activating audio focus or NowPlaying.
    func prepareForStandbyPrewarm() {
        guard referencePlaybackContext == nil else { return }
        guard !isTerminated, !engine.hasMedia, mediaPreparationTask == nil else { return }
        let hasPlayableSource =
            playbackContentMode == .audioOnly ? streamSource.audioURL != nil : streamSource.videoURL != nil
        guard hasPlayableSource else {
            didFailStandbyPrewarm = true
            isStandbyReady = false
            return
        }
        isStandbyPrewarm = true
        isStandbyReady = false
        didFailStandbyPrewarm = false
        wantsAutoplay = false
        engine.setStandbyPrewarmMode(true)
        engine.setTemporaryAudioSuppressed(true)
        mediaPreparationGeneration &+= 1
        let preparationGeneration = mediaPreparationGeneration
        let preparationSource = streamSourceForPreparation()
        mediaPreparationTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            do {
                try await self.preparePlatformMedia(source: preparationSource, using: self.engine, generation: preparationGeneration)
                guard !Task.isCancelled, !self.isTerminated, preparationGeneration == self.mediaPreparationGeneration
                else {
                    self.clearMediaPreparationTaskIfCurrent(preparationGeneration)
                    return
                }
                self.clearMediaPreparationTaskIfCurrent(preparationGeneration)
                if self.isStandbyPrewarm {
                    if self.isStandbyPrewarmFailed {
                        self.didFailStandbyPrewarm = true
                        self.isStandbyReady = false
                    } else {
                        self.isStandbyReady = true
                    }
                    self.isPreparing = false
                } else if ActivePlaybackCoordinator.shared.isActive(self) {
                    if self.wantsAutoplay {
                        self.startPreparedPlayback()
                    } else {
                        self.engine.setTemporaryAudioSuppressed(false)
                        self.isPreparing = false
                        self.refreshPlaybackState()
                    }
                }
            } catch {
                guard !Task.isCancelled, !self.isTerminated, preparationGeneration == self.mediaPreparationGeneration
                else {
                    self.clearMediaPreparationTaskIfCurrent(preparationGeneration)
                    return
                }
                self.clearMediaPreparationTaskIfCurrent(preparationGeneration)
                if self.isStandbyPrewarm {
                    self.didFailStandbyPrewarm = true
                    self.isStandbyReady = false
                    self.isPreparing = false
                } else {
                    self.recordPlaybackFailure(message: error.localizedDescription, reason: self.engine.lastFailureReason)
                    self.isPreparing = false
                    self.onPlaybackFailureWithReason?(self.errorMessage, self.lastFailureReason)
                    self.onPlaybackFailure?(self.errorMessage)
                }
            }
        }
    }
    /// Starts preparing a direct live stream immediately before the UIKit/SwiftUI player surface finishes mounting,
    /// shaving off surface-construction latency while keeping audio muted until the first frame presents.
    func prepareForImmediateLiveStartup() {
        guard referencePlaybackContext == nil else { return }
        guard !isTerminated, isLiveStream, playbackContentMode == .video, !engine.hasMedia,
            mediaPreparationTask == nil, allowsPlaybackInCurrentApplicationState,
            !DLNACastSessionManager.shared.isAirPlayRouteActive
        else { return }
        guard streamSource.videoURL != nil else { return }
        ActivePlaybackCoordinator.shared.activate(self)
        wantsAutoplay = true
        isPreparing = true
        loadingProgress = max(loadingProgress, 0.12)
        playbackPhase = .preparing
        recoveryAttemptCount = 0
        resetPlaybackRecoveryWaitTracking()
        errorMessage = nil
        lastFailureReason = nil
        isSuppressingAudioForStartupFirstFrame = true
        engine.setTemporaryAudioSuppressed(true)
        mediaPreparationGeneration &+= 1
        let preparationGeneration = mediaPreparationGeneration
        pendingEngineFirstFrameTime = nil
        let preparationSource = streamSourceForPreparation()
        mediaPreparationTask = Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            do {
                try await self.preparePlatformMedia(source: preparationSource, using: self.engine, generation: preparationGeneration)
                guard !Task.isCancelled, !self.isTerminated,
                    preparationGeneration == self.mediaPreparationGeneration,
                    ActivePlaybackCoordinator.shared.isActive(self)
                else {
                    self.clearMediaPreparationTaskIfCurrent(preparationGeneration)
                    return
                }
                self.prepareElapsedMilliseconds = self.elapsedMilliseconds()
                self.clearMediaPreparationTaskIfCurrent(preparationGeneration)
                self.loadingProgress = max(self.loadingProgress, 0.72)
                if self.wantsAutoplay, self.canActivatePlayback() {
                    self.startPreparedPlayback()
                } else {
                    self.refreshPlaybackState()
                }
            } catch {
                guard !Task.isCancelled, !self.isTerminated,
                    preparationGeneration == self.mediaPreparationGeneration,
                    ActivePlaybackCoordinator.shared.isActive(self)
                else {
                    self.clearMediaPreparationTaskIfCurrent(preparationGeneration)
                    return
                }
                self.prepareElapsedMilliseconds = self.elapsedMilliseconds()
                self.clearMediaPreparationTaskIfCurrent(preparationGeneration)
                self.recordPlaybackFailure(message: error.localizedDescription, reason: self.engine.lastFailureReason)
                self.isPreparing = false
                self.onPlaybackFailureWithReason?(self.errorMessage, self.lastFailureReason)
                self.onPlaybackFailure?(self.errorMessage)
            }
        }
    }
    /// Promotes a standby pre-decoded player to the active foreground video and restores audio/playback cleanly.
    func promoteFromStandbyPrewarm(shouldAutoplay: Bool, playbackRate: BiliPlaybackRate) {
        guard !isTerminated, !isStandbyPrewarmFailed,referenceStandbyReceipt==nil else { return }
        isStandbyPrewarm = false
        engine.setStandbyPrewarmMode(false)
        setPlaybackRate(playbackRate)
        setPlaybackIntent(shouldAutoplay)
        restoreAudioAfterCancelledNavigation(callerStartsPlayback: true)
        ActivePlaybackCoordinator.shared.activate(self)
        errorMessage = nil
        lastFailureReason = nil
        syncRemotePlaybackControls()
        if engine.hasMedia {
            if shouldAutoplay {
                if surfaceView != nil {
                    if pendingEngineFirstFrameTime != nil {
                        consumePendingEngineFirstFrameIfPossible()
                    } else if isStandbyReady || !expectsForegroundLocalVideoDisplay {
                        engine.setTemporaryAudioSuppressed(false)
                    }
                    startPreparedPlayback()
                } else {
                    wantsAutoplay = true
                    isPreparing = false
                    isBuffering = false
                    isPlaying = true
                    playbackPhase = .waitingForFirstFrame
                    loadingProgress = max(loadingProgress, 0.78)
                    engine.setTemporaryAudioSuppressed(false)
                    engine.play()
                    engine.setPlaybackRate(playbackRate.rawValue)
                    refreshPlaybackState()
                }
            } else {
                engine.setTemporaryAudioSuppressed(false)
                isPreparing = false
                refreshPlaybackState()
            }
        } else if mediaPreparationTask != nil {
            isPreparing = true
            playbackPhase = .preparing
        } else if shouldAutoplay {
            play()
        }
    }
    func startSeamlessPlaybackHandoff(from source: PlayerStateViewModel) {
        guard !isTerminated, source !== self, !source.isTerminated, ActivePlaybackCoordinator.shared.isActive(source)
        else {
            play()
            return }
        referenceIntentEpoch &+= 1
        seamlessPlaybackHandoffSource = source
        wantsAutoplay = true
        errorMessage = nil
        lastFailureReason = nil
        engine.setTemporaryAudioSuppressed(true)
        syncRemotePlaybackControls()
        let hasPlayableSource =
            playbackContentMode == .audioOnly ? streamSource.audioURL != nil : streamSource.videoURL != nil
        guard hasPlayableSource else {
            seamlessPlaybackHandoffSource = nil
            play()
            return }
        if !engine.hasMedia {
            prepareMediaAndPlay()
            return }
        refreshSeamlessPlaybackHandoffResumeTarget()
        if !applyPendingStartupResumeIfPossible() { startPreparedPlayback() }
    }
    private func refreshSeamlessPlaybackHandoffResumeTarget() {
        guard let source = seamlessPlaybackHandoffSource, source !== self, !source.isTerminated else { return }
        let sourceSnapshot = source.playbackSnapshot()
        let sourceTime = max(sourceSnapshot.currentTime ?? 0, source.currentTime)
        guard sourceTime.isFinite, sourceTime > 0.25 else { return }
        if pendingStartupResume?.time != sourceTime {referenceIntentEpoch &+= 1}
        pendingStartupResume = PendingStartupResume(time: sourceTime, reason: "seamlessPlaybackHandoff")
        didApplyResumeTime = true
        cancelStartupResumeRetryTask()
        PlayerMetricsLog.record(.resumeDecision, metricsID: metricsID, title: title,
            message: "player handoff aligned target=\(String(format: "%.2fs", sourceTime))")
    }
    private func completeSeamlessPlaybackHandoffIfNeeded() {
        guard let source = seamlessPlaybackHandoffSource else { return }
        seamlessPlaybackHandoffSource = nil
        ActivePlaybackCoordinator.shared.activate(self)
        engine.play()
        engine.setPlaybackRate(playbackRate.rawValue)
        syncRemotePlaybackControls(forceNowPlayingTimeUpdate: true)
        PlayerMetricsLog.record(.playbackRecovery, metricsID: metricsID, title: title, message:
                "playbackHandoff completed from=\(source.playbackContentMode.rawValue) to=\(playbackContentMode.rawValue)"
        )
    }
    func resumePlaybackAfterUserSeek() {
        guard !isTerminated else { return }
        guard canActivatePlayback() else { return }
        wantsAutoplay = true
        errorMessage = nil
        guard engine.hasMedia else {
            play()
            return }
        if engine.needsMediaRecovery {
            failedAttemptFenceActive = false
            isPreparing = false
            isBuffering = true
            playbackPhase = .recovering
            if referencePlaybackContext != nil, engine.lastFailureReason == nil,
               onAcceptedLocalAudioSeekRetired?(max(currentTime, 0), true) == true {
                return
            }
            rebuildMediaAfterPlaybackInterruption(
                allowsDetachedSurface: allowsPlaybackRecoveryWithDetachedSurface,
                explicitReferenceRetry: referencePlaybackContext != nil && engine.lastFailureReason == nil)
            return
        }
        resumePreparedPlaybackAfterSeek()
    }
    @discardableResult func applyStartupResumeTime(_ time: TimeInterval, reason: String) -> Bool {
        guard !isTerminated, time > 0.25 else { return false }
        PlayerMetricsLog.signpostEvent(
            "PlayerStartupResume", message: "request reason=\(reason) target=\(String(format: "%.2f", time))")
        cancelStartupResumeRecoveryTracking()
        if pendingStartupResume?.time != time {referenceIntentEpoch &+= 1}
        pendingStartupResume = PendingStartupResume(time: time, reason: reason)
        didApplyResumeTime = true
        cancelStartupResumeRetryTask()
        let didApply = applyPendingStartupResumeIfPossible()
        if !didApply { schedulePendingStartupResumeRetry() }
        PlayerMetricsLog.record(.resumeDecision, metricsID: metricsID, title: title, message:
                "player \(didApply ? "applied" : "queued") reason=\(reason) target=\(String(format: "%.2fs", time))")
        return didApply
    }
    private func schedulePendingStartupResumeRetry() {
        cancelStartupResumeRetryTask()
        let retryGeneration = advanceStartupResumeRetryGeneration()
        startupResumeRetryTask = Task { @MainActor [weak self] in
            let retryDelays: [UInt64] = [90_000_000, 180_000_000, 320_000_000, 520_000_000, 850_000_000, 1_300_000_000]
            for delay in retryDelays {
                try? await Task.sleep(nanoseconds: delay)
                guard let self, !Task.isCancelled, !self.isTerminated,
                    self.startupResumeRetryGeneration == retryGeneration, self.canActivatePlayback() else { return }
                if self.applyPendingStartupResumeIfPossible() {
                    self.clearStartupResumeRetryTaskIfCurrent(retryGeneration)
                    return }
            }
            self?.clearStartupResumeRetryTaskIfCurrent(retryGeneration)
        }
    }
    var recoveryTestRunner: PlaybackRecoveryTestRunner {
        if let recoveryTestRunnerStorage { return recoveryTestRunnerStorage }
        let runner = PlaybackRecoveryTestRunner(driver: PlayerRecoveryTestDriver(player: self, metricsID: metricsID))
        recoveryTestRunnerStorage = runner
        return runner
    }
    /// Speculative thumbnails must not compete with the MPV startup/audio gate.
    var canWarmSeekPreview: Bool {
        guard isUsingMPVEngine, !isTerminated, engine.hasMedia, hasPresentedPlayback, isPlaybackSurfaceReady,
            isPlaying, playbackPhase == .playing, !isBuffering, !isUserSeeking, canSeek,
            !isLiveStream, playbackContentMode == .video, errorMessage == nil,
            ActivePlaybackCoordinator.shared.isActive(self), UIApplication.shared.applicationState == .active,
            !isPictureInPictureActive, !PlaybackAudioSession.shared.isDeactivating,
            engine.startupWaitState.reason == .none else { return false }
        let environment = PlaybackEnvironment.current
        guard environment.networkClass == .wifi, !environment.shouldPreferConservativePlayback,
            NetworkPathSnapshot.shared.networkUnavailable == false,
            let snapshot = engine.recoveryBufferSnapshot(), snapshot.bufferObservationAvailable,
            let time = snapshot.currentTime, snapshot.isPlaying else { return false }
        return PlayerSeekPreviewWarmupPolicy.hasSafeBuffer(time: time, ranges: snapshot.bufferedRanges)
    }
    func recoveryTestObservation() -> PlaybackRecoveryTestObservation {
        let snapshot = engine.recoveryBufferSnapshot()
        let environment = PlaybackEnvironment.current
        let issue: String?
        if isTerminated {
            issue = "播放器已退出"
        } else if !ActivePlaybackCoordinator.shared.isActive(self) {
            issue = "当前播放器已切换"
        } else if UIApplication.shared.applicationState != .active {
            issue = "App未处于前台"
        } else if isPictureInPictureActive {
            issue = "请先退出画中画"
        } else if isLiveStream || playbackContentMode != .video {
            issue = "仅支持普通视频播放测试"
        } else if errorMessage != nil {
            issue = "播放器报告播放失败"
        } else { issue = nil }
        let identity = [streamSource.videoURL?.absoluteString ?? "-", streamSource.audioURL?.absoluteString ?? "-",
            String(playbackRate.rawValue), engineDiagnostics.codec ?? "-", engineDiagnostics.resolution ?? "-",
        ].joined(separator: "|")
        return PlaybackRecoveryTestObservation(
            available: !isTerminated && engine.hasMedia && hasPresentedPlayback && canSeek,
            currentTime: snapshot?.currentTime ?? currentTime,
            duration: duration ?? durationHint ?? snapshot?.duration ?? 0, isPlaying: snapshot?.isPlaying ?? isPlaying,
            wantsPlayback: wantsAutoplay, isSeeking: isUserSeeking, isBuffering: isBuffering,
            audioDeactivationPending: PlaybackAudioSession.shared.isDeactivating, issue: issue,
            sourceIdentity: identity, networkClass: String(describing: environment.networkClass))
    }
    private func recoveryBaseline(
        snapshot: PlayerPlaybackSnapshot?, targetTime: TimeInterval?, mode: String, sampleID: String = UUID().uuidString
    ) -> PlaybackRecoveryBaseline {
        PlaybackRecoveryBaseline(
            sampleID: sampleID, build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "-",
            mode: mode, networkClass: String(describing: PlaybackEnvironment.current.networkClass),
            targetTime: targetTime,
            ranges: snapshot?.bufferObservationAvailable == true ? snapshot?.bufferedRanges : nil,
            bufferEvidence: isUsingMPVEngine ? .mpvDemuxerCacheAheadEstimate : .avPlayerLoadedTimeRanges)
    }
    private func recordManualResumePlayRequest() {
        guard var timing = manualResumeRecoveryTiming, let pauseToPlay = timing.beginPlay(at: CACurrentMediaTime())
        else { return }
        let snapshot = engine.recoveryBufferSnapshot()
        timing.baselineContext = recoveryBaseline(
                snapshot: snapshot, targetTime: snapshot?.currentTime, mode: "manualResume", sampleID: timing.sampleID
            ).diagnosticText
        manualResumeRecoveryTiming = timing
        recordManualResumeRecovery("stage=playRequested pauseToPlay=\(String(format: "%.0f", pauseToPlay))ms")
        guard timing.canObserveAdvancingFrame else { return }
        startManualResumeFrameObservation()
    }
    private func startManualResumeFrameObservation() {
        manualResumeFrameObservationTask?.cancel()
        // Observe only this manual resume. The regular 1.2 s UI refresh is too
        // coarse for this metric; do not change its cadence or playback policy.
        manualResumeFrameObservationTask = Task { @MainActor [weak self] in
            let startedAt = CACurrentMediaTime()
            var previousSampleAt = startedAt
            var maximumSampleGap: Double = 0
            for _ in 0..<100 {
                try? await Task.sleep(nanoseconds: 50_000_000)
                guard !Task.isCancelled, let self, !self.isTerminated, let timing = self.manualResumeRecoveryTiming,
                    timing.playRequestedAt != nil else { return }
                let now = CACurrentMediaTime()
                let sampleGap = (now - previousSampleAt) * 1_000
                previousSampleAt = now
                maximumSampleGap = max(maximumSampleGap, sampleGap)
                guard now - startedAt < 5 else { break }
                guard timing.transportPlayingAt != nil else { continue }
                self.recordManualResumeFreshFrame(
                    self.engine.currentRenderedVideoTime(), at: CACurrentMediaTime(), sampleGap: sampleGap,
                    maximumSampleGap: maximumSampleGap)
            }
            guard !Task.isCancelled, let self, self.manualResumeRecoveryTiming?.playRequestedAt != nil else { return }
            self.recordManualResumeRecovery("stage=frameObservationTimeout budget=5000ms sampleInterval=50ms")
            self.manualResumeRecoveryTiming = nil
        }
    }
    private func recordManualResumeTransportPlaying(at now: CFTimeInterval) {
        guard var timing = manualResumeRecoveryTiming, let result = timing.observeTransportPlaying(at: now) else {
            return }
        recordManualResumeRecovery(
            "stage=transportPlaying pauseToPlay=\(String(format: "%.0f", result.pauseToPlayMilliseconds))ms"
                + " playToTransport=\(String(format: "%.0f", result.playToTransportMilliseconds))ms")
        manualResumeRecoveryTiming = timing.canObserveAdvancingFrame ? timing : nil
    }
    private func recordManualResumeFreshFrame(
        _ frameTime: TimeInterval?, at now: CFTimeInterval, sampleGap: Double, maximumSampleGap: Double) {
        guard let timing = manualResumeRecoveryTiming, let result = timing.observeFreshFrame(frameTime, at: now) else {
            return }
        recordManualResumeRecovery(
            "stage=firstAdvancingFrame pauseToFrame=\(String(format: "%.0f", result.pauseToFrameMilliseconds))ms"
                + " playToFrame=\(String(format: "%.0f", result.playToFrameMilliseconds))ms"
                + " frameTime=\(String(format: "%.3f", frameTime ?? 0))"
                + " sampleInterval=50ms sampleGap=\(String(format: "%.0f", sampleGap))ms"
                + " maxSampleGap=\(String(format: "%.0f", maximumSampleGap))ms")
        manualResumeRecoveryTiming = nil
    }
    private func recordManualResumeRecovery(_ message: String) {
        let context = manualResumeRecoveryTiming.map { $0.baselineContext ?? "sampleID=\($0.sampleID)" }
        PlayerMetricsLog.record(.manualResumeRecovery, metricsID: metricsID, title: title,
            message: [message, context].compactMap { $0 }.joined(separator: " "))
    }
    var manualPauseAudioDeactivationSampleID: String? {
        guard let timing = manualResumeRecoveryTiming, timing.playRequestedAt == nil else { return nil }
        return timing.sampleID
    }
    func recordManualPauseAudioDeactivation(milliseconds: Double, succeeded: Bool, sampleID: String? = nil) {
        guard milliseconds.isFinite, milliseconds >= 0, let sampleID = sampleID ?? manualPauseAudioDeactivationSampleID
        else { return }
        PlayerMetricsLog.record(.manualResumeRecovery, metricsID: metricsID, title: title, message:
                "stage=audioSessionDeactivation audioDeactivationMs=\(String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), milliseconds)) succeeded=\(succeeded) sampleID=\(sampleID)"
        )
    }
    func pause(source: String = "unspecified") {
        invalidateReferenceHistoryResume()
        if !isTerminated, hasPresentedPlayback, engine.hasMedia, !isUserSeeking, wantsAutoplay || isPlaying {
            let pausedAt = CACurrentMediaTime()
            let baselineFrameTime = engine.currentRenderedVideoTime()
            manualResumeRecoveryTiming = ManualResumeRecoveryTiming(
                pausedAt: pausedAt, baselineRenderedVideoTime: baselineFrameTime)
            let baseline = baselineFrameTime.map { String(format: "%.3f", $0) } ?? "-"
            recordManualResumeRecovery("stage=paused baselineFrame=\(baseline) source=\(source)")
        } else { manualResumeRecoveryTiming = nil }
        #if DEBUG
            if !isTerminated, hasPresentedPlayback, engine.hasMedia, !isUserSeeking, wantsAutoplay || isPlaying {
                debugManualPauseStartedAt = CACurrentMediaTime()
            }
            engine.debugRecoveryEvent("sessionEnded", fields: ["reason": "pause"])
        #endif
        retainedPausedNativeForBackground = nil
        cancelSeamlessPlaybackHandoffForExplicitPause()
        if audioInterruptionState.isActive {
            audioInterruptionIntent.cancel()
            audioInterruptionState.cancelAutomaticResume()
            recordAudioSessionEvent("interruption=userPause action=cancelAutoResume")
        }
        isPlaybackStoppedForAppBackground = false
        didPrepareStoppedAppBackgroundPlayback = false
        pause(retainingAppBackgroundResumeIntent: false)
    }
    private func cancelSeamlessPlaybackHandoffForExplicitPause() {
        guard let source = seamlessPlaybackHandoffSource else { return }
        seamlessPlaybackHandoffSource = nil
        source.pause()
        ActivePlaybackCoordinator.shared.activate(self)
        engine.setTemporaryAudioSuppressed(false)
    }
    private func pause(retainingAppBackgroundResumeIntent: Bool, usesAppBackgroundPause: Bool = false,
        preservesAppBackgroundSurfaceRecovery: Bool = false) {
        guard !isTerminated else { return }
        if !retainingAppBackgroundResumeIntent {
            navigationAudioSuspension?.shouldResumePlayback = false
            explicitPauseGeneration &+= 1
            cancelReferenceNativeRecovery(preservingDeferredReconnect:true)
            failurePlaybackIntentSnapshot = nil
            shouldResumePlaybackAfterAppBackground = false
            needsPlaybackActivationWhenAppBecomesActive = false
            if !preservesAppBackgroundSurfaceRecovery {
                appBackgroundPlaybackRestoreTime = nil
                cancelAppBackgroundSurfaceRecovery()
            }
        }
        cancelAppBackgroundResumeRecovery()
        cancelScrubSeekTasks(resetUserSeeking: true)
        presentedPlaybackNotPlayingSince = nil
        wantsAutoplay = false
        cancelActivePlaybackTracking()
        if let token = streamSource.resumeMeasurement {
            StartupTapMeasurementLedger.shared.invalidateResumeMeasurement(token,
                reason: retainingAppBackgroundResumeIntent || usesAppBackgroundPause ? "background" : "pause")
        }
        if retainingAppBackgroundResumeIntent || usesAppBackgroundPause {
            engine.pauseForAppBackground()
        } else { engine.pause() }
        isPlaying = false
        isBuffering = false
        playbackPhase = .paused
        invalidatePictureInPicturePlaybackState()
        cancelDeferredStandbyPictureInPictureArming()
        if standbyPiPAnchor != nil {
            syncStandbyPictureInPictureAnchorIfNeeded()
        }
        syncRemotePlaybackControls()
        rescheduleTimeObserverIfNeeded()
    }
    func pauseForNavigation() {
        recoveryTestRunnerStorage?.cancel(reason: "播放页面离开或播放器停止", pausePlayback: false)
        manualResumeRecoveryTiming = nil
        #if DEBUG
            debugManualPauseStartedAt = nil
            engine.debugRecoveryEvent("sessionEnded", fields: ["reason": "systemTransition"])
        #endif
        guard !isTerminated else { return }
        if let token = streamSource.resumeMeasurement {
            StartupTapMeasurementLedger.shared.invalidateResumeMeasurement(token,reason:"navigation")
        }
        explicitPauseGeneration &+= 1
        cancelReferenceNativeRecovery()
        failurePlaybackIntentSnapshot = nil
        hasPublishedNowPlayingInCurrentBackgroundSession = false
        retainedPausedNativeForBackground = nil
        isPlaybackStoppedForAppBackground = false
        didPrepareStoppedAppBackgroundPlayback = false
        shouldResumePlaybackAfterAppBackground = false
        needsPlaybackActivationWhenAppBecomesActive = false
        appBackgroundPlaybackRestoreTime = nil
        cancelAppBackgroundSurfaceRecovery()
        cancelAppBackgroundResumeRecovery()
        silenceAudioForNavigationIfNeeded(appliesImmediateMute: false)
        cancelScrubSeekTasks(resetUserSeeking: true)
        mediaPreparationTask?.cancel()
        mediaPreparationTask = nil
        mediaPreparationGeneration &+= 1
        wantsAutoplay = false
        cancelActivePlaybackTracking()
        engine.suspendForNavigation()
        isPlaying = false
        isBuffering = false
        playbackPhase = .paused
        invalidatePictureInPicturePlaybackState()
        cancelDeferredStandbyPictureInPictureArming()
        if standbyPiPAnchor != nil {
            syncStandbyPictureInPictureAnchorIfNeeded()
        }
        syncRemotePlaybackControls()
        rescheduleTimeObserverIfNeeded()
    }
    func pendingNavigationResumeState() -> (resumeTime: TimeInterval, shouldResumePlayback: Bool)? {
        guard let navigationAudioSuspension else { return nil }
        return (navigationAudioSuspension.resumeTime, navigationAudioSuspension.shouldResumePlayback)
    }
    func prepareForVisualPlaybackTransition() {
        guard !isTerminated else { return }
        hasPublishedNowPlayingInCurrentBackgroundSession = false
        shouldResumePlaybackAfterAppBackground = false
        appBackgroundPlaybackRestoreTime = nil
        cancelAppBackgroundSurfaceRecovery()
        silenceAudioForNavigationIfNeeded()
        cancelScrubSeekTasks(resetUserSeeking: true)
        ActivePlaybackCoordinator.shared.deactivate(self)
        PlayerRemoteControlSession.shared.clearIfCurrent(self)
        wantsAutoplay = false
        cancelActivePlaybackTracking()
        isPreparing = false
        isBuffering = false
        if engine.hasMedia {
            let snapshot = engine.snapshot(durationHint: durationHint)
            isPlaying = snapshot.isPlaying
            playbackPhase = snapshot.isPlaying ? .playing : .paused
        } else {
            isPlaying = false
            playbackPhase = .idle
        }
        invalidatePictureInPicturePlaybackState()
        rescheduleTimeObserverIfNeeded()
    }
    @discardableResult func restoreAudioAfterCancelledNavigation(
        deferUntilSurfaceAttach: Bool = false, callerStartsPlayback: Bool = false
    ) -> Bool {
        guard !isTerminated, let suspension = navigationAudioSuspension else { return false }
        guard suspension.engineID == ObjectIdentifier(engine) else {
            navigationAudioSuspension = nil
            return false
        }
        // The visible route can claim its own pending return even during a transient inactive
        // scene phase. The claim is not permission to start playback until actually foreground.
        if deferUntilSurfaceAttach, expectsForegroundLocalVideoDisplay(ignoringTemporaryApplicationState: true),
            !isPlaybackStoppedForAppBackground {
            if !ActivePlaybackCoordinator.shared.isActive(self) { ActivePlaybackCoordinator.shared.activate(self) }
            navigationAudioSuspension?.restoreRequested = true
        }
        guard surfaceView != nil else { return false }
        let mayResume = !audioInterruptionState.isActive && !isPlaybackStoppedForAppBackground
            && allowsPlaybackInCurrentApplicationState
        guard navigationAudioSuspension?.restoreRequested != true || (mayResume && expectsForegroundLocalVideoDisplay
            && ActivePlaybackCoordinator.shared.isActive(self)) else { return false }
        navigationAudioSuspension = nil
        if !ActivePlaybackCoordinator.shared.isActive(self) { ActivePlaybackCoordinator.shared.activate(self) }
        // Restore target controls for engines with destructive suppression, then release the
        // separate temporary gate used by MPV/AVPlayer, without disturbing other owners.
        engine.setVolume(suspension.volume)
        engine.setMuted(suspension.isMuted)
        if !isSuppressingAudioForStartupFirstFrame, !isStandbyPrewarm,
            !isUserSeeking, pendingUserSeekRevealTargetTime == nil, !hasPendingSeamlessPlaybackHandoff {
            engine.setTemporaryAudioSuppressed(false)
        }
        let snapshot = engine.snapshot(durationHint: durationHint)
        let alreadyPlaying = wantsAutoplay && snapshot.isPlaying
        let shouldStart = suspension.shouldResumePlayback && mayResume && !callerStartsPlayback
        if shouldStart { wantsAutoplay = true }
        let current = max(snapshot.currentTime ?? 0, currentTime)
        if NavigationAudioSuspension.shouldSeekForwardOnRestore(
            shouldStart: shouldStart,
            alreadyPlaying: alreadyPlaying,
            resumeTime: suspension.resumeTime,
            currentTime: current,
            tolerance: forcedPlaybackTimeGuardTolerance)
        {
            // A successful seek already resumes a player with autoplay intent.
            if applyStartupResumeTime(suspension.resumeTime, reason: "cancelledNavigation") { return true }
        }
        if shouldStart, !alreadyPlaying, engine.hasMedia, canActivatePlayback() {
            resumePreparedPlaybackAfterSeek()
        }
        return true
    }
    @discardableResult private func completeDeferredNavigationReturnIfPossible() -> Bool {
        guard navigationAudioSuspension?.restoreRequested == true,
            ActivePlaybackCoordinator.shared.isActive(self) else { return false }
        return restoreAudioAfterCancelledNavigation()
    }
    func setPlaybackIntent(_ shouldAutoplay: Bool) {
        guard !isTerminated else { return }
        if !shouldAutoplay, audioInterruptionState.isActive {
            audioInterruptionIntent.cancel()
            audioInterruptionState.cancelAutomaticResume()
            recordAudioSessionEvent("interruption=explicitPauseIntent action=cancelAutoResume")
        }
        wantsAutoplay = shouldAutoplay
        if !shouldAutoplay {
            explicitPauseGeneration &+= 1
            navigationAudioSuspension?.shouldResumePlayback = false
            cancelScrubSeekTasks(resetUserSeeking: true)
            cancelActivePlaybackTracking()
            isPlaying = false
            isBuffering = false
            playbackPhase = engine.hasMedia ? .paused : .idle
            syncRemotePlaybackControls()
            rescheduleTimeObserverIfNeeded()
        }
    }
    func setInitialManualPlaybackPrompt(_ isAwaitingManualPlayback: Bool) {
        guard !isTerminated else { return }
        isAwaitingInitialManualPlayback = isAwaitingManualPlayback
    }
    func setRelatedVideoReturnPlaybackPrompt(_ isAwaitingPlayback: Bool) {
        guard !isTerminated else { return }
        isAwaitingRelatedVideoReturnPlayback = isAwaitingPlayback
    }
    var showsExplicitPlaybackStartControl: Bool {
        isAwaitingInitialManualPlayback || isAwaitingRelatedVideoReturnPlayback
    }
    func suspendForNavigation() {
        recoveryTestRunnerStorage?.cancel(reason: "播放页面离开或播放器停止", pausePlayback: false)
        #if DEBUG
            debugManualPauseStartedAt = nil
            engine.debugRecoveryEvent("sessionEnded", fields: ["reason": "systemTransition"])
        #endif
        guard !isTerminated else { return }
        cancelPreparationAndStartupTasks()
        pauseForNavigation()
    }
    func stop(reason: PlayerStopReason = .navigation) {
        playbackClock.seekUndo.reset()
        setFullscreenScreenLocked(false)
        recoveryTestRunnerStorage?.cancel(reason: "播放页面离开或播放器停止", pausePlayback: false)
        manualResumeRecoveryTiming = nil
        #if DEBUG
            debugManualPauseStartedAt = nil
            engine.debugRecoveryEvent("sessionEnded", fields: ["reason": "systemTransition"])
        #endif
        guard !isStopping else { return }
        if isTerminated {
            ActivePlaybackCoordinator.shared.deactivate(self)
            return }
        isStopping = true
        isTerminated = true
        presentedPlaybackNotPlayingSince = nil
        cancelReferenceNativeRecovery()
        // A deliberate handoff moves the presentation lease before old-player
        // stop. Only the VM still owning that exact lease can retire it.
        if referencePlaybackContext?.owns(ownerID: referencePlaybackOwnerID) == true {
            invalidateReferenceHistoryResume()
        }
        referencePlaybackContext?.retire(ownerID: referencePlaybackOwnerID)
        isHybridMiniPlayerHandoffTarget = false
        isCustomPictureInPictureStarting = false
        isSwappedToAVPlayerForMPVBackgroundPiP = false
        needsRestoreMPVOnForeground = false
        didFailStandbyPiPHandoff = false
        standbyPiPPendingResumeTime = nil
        standbyPiPHandoffTask?.cancel()
        standbyPiPHandoffTask = nil
        standbyPiPReturnToMPVTask?.cancel()
        standbyPiPReturnToMPVTask = nil
        standbyPiPBackgroundGraceTask?.cancel()
        standbyPiPBackgroundGraceTask = nil
        endStandbyPiPBackgroundTask()
        deactivateStandbyPictureInPictureAnchor()
        speedBoostModel.end(reason: .terminated, playerViewModel: self, showPlaybackControls: {})
        retainedPausedNativeForBackground = nil
        isPlaybackStoppedForAppBackground = false
        didPrepareStoppedAppBackgroundPlayback = false
        shouldResumePlaybackAfterAppBackground = false
        needsPlaybackActivationWhenAppBecomesActive = false
        appBackgroundPlaybackRestoreTime = nil
        cancelAppBackgroundSurfaceRecovery()
        engineCallbackGeneration &+= 1
        mediaPreparationGeneration &+= 1
        cancelAppBackgroundResumeRecovery()
        cancelScrubSeekTasks(resetUserSeeking: true)
        cancelPreparationAndStartupTasks()
        cancelActivePlaybackTracking()
        cancelStartupResumeRetryTask()
        cancelPictureInPictureStartRetryTask()
        pictureInPictureInlineRecoveryTask?.cancel()
        pictureInPictureInlineRecoveryTask = nil
        audioSessionCancellables.removeAll()
        appLifecycleCancellables.removeAll()
        hasPublishedNowPlayingInCurrentBackgroundSession = false
        airPlayRouteCancellable = nil
        airPlayDirectSwitchTask?.cancel()
        airPlayDirectSwitchTask = nil
        airPlayDirectStreamURL = nil
        isSwitchingAirPlayDirectStream = false
        isUsingAirPlayDirectStream = false
        airPlayDirectStreamErrorMessage = nil
        airPlayDirectStreamQuality = nil
        airPlayDirectStreamQualityTitle = nil
        airPlayAvailableQualities = []
        isExternalPlaybackActivePublished = false
        suppressesAutomaticAirPlayExternalPlayback = false
        resolveAirPlayDirectStream = nil
        audioInterruptionIntent.cancel()
        audioInterruptionState.reset()
        sponsorBlockSkipReportTasks.values.forEach { $0.cancel() }
        sponsorBlockSkipReportTasks.removeAll()
        sponsorBlockNoticeDismissTask?.cancel()
        sponsorBlockNoticeDismissTask = nil
        recentSponsorBlockSkipNotice = nil
        navigationAudioSuspension = nil
        isSuppressingAudioForStartupFirstFrame = false
        seamlessPlaybackHandoffSource = nil
        timeObserver?.invalidate()
        timeObserver = nil
        wantsAutoplay = false
        onPlaybackFailure = nil
        onPlaybackFailureWithReason = nil
        onExplicitRetryRequested = nil
        onExplicitReferenceReconnectReopen=nil;referenceReconnectReopenTarget=nil
        onAcceptedLocalAudioSeekRetired = nil
        onBufferingPressure = nil
        onFirstFramePresented = nil
        onPictureInPictureDidStart = nil
        onPictureInPictureDidStop = nil
        onPictureInPictureFailedToStart = nil
        onSponsorBlockSegmentSkipped = nil
        Self.detachAndStopEngine(engine)
        surfaceView?.detachPlayerSurface()
        surfaceReadinessResetTask?.cancel()
        surfaceReadinessResetTask = nil
        ActivePlaybackCoordinator.shared.unregister(self)
        referenceStandbyReceipt=nil;referenceStandbyOwnerCurrent=nil;referenceStandbySecurityOwner=nil;referenceStandbyCatalog=nil;referenceStandbyBound=false
        isStandbyPrewarm = false
        isStandbyReady = false
        isPlaying = false
        isPreparing = false
        isBuffering = false
        errorMessage = nil
        loadingProgress = 0
        hasPresentedPlayback = false
        isPlaybackSurfaceReady = false
        isCurrentPlaybackSurfaceReadyForDisplay = false
        currentTime = 0
        playbackClock.reset()
        playbackPhase = .idle
        PlayerRemoteControlSession.shared.clearIfCurrent(self)
        recoveryAttemptCount = 0
        bufferingCount = 0
        startupBufferCount = 0
        startupStallCount = 0
        rebufferCount = 0
        didSuspendDuringStartup = false
        didTriggerStartupStallPressure = false
        lastBufferingPressureReason = "rebuffer"
        lastBufferingPressureNotificationCount = 0
        cancelStartupStallTimers()
        forcedPlaybackTimeGuard = nil
        lastSeekBufferReadyMetricID = nil
        clearPendingUserSeekRevealTarget()
        didRecordFirstFrameEvent = false
        pendingEngineFirstFrameTime = nil
        invalidatePictureInPicturePlaybackState()
        isStopping = false
    }
    private func cancelScrubSeekTasks(resetUserSeeking: Bool) {
        let hadCommittedRevealMute = committedSeekRevealAudioPermit != nil
        committedSeekRevealAudioPermit = nil
        scrubExternalAudioEpoch = nil
        scrubSeekGeneration &+= 1
        scrubSeekTask?.cancel()
        scrubSeekTask = nil
        cancelLiveScrubPreview()
        if resetUserSeeking, isUserSeeking || hadCommittedRevealMute {
            let wasSeeking = isUserSeeking
            isUserSeeking = false
            shouldResumePlaybackAfterUserScrub = false
            clearPendingUserSeekRevealTarget()
            // A pause just before delayed UI reveal also retires this seek's mute,
            // without undoing a separate newer startup/navigation suppression.
            if wasSeeking || (navigationAudioSuspension == nil && !isSuppressingAudioForStartupFirstFrame
                && !isStandbyPrewarm && !hasPendingSeamlessPlaybackHandoff) {
                engine.setTemporaryAudioSuppressed(false)
            }
        }
        clearActiveUserScrubInteraction()
    }
    func cancelLiveScrubPreview() {
        pendingLivePreview = nil
        lastLiveScrubDispatchedAt = 0
        liveScrubPreviewGeneration &+= 1
        liveScrubPreviewTask?.cancel()
        liveScrubPreviewTask = nil
        engine.cancelLiveScrubPreview()
    }
    func updateLiveScrubPreview(toProgress progress: Double, horizontalVelocity: CGFloat = 0) {
        guard !isTerminated, isUserSeeking, usesNativePlaybackSurfaceController, engine.hasMedia else { return }
        let clampedProgress = min(max(progress, 0), 1)
        let resolvedDuration =
            duration ?? durationHint ?? playbackClock.duration ?? engine.snapshot(durationHint: durationHint).duration
            ?? 0
        guard resolvedDuration > 0 else { return }
        guard clampedProgress.isFinite, resolvedDuration.isFinite else { return }
        pendingLivePreview = (clampedProgress, resolvedDuration)
        // One latest target, one deadline; finger events never postpone the deadline.
        guard liveScrubPreviewTask == nil else { return }
        let remaining = 0.075 - (CACurrentMediaTime() - lastLiveScrubDispatchedAt)
        if remaining <= 0 {
            dispatchLatestBufferedScrubPreview()
        } else {
            let generation = liveScrubPreviewGeneration
            liveScrubPreviewTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                guard let self, !Task.isCancelled, self.liveScrubPreviewGeneration == generation else { return }
                self.liveScrubPreviewTask = nil
                self.dispatchLatestBufferedScrubPreview()
            }
        }
    }
    private func dispatchLatestBufferedScrubPreview() {
        guard let target = pendingLivePreview else { return }
        pendingLivePreview = nil
        guard !isTerminated, isUserSeeking, engine.hasMedia else { return }
        lastLiveScrubDispatchedAt = CACurrentMediaTime()
        // The decoder may preview only buffered media; release still uses the exact seek path.
        guard engine.isTimeBuffered(target.progress * target.duration) else { return }
        didDispatchLiveScrubPreview = true
        engine.scrubLivePreview(toProgress: target.progress, duration: target.duration)
    }
    private func clearActiveUserScrubInteraction() {
        activeUserScrubSource = nil
        activeUserScrubStartedAt = nil
        userScrubOriginTime = nil
        didDispatchLiveScrubPreview = false
    }
    private func recordScrubInteraction(source: PlayerScrubInteractionSource, result: String, progress: Double? = nil,
        elapsedMilliseconds: Double? = nil) {
        var parts = ["scrub", "source=\(source.rawValue)", "result=\(result)"]
        if let progress { parts.append("progress=\(String(format: "%.3f", min(max(progress, 0), 1)))") }
        if let elapsedMilliseconds { parts.append("elapsed=\(String(format: "%.0fms", elapsedMilliseconds))") }
        PlayerMetricsLog.record(.seek, metricsID: metricsID, title: title, message: parts.joined(separator: " "))
    }
    @discardableResult func togglePlayback(source: String = "unspecified") -> Bool {
        guard !isTerminated else { return false }
        let snapshot = engine.snapshot(durationHint: durationHint)
        let shouldPause = wantsAutoplay || isPlaying || (snapshot.isPlaying && playbackPhase != .paused)
        if shouldPause {
            pause(source: source)
            return false
        } else {
            playFromUserInteraction()
            return wantsAutoplay && errorMessage == nil
        }
    }
    func playFromUserInteraction() {
        guard !isTerminated else { return }
        if referenceDeferredReconnect != nil {
            ActivePlaybackCoordinator.shared.activate(self)
            if resumeReferenceDeferredReconnect(explicitUserRetry:true){return}
        }
        if referenceReconnectReopenTarget != nil,reopenReferenceAfterConsumedReconnectOnExplicitRequest(){return}
        recordManualResumePlayRequest()
        play()
    }
    func retryPlaybackFromError() {
        guard !isTerminated else { return }
        ActivePlaybackCoordinator.shared.activate(self)
        if referenceDeferredReconnect != nil,resumeReferenceDeferredReconnect(explicitUserRetry:true){return}
        if referenceReconnectReopenTarget != nil,reopenReferenceAfterConsumedReconnectOnExplicitRequest(){return}
        recoveryAttemptCount = 0
        resetPlaybackRecoveryWaitTracking()
        if let context=referencePlaybackContext {
            cancelReferenceNativeRecovery()
            guard context.resetExplicitRecovery(ownerID:referencePlaybackOwnerID) else{return}
            if let candidate=engine as? MPVPlayerRenderingEngine {
                context.configureReferenceMPV(candidate,ownerCurrent:{[weak self,weak context] in
                    guard let self,let context else{return false};return self.referencePlaybackContext===context && context.owns(ownerID:self.referencePlaybackOwnerID)
                })
            }
        }
        wantsAutoplay = true
        errorMessage = nil
        lastFailureReason = nil
        onExplicitRetryRequested?()
        if engine.hasMedia {
            isBuffering = hasPresentedPlayback
            isPreparing = !hasPresentedPlayback
            playbackPhase = hasPresentedPlayback ? .recovering : .preparing
            rebuildMediaAfterPlaybackInterruption(explicitReferenceRetry:referencePlaybackContext != nil)
        } else {
            playFromUserInteraction()
        }
    }
    @discardableResult func jumpToLiveEdge() -> Bool {
        guard !isTerminated, isLiveStream else { return false }
        guard engine.hasMedia else {
            play()
            return false
        }
        restoreAudioAfterCancelledNavigation(callerStartsPlayback: true)
        ActivePlaybackCoordinator.shared.activate(self)
        wantsAutoplay = true
        errorMessage = nil
        lastFailureReason = nil
        engine.play()
        guard let time = engine.seekToLiveEdge() else {
            refreshPlaybackState()
            return false
        }
        updatePlaybackTime(time, force: true, countsAsNaturalPlayback: false, isExplicitSeek: true)
        PlayerMetricsLog.record(
            .seek, metricsID: metricsID, title: title, message: "liveEdge target=\(String(format: "%.2fs", time))")
        invalidatePictureInPicturePlaybackState()
        syncRemotePlaybackControls()
        rescheduleTimeObserverIfNeeded(force: true)
        return true
    }
    func seek(to progress: Double) {
        guard !isTerminated else { return }
        if handleParkedReferenceReconnectSeek(progress:progress){return}
        guard engine.hasMedia else { return }
        markUserSeekIntent()
        let signpostState = PlayerMetricsLog.beginSignpostedInterval(
            "PlayerSeek", message: "mode=tap target=\(String(format: "%.3f", progress))")
        let userSeekStart = CACurrentMediaTime()
        let baselineSnapshot = engine.recoveryBufferSnapshot()
        let baselineDuration = duration ?? durationHint ?? baselineSnapshot?.duration ?? 0
        let recoveryBaselineContext = recoveryBaseline(snapshot: baselineSnapshot,
            targetTime: baselineDuration > 0 ? min(max(progress, 0), 1) * baselineDuration : nil,
            mode: wantsAutoplay || isPlaying || baselineSnapshot?.isPlaying == true ? "seekPlaying" : "seekPaused"
        ).diagnosticText
        var signpostMessage = "mode=tap pending"
        defer { PlayerMetricsLog.endSignpostedInterval("PlayerSeek", signpostState, message: signpostMessage) }
        if let time = engine.seek(toProgress: progress, duration: duration) {
            lastExplicitSeekTarget = time
            updatePlaybackTime(time, force: true, countsAsNaturalPlayback: false, isExplicitSeek: true)
            beginSeekRecoveryTracking(
                reason: "tap", targetTime: time, targetProgress: progress, startedAt: userSeekStart,
                engineElapsedMilliseconds: nil, baselineContext: recoveryBaselineContext)
            self.recordSeekTransition(reason: "tap", targetTime: time, targetProgress: progress,
                totalElapsedMilliseconds: PlayerMetricsLog.elapsedMilliseconds(since: userSeekStart),
                engineElapsedMilliseconds: nil, baselineContext: recoveryBaselineContext)
            signpostMessage =
                "mode=tap target=\(String(format: "%.3f", progress)) applied=\(String(format: "%.2f", time))"
        } else { signpostMessage = "mode=tap target=\(String(format: "%.3f", progress)) skipped" }
        invalidatePictureInPicturePlaybackState()
    }
    private var currentScrubExternalAudioEpoch: UInt64? {
        (engine as? MPVPlayerRenderingEngine)?.committedSeekExternalAudioEpoch
    }
    private func canResumeCommittedScrub(externalAudioEpoch: UInt64?) -> Bool {
        guard canActivatePlayback(), engine.hasMedia, !audioInterruptionState.isActive,
              navigationAudioSuspension == nil, !isPlaybackStoppedForAppBackground else { return false }
        return currentScrubExternalAudioEpoch == externalAudioEpoch
    }
    /// Only the current media/seek owner can restart muted transport while a
    /// seek-reveal snapshot is held. The actual mute remains in the renderer.
    func allowsCommittedSeekRevealAudioActivation(for candidate: PlayerRenderingEngine) -> Bool {
        guard engine === candidate, let permit = committedSeekRevealAudioPermit,
              permit.scrubGeneration == scrubSeekGeneration,
              permit.seekIntentGeneration == explicitSeekGeneration,
              permit.pauseGeneration == explicitPauseGeneration,
              permit.engineGeneration == engineCallbackGeneration,
              wantsAutoplay else { return false }
        return canResumeCommittedScrub(externalAudioEpoch: permit.externalAudioEpoch)
    }

    func seekAfterSliderCommit(to progress: Double) {
        guard !isTerminated else { return }
        if handleParkedReferenceReconnectSeek(progress:progress){return}
        guard engine.hasMedia else { return }
        cancelLiveScrubPreview()
        cancelDeferredBufferingIndicator()
        playbackRecoveryWatchdogTask?.cancel()
        playbackRecoveryWatchdogTask = nil
        let seekContext = beginUserSeekContext(progress: progress)
        #if DEBUG
            debugManualPauseStartedAt = nil
            engine.debugBeginRecoveryTrace(type: "userSeek", at: seekContext.userSeekStart,
                fields: ["rawTarget": seekContext.optimisticTargetTime.map { String($0) } ?? "-",
                    "wasPlayingBeforeSeek": String(seekContext.shouldResumeAfterSeek), ])
        #endif
        let scrubSource = activeUserScrubSource
        let scrubElapsed = activeUserScrubStartedAt.map { PlayerMetricsLog.elapsedMilliseconds(since: $0) }
        clearActiveUserScrubInteraction()
        if let scrubSource {
            recordScrubInteraction(
                source: scrubSource, result: "commit", progress: seekContext.targetProgress, elapsedMilliseconds: scrubElapsed)
        }
        let signpostState = PlayerMetricsLog.beginSignpostedInterval(
            "PlayerSeek", message: "mode=slider target=\(String(format: "%.3f", seekContext.targetProgress))")
        isUserSeeking = true
        isPreparing = false
        isBuffering = true
        loadingProgress = hasPresentedPlayback ? max(loadingProgress, 0.22) : max(loadingProgress, 0.78)
        playbackPhase = .seeking
        engine.setTemporaryAudioSuppressed(true)
        isPlaying = false
        if let optimisticTargetTime = seekContext.optimisticTargetTime {
            setPendingUserSeekRevealTarget(optimisticTargetTime)
            _ = updatePlaybackTime(
                optimisticTargetTime, force: true, countsAsNaturalPlayback: false, isExplicitSeek: true)
        }
        engine.pauseForUserScrub()
        rescheduleTimeObserverIfNeeded(force: true)
        scheduleCommittedScrubSeekTask(
            isSliderCommit: true, targetProgress: seekContext.targetProgress, resolvedDuration: seekContext.resolvedDuration,
            optimisticTargetTime: seekContext.optimisticTargetTime, shouldResumeAfterSeek: seekContext.shouldResumeAfterSeek,
            externalAudioEpoch: seekContext.externalAudioEpoch,
            recoveryBaselineContext: seekContext.recoveryBaselineContext, userSeekStart: seekContext.userSeekStart,
            generation: seekContext.generation, signpostState: signpostState)
        invalidatePictureInPicturePlaybackState()
    }
    private struct UserSeekContext {
        let shouldResumeAfterSeek: Bool
        let externalAudioEpoch: UInt64?
        let generation: Int
        let targetProgress: Double
        let resolvedDuration: TimeInterval
        let optimisticTargetTime: TimeInterval?
        let recoveryBaselineContext: String
        let userSeekStart: CFTimeInterval
    }
    private func beginUserSeekContext(progress: Double) -> UserSeekContext {
        markUserSeekIntent()
        cancelSeekRecoveryTracking()
        let initialSnapshot = engine.snapshot(durationHint: durationHint)
        // A delayed decoder/first-frame callback can make the visible phase
        // look playing after an explicit pause. Only user playback intent (or
        // the saved intent of the still-current drag) may authorize a resume.
        let shouldResumeAfterSeek = wantsAutoplay || (isUserSeeking && shouldResumePlaybackAfterUserScrub)
        let externalAudioEpoch = isUserSeeking
            ? (scrubExternalAudioEpoch ?? currentScrubExternalAudioEpoch) : currentScrubExternalAudioEpoch
        scrubExternalAudioEpoch = externalAudioEpoch
        committedSeekRevealAudioPermit = nil
        shouldResumePlaybackAfterUserScrub = shouldResumeAfterSeek
        wantsAutoplay = false
        scrubSeekGeneration &+= 1
        let generation = scrubSeekGeneration
        let targetProgress = min(max(progress, 0), 1)
        let userSeekStart = CACurrentMediaTime()
        let resolvedDuration = duration ?? durationHint ?? playbackClock.duration ?? initialSnapshot.duration ?? 0
        let optimisticTargetTime = resolvedDuration > 0 ? targetProgress * resolvedDuration : nil
        lastExplicitSeekTarget = optimisticTargetTime
        let recoveryBaselineContext = recoveryBaseline(snapshot: initialSnapshot, targetTime: optimisticTargetTime,
            mode: shouldResumeAfterSeek ? "seekPlaying" : "seekPaused").diagnosticText
        return UserSeekContext(
            shouldResumeAfterSeek: shouldResumeAfterSeek, externalAudioEpoch: externalAudioEpoch,
            generation: generation, targetProgress: targetProgress, resolvedDuration: resolvedDuration,
            optimisticTargetTime: optimisticTargetTime, recoveryBaselineContext: recoveryBaselineContext,
            userSeekStart: userSeekStart)
    }
    private func scheduleCommittedScrubSeekTask(
        isSliderCommit: Bool, targetProgress: Double, resolvedDuration: TimeInterval,
        optimisticTargetTime: TimeInterval?, shouldResumeAfterSeek: Bool, externalAudioEpoch: UInt64?,
        recoveryBaselineContext: String, userSeekStart: CFTimeInterval, generation: Int,
        signpostState: OSSignpostIntervalState) {
        let mode = isSliderCommit ? "slider" : "scrub"
        let seekIntentGeneration = explicitSeekGeneration
        let pauseGeneration = explicitPauseGeneration
        let engineGeneration = engineCallbackGeneration
        scrubSeekTask?.cancel()
        scrubSeekTask = Task(priority: .userInitiated) { @MainActor [weak self] in
            guard let self else {
                PlayerMetricsLog.endSignpostedInterval("PlayerSeek", signpostState, message: "mode=\(mode) cancelled")
                return }
            var signpostMessage = "mode=\(mode) waiting"
            defer {
                if self.scrubSeekGeneration == generation {
                    self.scrubSeekTask = nil
                    self.rescheduleTimeObserverIfNeeded(force: true)
                }
                PlayerMetricsLog.endSignpostedInterval("PlayerSeek", signpostState, message: signpostMessage)
            }
            if !isSliderCommit, !self.usesNativePlaybackSurfaceController {
                try? await Task.sleep(nanoseconds: self.seekCoalescingDelayNanoseconds)
                guard !Task.isCancelled, !self.isTerminated, self.scrubSeekGeneration == generation,
                      self.explicitSeekGeneration == seekIntentGeneration,
                      self.explicitPauseGeneration == pauseGeneration,
                      self.engineCallbackGeneration == engineGeneration else {
                    signpostMessage = "mode=\(mode) cancelled"
                    return }
            }
            guard !Task.isCancelled, !self.isTerminated, self.scrubSeekGeneration == generation,
                  self.explicitSeekGeneration == seekIntentGeneration,
                  self.explicitPauseGeneration == pauseGeneration,
                  self.engineCallbackGeneration == engineGeneration else {
                signpostMessage = "mode=\(mode) cancelled"
                return }
            let engineSeekStart = CACurrentMediaTime()
            let seekDuration = resolvedDuration > 0 ? resolvedDuration : self.duration
            var appliedTime = await self.engine.seekAfterUserScrub(toProgress: targetProgress, duration: seekDuration)
            var seekReason = isSliderCommit
                ? (shouldResumeAfterSeek ? "slider-engine-resume" : "slider-engine") : "scrub-engine"
            guard !Task.isCancelled, !self.isTerminated, self.scrubSeekGeneration == generation,
                      self.explicitSeekGeneration == seekIntentGeneration,
                      self.explicitPauseGeneration == pauseGeneration,
                      self.engineCallbackGeneration == engineGeneration else {
                signpostMessage = "mode=\(mode) cancelled"
                return }
            if appliedTime == nil,
                let fallbackTarget = optimisticTargetTime ?? (self.currentTime > 0 ? self.currentTime : nil) {
                appliedTime = self.engine.seek(toTime: fallbackTarget)
                if appliedTime != nil { seekReason = "\(mode)-fallback" }
            }
            let totalElapsed = PlayerMetricsLog.elapsedMilliseconds(since: userSeekStart)
            let engineElapsed = PlayerMetricsLog.elapsedMilliseconds(since: engineSeekStart)
            guard !Task.isCancelled, !self.isTerminated, self.scrubSeekGeneration == generation,
                      self.explicitSeekGeneration == seekIntentGeneration,
                      self.explicitPauseGeneration == pauseGeneration,
                      self.engineCallbackGeneration == engineGeneration else {
                signpostMessage = "mode=\(mode) cancelled"
                return }
            if appliedTime == nil {
                signpostMessage = "mode=\(mode) target=\(String(format: "%.3f", targetProgress)) skipped"
                self.isUserSeeking = false
                self.isBuffering = false
                self.shouldResumePlaybackAfterUserScrub = false
                self.scrubExternalAudioEpoch = nil
                self.clearPendingUserSeekRevealTarget()
                self.engine.setTemporaryAudioSuppressed(false)
                if shouldResumeAfterSeek, self.canResumeCommittedScrub(externalAudioEpoch: externalAudioEpoch) {
                    self.resumePlaybackAfterUserSeek()
                } else {
                    self.refreshPlaybackState()
                }
                return }
            if let appliedTime {
                self.lastExplicitSeekTarget = appliedTime
                if !self.usesNativePlaybackSurfaceController { self.setPendingUserSeekRevealTarget(appliedTime) }
                self.updatePlaybackTime(appliedTime, force: true, countsAsNaturalPlayback: false, isExplicitSeek: true)
                if shouldResumeAfterSeek {
                    self.beginSeekRecoveryTracking(
                        reason: seekReason, targetTime: appliedTime, targetProgress: targetProgress,
                        startedAt: userSeekStart, engineElapsedMilliseconds: engineElapsed,
                        baselineContext: recoveryBaselineContext)
                }
            }
            self.recordSeekTransition(reason: seekReason, targetTime: appliedTime, targetProgress: targetProgress,
                totalElapsedMilliseconds: totalElapsed, engineElapsedMilliseconds: engineElapsed,
                baselineContext: recoveryBaselineContext)
            signpostMessage =
                "mode=\(mode) target=\(String(format: "%.3f", targetProgress)) applied=\(String(format: "%.2f", appliedTime ?? 0)) total=\(String(format: "%.1f", totalElapsed))ms engine=\(String(format: "%.1f", engineElapsed))ms reason=\(seekReason)"
            if !isSliderCommit {
                self.playbackRecoveryWatchdogTask?.cancel()
                self.playbackRecoveryWatchdogTask = nil
            }
            self.finishCommittedUserSeek(
                shouldResumeAfterSeek: shouldResumeAfterSeek, externalAudioEpoch: externalAudioEpoch,
                clearPendingReveal: isSliderCommit,
                seekReason: seekReason, appliedTime: appliedTime, targetProgress: targetProgress,
                startedAt: userSeekStart, engineElapsedMilliseconds: engineElapsed,
                baselineContext: recoveryBaselineContext)
        }
    }
    /// True while an interactive scrub temporarily pauses/mutes transport for a
    /// playing player (not navigation-suspended or user-paused).
    var preservesPlaybackIntentDuringUserScrub: Bool {
        isUserSeeking && shouldResumePlaybackAfterUserScrub && navigationAudioSuspension == nil
    }

    private func finishCommittedUserSeek(
        shouldResumeAfterSeek: Bool, externalAudioEpoch: UInt64?, clearPendingReveal: Bool,
        seekReason: String, appliedTime: TimeInterval?, targetProgress: Double, startedAt: CFTimeInterval,
        engineElapsedMilliseconds: Double, baselineContext: String) {
        isPreparing = false
        if shouldResumeAfterSeek, canResumeCommittedScrub(externalAudioEpoch: externalAudioEpoch) {
            if engine.needsMediaRecovery {
                committedSeekRevealAudioPermit = nil
                scrubExternalAudioEpoch = nil
                cancelSeekRecoveryTracking()
                isUserSeeking = false
                shouldResumePlaybackAfterUserScrub = false
                clearPendingUserSeekRevealTarget()
                engine.setTemporaryAudioSuppressed(false)
                if let appliedTime, appliedTime.isFinite, appliedTime >= 0 {
                    _ = updatePlaybackTime(appliedTime, force: true, countsAsNaturalPlayback: false, isExplicitSeek: true)
                }
                resumePlaybackAfterUserSeek()
                return
            }
            if usesNativePlaybackSurfaceController {
                isUserSeeking = false
                isBuffering = false
                clearPendingUserSeekRevealTarget()
                engine.setTemporaryAudioSuppressed(false)
            } else {
                isBuffering = true
                loadingProgress = max(loadingProgress, 0.86)
                playbackPhase = .seeking
                if let externalAudioEpoch {
                    committedSeekRevealAudioPermit = .init(scrubGeneration: scrubSeekGeneration,
                        seekIntentGeneration: explicitSeekGeneration,
                        pauseGeneration: explicitPauseGeneration, engineGeneration: engineCallbackGeneration,
                        externalAudioEpoch: externalAudioEpoch)
                }
            }
            shouldResumePlaybackAfterUserScrub = false
            resumePlaybackAfterUserSeek()
        } else {
            committedSeekRevealAudioPermit = nil
            scrubExternalAudioEpoch = nil
            cancelSeekRecoveryTracking()
            #if DEBUG
                if clearPendingReveal {
                    engine.debugRecoveryEvent("uiReveal", fields: ["reason": "pausedSeekOverlayRemoved"])
                }
            #endif
            if isUserSeeking { isUserSeeking = false }
            isBuffering = false
            shouldResumePlaybackAfterUserScrub = false
            wantsAutoplay = false
            isPlaying = false
            playbackPhase = .paused
            clearPendingUserSeekRevealTarget()
            refreshPlaybackState()
            if let appliedTime {
                pendingPausedSeekRecoveryMetric = PendingSeekRecoveryMetric(
                    reason: seekReason, targetTime: appliedTime, targetProgress: targetProgress, startedAt: startedAt,
                    engineElapsedMilliseconds: engineElapsedMilliseconds, baselineContext: baselineContext)
            }
            engine.setTemporaryAudioSuppressed(false)
        }
    }
    func seekAfterUserScrub(to progress: Double) {
        guard !isTerminated else{return}
        if handleParkedReferenceReconnectSeek(progress:progress){return}
        guard engine.hasMedia else { return }
        let seekContext = beginUserSeekContext(progress: progress)
        let signpostState = PlayerMetricsLog.beginSignpostedInterval(
            "PlayerSeek", message: "mode=scrub target=\(String(format: "%.3f", seekContext.targetProgress))")
        isUserSeeking = true
        isBuffering = true
        loadingProgress = hasPresentedPlayback ? 0.22 : max(loadingProgress, 0.78)
        playbackPhase = .seeking
        engine.pauseForUserScrub()
        engine.setTemporaryAudioSuppressed(true)
        rescheduleTimeObserverIfNeeded(force: true)
        scheduleCommittedScrubSeekTask(
            isSliderCommit: false, targetProgress: seekContext.targetProgress, resolvedDuration: seekContext.resolvedDuration,
            optimisticTargetTime: seekContext.optimisticTargetTime, shouldResumeAfterSeek: seekContext.shouldResumeAfterSeek,
            externalAudioEpoch: seekContext.externalAudioEpoch,
            recoveryBaselineContext: seekContext.recoveryBaselineContext, userSeekStart: seekContext.userSeekStart,
            generation: seekContext.generation, signpostState: signpostState)
    }
    func beginUserScrubInteraction(source: PlayerScrubInteractionSource = .nativeProgress) {
        #if DEBUG
            debugManualPauseStartedAt = nil
        #endif
        guard !isTerminated else { return }
        cancelUserSeekRevealDeadline(reason: "newScrub")
        if handleParkedReferenceReconnectSeek(delta:0){return}
        guard engine.hasMedia else { return }
        markUserSeekIntent()
        guard hasPresentedPlayback else { return }
        // A new drag can arrive while an earlier commit is still seeking. Its
        // temporary pause is not a new user pause; retain the original intent.
        let continuingSeekWantsPlayback = isUserSeeking && shouldResumePlaybackAfterUserScrub
        // A fresh drag owns user intent before its final commit. Retire the
        // preceding async seek now, preserving its saved playing intent.
        if let priorCommit = scrubSeekTask {
            scrubSeekGeneration &+= 1
            scrubSeekTask = nil
            priorCommit.cancel()
        }
        if !isUserSeeking || userScrubOriginTime == nil {
            let snapshotTime = engine.snapshot(durationHint: durationHint).currentTime
            let originTime = snapshotTime.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? currentTime
            userScrubOriginTime = originTime.isFinite ? max(originTime, 0) : nil
            didDispatchLiveScrubPreview = false
        }
        if !isUserSeeking || scrubExternalAudioEpoch == nil {
            scrubExternalAudioEpoch = currentScrubExternalAudioEpoch
        }
        committedSeekRevealAudioPermit = nil
        // An engine presentation callback is not a new user play request.
        shouldResumePlaybackAfterUserScrub = continuingSeekWantsPlayback || wantsAutoplay
        if activeUserScrubSource == nil {
            activeUserScrubSource = source
            activeUserScrubStartedAt = CACurrentMediaTime()
            recordScrubInteraction(source: source, result: "begin", progress: playbackClock.progress)
        }
        wantsAutoplay = false
        if !isUserSeeking { isUserSeeking = true }
        isPlaying = false
        isBuffering = true
        loadingProgress = max(loadingProgress, 0.22)
        playbackPhase = .seeking
        engine.pauseForUserScrub()
        engine.setTemporaryAudioSuppressed(true)
    }
    var shouldHoldSeekSnapshotAtInteractionStart: Bool { activeUserScrubSource == .pinnedProgress }
    func cancelUserScrubInteraction() {
        guard !isTerminated else { return }
        guard isUserSeeking else {
            clearActiveUserScrubInteraction()
            shouldResumePlaybackAfterUserScrub = false
            return }
        let shouldResume = shouldResumePlaybackAfterUserScrub
        let externalAudioEpoch = scrubExternalAudioEpoch
        let scrubSource = activeUserScrubSource
        let scrubElapsed = activeUserScrubStartedAt.map { PlayerMetricsLog.elapsedMilliseconds(since: $0) }
        let originTimeToRestore = didDispatchLiveScrubPreview ? userScrubOriginTime : nil
        cancelScrubSeekTasks(resetUserSeeking: false)
        cancelDeferredBufferingIndicator()
        cancelSeekRecoveryTracking()
        playbackRecoveryWatchdogTask?.cancel()
        playbackRecoveryWatchdogTask = nil
        isUserSeeking = false
        isBuffering = false
        shouldResumePlaybackAfterUserScrub = false
        clearActiveUserScrubInteraction()
        let restoredOriginTime: TimeInterval?
        if let originTimeToRestore, engine.hasMedia {
            restoredOriginTime = engine.seek(toTime: originTimeToRestore)
        } else {
            restoredOriginTime = nil
        }
        engine.setTemporaryAudioSuppressed(false)
        if let scrubSource {
            recordScrubInteraction(source: scrubSource, result: "cancel", elapsedMilliseconds: scrubElapsed)
        }
        if shouldResume, canResumeCommittedScrub(externalAudioEpoch: externalAudioEpoch) {
            resumePlaybackAfterUserSeek()
        } else {
            wantsAutoplay = false
            isPlaying = false
            playbackPhase = .paused
            refreshPlaybackState()
            invalidatePictureInPicturePlaybackState()
        }
        if let restoredOriginTime {
            _ = updatePlaybackTime(restoredOriginTime, force: true, countsAsNaturalPlayback: false, isExplicitSeek: false)
        }
        syncRemotePlaybackControls()
        rescheduleTimeObserverIfNeeded(force: true)
    }
    func seek(by interval: TimeInterval) {
        guard !isTerminated else { return }
        if handleParkedReferenceReconnectSeek(delta:interval){return}
        guard engine.hasMedia else { return }
        markUserSeekIntent()
        let signpostState = PlayerMetricsLog.beginSignpostedInterval(
            "PlayerSeek", message: "mode=step delta=\(String(format: "%.2f", interval))")
        let userSeekStart = CACurrentMediaTime()
        let baselineSnapshot = engine.recoveryBufferSnapshot()
        let baselineDuration = duration ?? durationHint ?? baselineSnapshot?.duration
        let requestedTarget = currentTime + interval
        let recoveryBaselineContext = recoveryBaseline(snapshot: baselineSnapshot, targetTime: requestedTarget.isFinite
                ? max(0, min(requestedTarget, baselineDuration ?? requestedTarget)) : nil,
            mode: wantsAutoplay || isPlaying || baselineSnapshot?.isPlaying == true ? "seekPlaying" : "seekPaused"
        ).diagnosticText
        var signpostMessage = "mode=step pending"
        defer { PlayerMetricsLog.endSignpostedInterval("PlayerSeek", signpostState, message: signpostMessage) }
        if let time = engine.seek(by: interval, from: currentTime, duration: duration ?? durationHint) {
            lastExplicitSeekTarget = time
            updatePlaybackTime(time, force: true, countsAsNaturalPlayback: false, isExplicitSeek: true)
            let reason = interval < 0 ? "step-back" : "step-forward"
            beginSeekRecoveryTracking(reason: reason, targetTime: time, targetProgress: nil, startedAt: userSeekStart,
                engineElapsedMilliseconds: nil, baselineContext: recoveryBaselineContext)
            recordSeekTransition(reason: reason, targetTime: time, targetProgress: nil,
                totalElapsedMilliseconds: PlayerMetricsLog.elapsedMilliseconds(since: userSeekStart),
                engineElapsedMilliseconds: nil, baselineContext: recoveryBaselineContext)
            signpostMessage =
                "mode=step delta=\(String(format: "%.2f", interval)) applied=\(String(format: "%.2f", time))"
        } else { signpostMessage = "mode=step delta=\(String(format: "%.2f", interval)) skipped" }
        invalidatePictureInPicturePlaybackState()
    }
    func applyDefaultPlaybackRateIfNeeded(_ rate: BiliPlaybackRate) {
        guard !isTerminated, !hasAppliedInitialDefaultPlaybackRate else { return }
        hasAppliedInitialDefaultPlaybackRate = true
        guard speedBoostModel.phase == .idle else { return }
        setPlaybackRate(rate)
    }
    var playbackRateForCrossVideoCarryOver: BiliPlaybackRate {
        if speedBoostModel.phase == .boosting {
            return baselinePlaybackRate
        }
        if let locked = speedBoostModel.lockedStateSnapshot {
            return locked.restoredRate
        }
        return playbackRate
    }
    func setPlaybackRate(_ rate: BiliPlaybackRate) {
        guard !isTerminated else { return }
        speedBoostModel.clearForExplicitRateChange()
        baselinePlaybackRate = rate
        guard playbackRate != rate else { return }
        hasAppliedInitialDefaultPlaybackRate = true
        playbackRate = rate
        engine.setPlaybackRate(rate.rawValue)
        syncRemotePlaybackControls()
        rescheduleTimeObserverIfNeeded()
        invalidatePictureInPicturePlaybackState()
    }
    func setTemporaryPlaybackRate(_ rate: BiliPlaybackRate) {
        guard !isTerminated else { return }
        engine.setTemporaryPlaybackRate(rate.rawValue)
        if playbackRate != rate { playbackRate = rate }
    }
    func setTemporaryPlaybackRate(_ rawRate: Double) {
        guard !isTerminated else { return }
        engine.setTemporaryPlaybackRate(rawRate)
        if let matched = BiliPlaybackRate(rawValue: rawRate), playbackRate != matched { playbackRate = matched }
    }
    func commitLockedPlaybackRate(_ rawRate: Double) {
        guard !isTerminated else { return }
        if let matched = BiliPlaybackRate(rawValue: rawRate), playbackRate != matched { playbackRate = matched }
        engine.syncPlaybackRateMetadata(rawRate)
        syncRemotePlaybackControls()
        rescheduleTimeObserverIfNeeded()
        invalidatePictureInPicturePlaybackState()
    }
    func syncRestoredPlaybackRateMetadata(_ rate: BiliPlaybackRate) {
        guard !isTerminated else { return }
        engine.syncPlaybackRateMetadata(rate.rawValue)
        syncRemotePlaybackControls()
        rescheduleTimeObserverIfNeeded()
        invalidatePictureInPicturePlaybackState()
    }
    func recordSpeedBoostMetric(_ message: String) {
        PlayerMetricsLog.signpostEvent("PlayerSpeedBoost", message: message)
        PlayerMetricsLog.record(.speedBoost, metricsID: metricsID, title: title, message: message)
    }
    func setVolume(_ value: Float) {
        guard !isTerminated else { return }
        let normalizedVolume = min(max(value, 0), 1)
        volume = normalizedVolume
        engine.setVolume(normalizedVolume)
        if normalizedVolume > 0, isMuted {
            isMuted = false
            engine.setMuted(false)
        }
        navigationAudioSuspension?.volume = volume
        navigationAudioSuspension?.isMuted = isMuted
        invalidatePictureInPicturePlaybackState()
    }
    func setMuted(_ muted: Bool) {
        guard !isTerminated else { return }
        isMuted = muted
        engine.setMuted(muted)
        navigationAudioSuspension?.isMuted = muted
        invalidatePictureInPicturePlaybackState()
    }
    private var hasExpiredSignedPlaybackDeclaration: Bool {
        if let manifest = referencePlaybackContext?.currentPlan.manualManifest {
            return !PlayURLMediaExpiration.isReusable(expirationDate: manifest.expiresAt)
        }
        let now = Date().timeIntervalSince1970
        for url in [streamSource.videoURL, streamSource.audioURL].compactMap({ $0 }) where !url.isFileURL {
            if let expiry = PlayURLMediaExpiration.expirationTimestamp(in: url.absoluteString),
               expiry.isFinite, expiry - now <= PlayURLMediaExpiration.safetyMargin {
                return true
            }
        }
        return false
    }
    @discardableResult private func refreshExpiredReferenceMPVDeclarationIfNeeded(preservedIntent: Bool) -> Bool {
        guard let context = referencePlaybackContext,
              let candidate = engine as? MPVPlayerRenderingEngine,
              !isUserSeeking else { return false }
        if referenceNativeRecoveryTask != nil { return true }
        guard let fence = referenceOwnerFence(for: candidate, tracksPlaybackIntent: false) else { return false }
        let recovery = context.recoveryOwner, initialPlan = context.currentPlan, base = streamSourceForPreparation()
        let current: @MainActor @Sendable () -> Bool = { [weak self, weak candidate, weak context] in
            guard let self, let candidate, let context, self.referencePlaybackContext === context,
                  self.referenceOwnerFenceIsCurrent(fence, for: candidate), context.recoveryOwner === recovery,
                  !self.isUserSeeking else { return false }
            return true
        }
        guard let ticket = recovery.reserveDeclaredRefresh(
            plan: initialPlan, trigger: .expiredSignedManifest,
            ownerCurrent: current(), actualNativeTerminal: false)
        else { return false }
        let taskID = UUID(); referenceNativeRecoveryTaskID = taskID
        candidate.stop()
        isPreparing = false; isBuffering = true; playbackPhase = .recovering
        PlayerMetricsLog.record(.playbackRecovery, metricsID: metricsID, title: title,
            message: "stage=expiredSignedDeclarationRefresh status=started")
        referenceNativeRecoveryTask = Task { @MainActor [weak self, weak candidate, weak context] in
            defer { recovery.abandonDeclaredRefresh(ticket) }
            guard let self, let candidate, let context else { return }
            defer {
                if self.referenceNativeRecoveryTaskID == taskID {
                    self.referenceNativeRecoveryTask = nil; self.referenceNativeRecoveryTaskID = nil
                }
            }
            do {
                let result = try await recovery.resolveDeclaredRefresh(ticket, ownerCurrent: current)
                guard current(), !Task.isCancelled,
                      context.commitRecoveredPlan(
                        result.plan, expected: initialPlan, ownerID: self.referencePlaybackOwnerID, base: base,
                        apply: { self.commitReferenceRecoveredSource(expected: base, replacement: $0, fence: fence, engine: candidate) }) != nil
                else { throw CancellationError() }
                self.finishReferenceNativeRebuild(candidate, context: context, preservedIntent: preservedIntent)
            } catch {
                guard current(), !Task.isCancelled else { return }
                let reason = HLSBridgeFailureReason(
                    layer: .remoteRange, category: .urlExpired, statusCode: 403,
                    urlHost: base.videoURL?.host?.lowercased(),
                    rangeDescription: nil, underlyingDescription: "expiredSignedDeclarationRefreshFailed")
                self.recordPlaybackFailure(message: error.localizedDescription, reason: reason)
                self.playbackPhase = .failed(self.errorMessage); self.wantsAutoplay = false; self.isBuffering = false
                self.onPlaybackFailureWithReason?(self.errorMessage, self.lastFailureReason)
                self.onPlaybackFailure?(self.errorMessage)
            }
        }
        return true
    }
    private func scheduleRetainedBackgroundResumeProgressGuard(from baselineTime: TimeInterval, backgroundDuration: TimeInterval) {
        cancelAppBackgroundResumeRecovery()
        let recoveryGen = appBackgroundResumeRecoveryGeneration
        let mediaGen = mediaPreparationGeneration
        let surfaceGen = surfaceAttachmentGeneration
        let delayNanoseconds: UInt64 = backgroundDuration >= 60 ? 1_800_000_000 : 2_500_000_000
        appBackgroundResumeRecoveryTask = Task { @MainActor [weak self] in
            guard let self, await self.awaitAppBackgroundRecoveryStep(
                delay: delayNanoseconds, recoveryGeneration: recoveryGen,
                mediaGeneration: mediaGen, surfaceGeneration: surfaceGen)
            else { return }
            let playbackTime = self.engine.snapshot(durationHint: self.durationHint).currentTime ?? self.currentTime
            let renderedTime = self.engine.currentRenderedVideoTime()
            let didAdvance = (renderedTime.map { $0.isFinite && $0 > baselineTime + 0.05 } == true)
                || (playbackTime.isFinite && playbackTime > baselineTime + 0.12)
            self.clearAppBackgroundResumeRecoveryTaskIfCurrent(generation: recoveryGen)
            guard !didAdvance else { return }
            self.isPreparing = false
            self.isBuffering = true
            self.playbackPhase = .recovering
            PlayerMetricsLog.record(.playbackRecovery, metricsID: self.metricsID, title: self.title,
                message: "stage=retainedBackgroundResumeStalled status=recovering baseline=\(String(format: "%.2fs", baselineTime)) bgSeconds=\(String(format: "%.1f", backgroundDuration))")
            if !self.isLocalOfflineStreamSource, !self.isLiveStream, self.hasExpiredSignedPlaybackDeclaration,
               self.refreshExpiredReferenceMPVDeclarationIfNeeded(preservedIntent: true) {
                return
            }
            self.rebuildMediaAfterPlaybackInterruption(allowsDetachedSurface: self.allowsPlaybackRecoveryWithDetachedSurface)
        }
    }
    private func silenceAudioForNavigationIfNeeded(appliesImmediateMute: Bool = true) {
        let snapshot = engine.snapshot(durationHint: durationHint)
        let resumeTime = max(snapshot.currentTime ?? 0, currentTime)
        navigationAudioSuspension = NavigationAudioSuspension.updated(
            existing: navigationAudioSuspension,
            volume: engine.volume,
            isMuted: engine.isMuted,
            engineID: ObjectIdentifier(engine),
            resumeTime: resumeTime,
            wantsAutoplay: wantsAutoplay,
            isPlaying: isPlaying,
            snapshotIsPlaying: snapshot.isPlaying && playbackPhase != .paused)
        if appliesImmediateMute {
            engine.setTemporaryAudioSuppressed(true)
        }
    }
    func setSponsorBlockSegments(_ segments: [SponsorBlockSegment], isEnabled: Bool,
        preservesSkippedIDs: Bool = false,
        onSegmentSkipped: (@Sendable (SponsorBlockSkipEvent) async -> Void)? = nil) {
        sponsorBlockSegments = segments.filter(\.isSkippable).sorted { $0.startTime < $1.startTime }
        sponsorBlockEnabled = isEnabled
        self.onSponsorBlockSegmentSkipped = onSegmentSkipped
        if !preservesSkippedIDs {
            skippedSponsorBlockIDs.removeAll()
            sponsorBlockReportedIDs.removeAll()
            dismissRecentSponsorBlockSkipNotice()
        }
        sponsorBlockSearchIndex = 0
        if !isEnabled || (activeSponsorBlockSegment.map { active in
            !sponsorBlockSegments.contains(where: { $0.id == active.id })
        } ?? false) {
            activeSponsorBlockSegment = nil
        }
        if !isEnabled { dismissRecentSponsorBlockSkipNotice() }
        rescheduleTimeObserverIfNeeded()
    }
    func setSponsorBlockEnabled(_ isEnabled: Bool) {
        sponsorBlockEnabled = isEnabled
        if !isEnabled {
            if activeSponsorBlockSegment != nil { activeSponsorBlockSegment = nil }
            dismissRecentSponsorBlockSkipNotice()
        }
        rescheduleTimeObserverIfNeeded()
    }
    func dismissRecentSponsorBlockSkipNotice() {
        sponsorBlockNoticeDismissTask?.cancel()
        sponsorBlockNoticeDismissTask = nil
        if recentSponsorBlockSkipNotice != nil { recentSponsorBlockSkipNotice = nil }
    }
    func undoRecentSponsorBlockSkip() {
        guard !isTerminated, let notice = recentSponsorBlockSkipNotice else { return }
        dismissRecentSponsorBlockSkipNotice()
        skippedSponsorBlockIDs.insert(notice.segmentID)
        let targetTime = max(notice.fromTime, 0)
        if let restoredTime = engine.seek(toTime: targetTime) {
            updatePlaybackTime(restoredTime, force: true, countsAsNaturalPlayback: false, isExplicitSeek: true)
        } else {
            updatePlaybackTime(targetTime, force: true, countsAsNaturalPlayback: false, isExplicitSeek: true)
        }
        Haptics.light()
        AccessibilityNotification.Announcement("已撤回跳过").post()
        invalidatePictureInPicturePlaybackState()
    }
    private func presentSponsorBlockSkipNotice(segment: SponsorBlockSegment, fromTime: TimeInterval, toTime: TimeInterval) {
        sponsorBlockNoticeDismissTask?.cancel()
        let notice = SponsorBlockSkipNotice(
            segmentID: segment.id, categoryTitle: segment.title, fromTime: fromTime, toTime: toTime)
        recentSponsorBlockSkipNotice = notice
        AccessibilityNotification.Announcement(notice.accessibilityAnnouncement).post()
        let isAssistive = UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning
        let duration = PlayerSponsorBlockSkipFeedbackPolicy.autoDismissDuration(
            isAssistiveTechnologyActive: isAssistive)
        let noticeID = notice.id
        sponsorBlockNoticeDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard let self, !Task.isCancelled, self.recentSponsorBlockSkipNotice?.id == noticeID else { return }
            self.recentSponsorBlockSkipNotice = nil
            self.sponsorBlockNoticeDismissTask = nil
        }
    }
    func togglePictureInPicture() {
        guard isPictureInPictureEnabled else {
            stopPictureInPictureIfNeeded()
            return }
        if standbyPiPArmTask != nil { syncStandbyPictureInPictureAnchorIfNeeded() }
        configurePictureInPictureIfNeeded()
        if pictureInPictureController == nil, engine.supportsPictureInPicture {
            engine.togglePictureInPicture()
            isPictureInPictureActive = engine.isPictureInPictureActive
            return }
        guard let pictureInPictureController else { return }
        if pictureInPictureController.isPictureInPictureActive {
            cancelPictureInPictureStartRetryTask()
            pictureInPictureController.stopPictureInPicture()
        } else {
            if pictureInPictureController.isPictureInPicturePossible {
                pictureInPictureController.startPictureInPicture()
            } else {
                cancelPictureInPictureStartRetryTask()
                let retryGeneration = advancePictureInPictureStartRetryGeneration()
                let controller = pictureInPictureController
                pictureInPictureStartRetryTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    guard let self, !Task.isCancelled, !self.isTerminated,
                        self.pictureInPictureStartRetryGeneration == retryGeneration,
                        self.pictureInPictureController === controller, ActivePlaybackCoordinator.shared.isActive(self)
                    else { return }
                    if controller.isPictureInPicturePossible { controller.startPictureInPicture() }
                    self.clearPictureInPictureStartRetryTaskIfCurrent(retryGeneration)
                }
            }
        }
    }
    var configuredResumeTime: TimeInterval {
        resumeTime
    }
    var engineCanHandOffToSystemPictureInPicture: Bool {
        engine.canHandOffToSystemPictureInPicture
    }
    var isEligibleForExitPictureInPicture: Bool {
        guard !isTerminated, playbackContentMode == .video else { return false }
        guard engine.canHandOffToSystemPictureInPicture else { return false }
        return isPlaying || (wantsAutoplay && (hasPresentedPlayback || isBuffering || isHybridMiniPlayerHandoffTarget))
    }
    var isEligibleForHybridMiniPlayerHandoff: Bool {
        guard !isTerminated, playbackContentMode == .video else { return false }
        guard !engine.canHandOffToSystemPictureInPicture else { return false }
        return isPlaying || (wantsAutoplay && (hasPresentedPlayback || isBuffering))
    }
    func markAsHybridMiniPlayerHandoffTarget() {
        isHybridMiniPlayerHandoffTarget = true
    }
    func clearHybridMiniPlayerHandoffTarget() {
        isHybridMiniPlayerHandoffTarget = false
    }
    func setAutomaticPictureInPictureFromInlineAllowed(_ allowed: Bool) {
        guard allowsAutomaticPictureInPictureFromInline != allowed else { return }
        allowsAutomaticPictureInPictureFromInline = allowed
        let effectiveAutoInline = isPictureInPictureEnabled && allowed
        pictureInPictureController?.canStartPictureInPictureAutomaticallyFromInline = effectiveAutoInline
        engine.setAutomaticPictureInPictureFromInlineAllowed(allowed)
        surfaceView?.setAutomaticPictureInPictureFromInlineAllowed(allowed)
        applyPictureInPicturePreferenceToNativePlaybackController()
        syncStandbyPictureInPictureAnchorIfNeeded()
    }
    func startPictureInPictureForMiniPlayer(
        maxWaitNanoseconds: UInt64 = 1_500_000_000, onFailure: @escaping @MainActor () -> Void) {
        standbyPiPReturnToMPVTask?.cancel()
        standbyPiPReturnToMPVTask = nil
        cancelMiniPlayerPictureInPictureStartTracking()
        guard !isTerminated, playbackContentMode == .video else {
            onFailure()
            return }
        if standbyPiPArmTask != nil { syncStandbyPictureInPictureAnchorIfNeeded() }
        if !isPictureInPictureEnabled { setPictureInPictureEnabled(true) } else { configurePictureInPictureIfNeeded() }
        if pictureInPictureController == nil, engine.supportsPictureInPicture {
            if !engine.isPictureInPictureActive { engine.togglePictureInPicture() }
            syncPictureInPictureState()
            if !isPictureInPictureActive { onFailure() }
            return }
        guard let controller = pictureInPictureController else {
            onFailure()
            return }
        if controller.isPictureInPictureActive {
            syncPictureInPictureState()
            return }
        pictureInPictureMiniPlayerFailureHandler = onFailure
        isTrackingMiniPlayerPictureInPictureStart = true
        didReceiveMiniPlayerPictureInPictureWillStart = false
        miniPlayerPictureInPictureIssueCount = 0
        let initialLayerReady = engine.pictureInPictureContentSource()?.playerLayer?.isReadyForDisplay == true
        let initialHasWindow = surfaceView?.window != nil
        let initialBounds = "\(surfaceView?.bounds ?? .zero)"
        PlayerMetricsLog.diagnostic(
            "pipMiniStart begin possible=\(controller.isPictureInPicturePossible) active=\(controller.isPictureInPictureActive) selfActive=\(isPictureInPictureActive) layerReady=\(initialLayerReady) hasWindow=\(initialHasWindow) bounds=\(initialBounds)"
        )
        let retryGeneration = advancePictureInPictureStartRetryGeneration()
        let attemptIssueStart: @MainActor (String) -> Void = { [weak self, weak controller] reason in
            guard let self, !self.isTerminated, self.pictureInPictureStartRetryGeneration == retryGeneration,
                let activeController = self.pictureInPictureController ?? controller,
                !self.didReceiveMiniPlayerPictureInPictureWillStart, !activeController.isPictureInPictureActive,
                !self.isPictureInPictureActive, activeController.isPictureInPicturePossible else { return }
            self.miniPlayerPictureInPictureIssueCount += 1
            let layerReady = self.engine.pictureInPictureContentSource()?.playerLayer?.isReadyForDisplay == true
            let hasWindow = self.surfaceView?.window != nil
            PlayerMetricsLog.diagnostic(
                "pipMiniStart issue=\(reason) attempt=\(self.miniPlayerPictureInPictureIssueCount) layerReady=\(layerReady) possible=\(activeController.isPictureInPicturePossible) hasWindow=\(hasWindow)"
            )
            activeController.startPictureInPicture()
        }
        pictureInPictureMiniPlayerStartTimeoutTask = Task { @MainActor [weak self, weak controller] in
            @MainActor func cancelIfStarted(_ player: PlayerStateViewModel) -> Bool {
                guard player.didReceiveMiniPlayerPictureInPictureWillStart
                        || player.pictureInPictureController?.isPictureInPictureActive == true
                        || controller?.isPictureInPictureActive == true || player.isPictureInPictureActive
                else { return false }
                player.cancelMiniPlayerPictureInPictureStartTracking()
                return true
            }
            let settleStartUptime = CACurrentMediaTime()
            try? await Task.sleep(nanoseconds: 20_000_000)
            for _ in 0..<12 {
                guard let self, !Task.isCancelled, !self.isTerminated,
                    self.pictureInPictureStartRetryGeneration == retryGeneration else { return }
                if cancelIfStarted(self) { return }
                let activeController = self.pictureInPictureController ?? controller
                let layerReady = self.engine.pictureInPictureContentSource()?.playerLayer?.isReadyForDisplay == true
                if activeController?.isPictureInPicturePossible == true, layerReady { break }
                try? await Task.sleep(nanoseconds: 16_000_000)
            }
            guard let self, !Task.isCancelled, !self.isTerminated,
                self.pictureInPictureStartRetryGeneration == retryGeneration, !cancelIfStarted(self) else { return }
            if let activeController = self.pictureInPictureController ?? controller {
                if activeController.isPictureInPicturePossible {
                    attemptIssueStart("afterCommit")
                } else {
                    self.pictureInPicturePossibleObservation = activeController.observe(
                        \.isPictureInPicturePossible, options: [.initial, .new]
                    ) { [weak self, weak activeController] observedController, _ in
                        Task { @MainActor [weak self, weak activeController] in
                            guard let self, !self.isTerminated,
                                self.pictureInPictureStartRetryGeneration == retryGeneration, let activeController,
                                (self.pictureInPictureController ?? activeController) === activeController,
                                observedController === activeController, activeController.isPictureInPicturePossible
                            else { return }
                            self.pictureInPicturePossibleObservation?.invalidate()
                            self.pictureInPicturePossibleObservation = nil
                            if self.miniPlayerPictureInPictureIssueCount == 0 { attemptIssueStart("kvo") }
                        }
                    }
                }
            }
            try? await Task.sleep(nanoseconds: 320_000_000)
            guard !Task.isCancelled, !self.isTerminated, self.pictureInPictureStartRetryGeneration == retryGeneration,
                !cancelIfStarted(self) else { return }
            if self.miniPlayerPictureInPictureIssueCount < 2 {
                self.configurePictureInPictureIfNeeded()
                attemptIssueStart("retry")
            }
            let elapsedNanoseconds = UInt64(max(0, CACurrentMediaTime() - settleStartUptime) * 1_000_000_000)
            let effectiveMaxWaitNanoseconds =
                self.isHybridMiniPlayerHandoffTarget ? max(maxWaitNanoseconds, 5_000_000_000) : maxWaitNanoseconds
            let remainingNanoseconds =
                effectiveMaxWaitNanoseconds > elapsedNanoseconds
                ? effectiveMaxWaitNanoseconds - elapsedNanoseconds : 200_000_000
            try? await Task.sleep(nanoseconds: remainingNanoseconds)
            guard !Task.isCancelled, !self.isTerminated, self.pictureInPictureStartRetryGeneration == retryGeneration,
                !cancelIfStarted(self) else { return }
            let finalLayerReady = self.engine.pictureInPictureContentSource()?.playerLayer?.isReadyForDisplay == true
            let finalPossible = (self.pictureInPictureController ?? controller)?.isPictureInPicturePossible ?? false
            let finalActive = (self.pictureInPictureController ?? controller)?.isPictureInPictureActive ?? false
            PlayerMetricsLog.diagnostic(
                "pipMiniStart timeout possible=\(finalPossible) active=\(finalActive) selfActive=\(self.isPictureInPictureActive) issueCount=\(self.miniPlayerPictureInPictureIssueCount) layerReady=\(finalLayerReady) hasWindow=\(self.surfaceView?.window != nil)"
            )
            let failure = self.pictureInPictureMiniPlayerFailureHandler
            self.cancelMiniPlayerPictureInPictureStartTracking()
            failure?()
        }
    }
    func setPictureInPictureEnabled(_ isEnabled: Bool) {
        let effectiveIsEnabled = isEnabled && playbackContentMode == .video
        guard isPictureInPictureEnabled != effectiveIsEnabled else { return }
        isPictureInPictureEnabled = effectiveIsEnabled
        engine.setPictureInPictureEnabled(effectiveIsEnabled)
        pictureInPictureController?.canStartPictureInPictureAutomaticallyFromInline =
            effectiveIsEnabled && allowsAutomaticPictureInPictureFromInline
        surfaceView?.setPictureInPictureEnabled(effectiveIsEnabled)
        applyPictureInPicturePreferenceToNativePlaybackController()
        if !effectiveIsEnabled {
            let wasCustomPictureInPictureActive = pictureInPictureController?.isPictureInPictureActive == true
            stopPictureInPictureIfNeeded()
            if !wasCustomPictureInPictureActive { releasePictureInPictureControllerIfDisabled() }
        } else { configurePictureInPictureIfNeeded() }
        syncStandbyPictureInPictureAnchorIfNeeded()
        invalidatePictureInPicturePlaybackState()
    }
    func stopPictureInPictureIfNeeded() {
        cancelPictureInPictureStartRetryTask()
        if referenceForwardPiPController != nil {cancelReferenceNativeRecovery()}
        if pictureInPictureController?.isPictureInPictureActive == true {
            pictureInPictureController?.stopPictureInPicture()
        }
        engine.stopPictureInPictureIfNeeded()
        syncPictureInPictureState()
    }
    private var isAppInBackground: Bool { UIApplication.shared.applicationState == .background }
    private func pauseForBackgroundPictureInPictureDismissal() {
        pictureInPictureInlineRecoveryTask?.cancel()
        pictureInPictureInlineRecoveryTask = nil
        pause(source: "pipDismiss")
    }
    private func handlePictureInPictureWillStop() {
        (engine as? AVPlayerHLSBridgeEngine)?.setCurrentPiPForwardBufferActive(false)
        shouldPausePlaybackAfterPictureInPictureStops = isAppInBackground
        if shouldPausePlaybackAfterPictureInPictureStops { pauseForBackgroundPictureInPictureDismissal() }
    }
    private func handlePictureInPictureDidStop(isNativeController: Bool) {
        (engine as? AVPlayerHLSBridgeEngine)?.setCurrentPiPForwardBufferActive(false)
        didFailStandbyPiPHandoff = false
        if isNativeController {
            isNativePictureInPictureActive = false
        } else {
            isCustomPictureInPictureStarting = false
        }
        let shouldPause = shouldPausePlaybackAfterPictureInPictureStops || isAppInBackground
        shouldPausePlaybackAfterPictureInPictureStops = false
        syncPictureInPictureState()
        releasePictureInPictureControllerIfDisabled()
        cancelMiniPlayerPictureInPictureStartTracking()
        onPictureInPictureDidStop?()
        guard !isTerminated else { return }
        if isSwappedToAVPlayerForMPVBackgroundPiP {
            pictureInPictureInlineRecoveryTask?.cancel()
            pictureInPictureInlineRecoveryTask = nil
            if shouldPause {
                standbyPiPHandoffTask?.cancel()
                standbyPiPHandoffTask = nil
                endStandbyPiPBackgroundTask()
                needsRestoreMPVOnForeground = true
                pauseForBackgroundPictureInPictureDismissal()
            } else {
                scheduleReturnFromStandbyPiPToMPV(immediate: false)
            }
            return
        }
        guard !shouldPause else {
            pauseForBackgroundPictureInPictureDismissal()
            return }
        if !isNativeController, !isPictureInPictureActive, let view = surfaceView, engine.usesNativePlaybackControls,
            prefersNativePlaybackControls, nativePlaybackController == nil
        { attachSurface(view, prefersNativePlaybackControls: true, preservesReadinessDuringSurfaceHandoff: true) }
        schedulePictureInPictureInlineRecovery()
    }
    private func restoreUserInterfaceAfterPictureInPictureStopIfNeeded() async -> Bool {
        if shouldPausePlaybackAfterPictureInPictureStops || isAppInBackground {
            shouldPausePlaybackAfterPictureInPictureStops = true
            pauseForBackgroundPictureInPictureDismissal()
            return false
        }
        return await restoreUserInterfaceForPictureInPictureStop?() ?? true
    }
    func restoreInlinePlaybackFromPictureInPictureIfNeeded() async -> Bool {
        syncPictureInPictureState()
        guard isPictureInPictureActive else { return false }
        // This path is driven by the already-visible player when the app becomes active.
        // Route restoration is only needed for the system PiP restore delegate.
        stopPictureInPictureIfNeeded()
        schedulePictureInPictureInlineRecovery()
        return true
    }
    private func schedulePictureInPictureInlineRecovery(delayNanoseconds: UInt64 = 180_000_000) {
        pictureInPictureInlineRecoveryTask?.cancel()
        pictureInPictureInlineRecoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNanoseconds)
            guard let self, !Task.isCancelled, !self.isTerminated else { return }
            self.pictureInPictureInlineRecoveryTask = nil
            self.recoverInlinePlaybackAfterPictureInPictureStop()
        }
    }
    private func recoverInlinePlaybackAfterPictureInPictureStop() {
        guard !isTerminated else { return }
        syncPictureInPictureState()
        guard ActivePlaybackCoordinator.shared.isActive(self) else { return }
        if timeObserver == nil { startTimeObserver() }
        if surfaceView != nil {
            engine.recoverSurface()
            refreshSurfaceLayout()
            stabilizeSurfaceLayoutAfterGeometryChange()
        }
        configurePictureInPictureIfNeeded()
        guard engine.hasMedia else {
            if wantsAutoplay { prepareMediaAndPlay() }
            return }
        if wantsAutoplay {
            engine.play()
            engine.setPlaybackRate(playbackRate.rawValue)
        }
        let snapshot = engine.snapshot(durationHint: durationHint)
        if let snapshotTime = snapshot.currentTime {
            _ = updatePlaybackTime(snapshotTime, countsAsNaturalPlayback: false)
        }
        if let snapshotDuration = snapshot.duration { updateDuration(snapshotDuration) }
        if hasPresentedPlayback, surfaceView != nil {
            isPlaybackSurfaceReady = true
            isCurrentPlaybackSurfaceReadyForDisplay = true
        }
        if isPreparing { isPreparing = false }
        if isBuffering, hasPresentedPlayback, snapshot.isPlaying, !isAwaitingAppBackgroundSurfaceRecovery {
            isBuffering = false
        }
        refreshPlaybackState()
        rescheduleTimeObserverIfNeeded(force: true)
    }
    private func prepareMediaAndPlay() {
        guard !isTerminated,referenceDeferredReconnect==nil else { return }
        guard mediaPreparationTask == nil, !isEnteringMediaPreparation else { return }
        let baselineSurfaceGeneration = surfaceAttachmentGeneration
        let isDetachedMPVPrepare = (surfaceView == nil) && allowsSameOwnerDetachedMPVPrepare
        guard !isDetachedMPVPrepare || ActivePlaybackCoordinator.shared.isActive(self),
            canActivatePlayback(generation: baselineSurfaceGeneration, allowsDetachedSurface: isDetachedMPVPrepare)
        else { return }
        isPreparing = true
        loadingProgress = max(loadingProgress, 0.12)
        playbackPhase = .preparing
        recoveryAttemptCount = 0
        resetPlaybackRecoveryWaitTracking()
        if isDetachedMPVPrepare {
            // Keep audio strictly muted with zero preplay/seek/audio-session activation until surface attaches.
            isSuppressingAudioForStartupFirstFrame = true
            engine.setTemporaryAudioSuppressed(true)
        }
        PlayerMetricsLog.logger.info(
            "prepareRequested id=\(self.metricsID, privacy: .public) elapsedMs=\(PlayerMetricsLog.elapsedMilliseconds(since: self.metricsStartTime), format: .fixed(precision: 1), privacy: .public)"
        )
        PlayerMetricsLog.record(.prepareRequested, metricsID: metricsID, title: title, message: elapsedMessage())
        mediaPreparationGeneration &+= 1
        let preparationGeneration = mediaPreparationGeneration
        pendingEngineFirstFrameTime = nil
        let initialPreparationSource = streamSourceForPreparation()
        let prefersAirPlayDirectOnStartup = referencePlaybackContext == nil && DLNACastSessionManager.shared.isAirPlayRouteActive
            && !suppressesAutomaticAirPlayExternalPlayback
            && !isAudioOnlyPlayback && airPlayDirectStreamURL == nil && resolveAirPlayDirectStream != nil
        if !prefersAirPlayDirectOnStartup {
            startStartupMediaWarmup(for: initialPreparationSource)
        }
        var didFinishSynchronously = false
        let prepareOperation: @MainActor () async -> Void = { [weak self] in
            defer { didFinishSynchronously = true }
            guard let self else { return }
            let signpostState = PlayerMetricsLog.beginSignpostedInterval(
                "PlayerPrepare", message: "id=\(self.metricsID) media=\(self.engine.hasMedia)")
            var signpostMessage = "id=\(self.metricsID) preparing"
            defer { PlayerMetricsLog.endSignpostedInterval("PlayerPrepare", signpostState, message: signpostMessage) }
            do {
                var effectivePreparationSource = initialPreparationSource
                if prefersAirPlayDirectOnStartup, let resolver = self.resolveAirPlayDirectStream {
                    self.isSwitchingAirPlayDirectStream = true
                    defer { self.isSwitchingAirPlayDirectStream = false }
                    if let media = try? await resolver(nil),
                       !Task.isCancelled, !self.isTerminated,
                       preparationGeneration == self.mediaPreparationGeneration
                    {
                        self.airPlayDirectStreamURL = media.url
                        self.recordAirPlayResolvedQualityMetadata(from: media, requestedQuality: nil)
                        self.isUsingAirPlayDirectStream = true
                        self.airPlayDirectStreamErrorMessage = nil
                        effectivePreparationSource = self.streamSourceForPreparation()
                    }
                }
                guard !isDetachedMPVPrepare || ActivePlaybackCoordinator.shared.isActive(self) else {
                    self.clearMediaPreparationTaskIfCurrent(preparationGeneration)
                    return
                }
                try await self.preparePlatformMedia(source: effectivePreparationSource, using: self.engine, generation: preparationGeneration,
                    allowsInitialAdvertisedAVFallback:true)
                let stillAuthorized = isDetachedMPVPrepare
                    ? ActivePlaybackCoordinator.shared.isActive(self) && self.canActivatePlayback(allowsDetachedSurface: true)
                    : self.canActivatePlayback(generation: baselineSurfaceGeneration)
                guard !Task.isCancelled, !self.isTerminated, preparationGeneration == self.mediaPreparationGeneration,
                    stillAuthorized else {
                    self.clearMediaPreparationTaskIfCurrent(preparationGeneration)
                    return }
                PlayerMetricsLog.logger.info(
                    "prepareReturned id=\(self.metricsID, privacy: .public) elapsedMs=\(PlayerMetricsLog.elapsedMilliseconds(since: self.metricsStartTime), format: .fixed(precision: 1), privacy: .public)"
                )
                PlayerMetricsLog.record(
                    .prepareReturned, metricsID: self.metricsID, title: self.title, message: self.elapsedMessage())
                self.prepareElapsedMilliseconds = self.elapsedMilliseconds()
                self.clearMediaPreparationTaskIfCurrent(preparationGeneration)
                self.loadingProgress = max(self.loadingProgress, 0.72)
                if isDetachedMPVPrepare, self.surfaceView == nil {
                    // Surface is still detached: hold strictly muted & paused until attachSurface arrives.
                    self.isSuppressingAudioForStartupFirstFrame = true
                    self.engine.setTemporaryAudioSuppressed(true)
                    self.refreshPlaybackState()
                    signpostMessage = "id=\(self.metricsID) detachedPrepared elapsed=\(self.elapsedMessage())"
                    return
                }
                self.refreshSeamlessPlaybackHandoffResumeTarget()
                let didApplyPendingResume = self.applyPendingStartupResumeIfPossible()
                if didApplyPendingResume {
                    // A cloud/local resume arrived while the engine was preparing.
                } else if self.startupResumePolicy == .immediate { self.applyImmediateResumeTimeIfNeeded() }
                if self.wantsAutoplay {
                    if !didApplyPendingResume { self.startPreparedPlayback() }
                } else {
                    self.isPreparing = false
                    self.refreshPlaybackState()
                }
                signpostMessage = "id=\(self.metricsID) success elapsed=\(self.elapsedMessage())"
            } catch {
                if error is ReferencePlatformPreparationRetired {
                    self.clearMediaPreparationTaskIfCurrent(preparationGeneration)
                    if self.isPreparing {
                        self.isPreparing = false
                        if !self.wantsAutoplay, !self.isPlaying, self.errorMessage == nil {
                            self.playbackPhase = .paused
                        }
                    }
                    return
                }
                let stillAuthorized = isDetachedMPVPrepare
                    ? ActivePlaybackCoordinator.shared.isActive(self) && self.canActivatePlayback(allowsDetachedSurface: true)
                    : self.canActivatePlayback(generation: baselineSurfaceGeneration)
                guard !Task.isCancelled, !self.isTerminated, preparationGeneration == self.mediaPreparationGeneration,
                    stillAuthorized else {
                    self.clearMediaPreparationTaskIfCurrent(preparationGeneration)
                    return }
                PlayerMetricsLog.logger.error(
                    "prepareFailed id=\(self.metricsID, privacy: .public) elapsedMs=\(PlayerMetricsLog.elapsedMilliseconds(since: self.metricsStartTime), format: .fixed(precision: 1), privacy: .public) error=\(error.localizedDescription, privacy: .public)"
                )
                PlayerMetricsLog.record(.failed, metricsID: self.metricsID, title: self.title,
                    message: "\(self.elapsedMessage()) \(error.localizedDescription)")
                self.prepareElapsedMilliseconds = self.elapsedMilliseconds()
                self.clearMediaPreparationTaskIfCurrent(preparationGeneration)
                let engineAlreadyPublishedFailure: Bool = {
                    if case .failed = self.playbackPhase, self.errorMessage != nil { return true }
                    return false
                }()
                if !engineAlreadyPublishedFailure {
                    self.recordPlaybackFailure(message: error.localizedDescription, reason: self.engine.lastFailureReason)
                    self.isPreparing = false
                    self.onPlaybackFailureWithReason?(self.errorMessage, self.lastFailureReason)
                    self.onPlaybackFailure?(self.errorMessage)
                } else {
                    self.isPreparing = false
                }
                signpostMessage = "id=\(self.metricsID) failed \(error.localizedDescription)"
            }
        }
        isEnteringMediaPreparation = true
        defer { isEnteringMediaPreparation = false }
        if #available(iOS 26.0, *) {
            let task = Task.immediate(priority: .userInitiated, operation: prepareOperation)
            if !didFinishSynchronously && preparationGeneration == self.mediaPreparationGeneration && self.isPreparing {
                self.mediaPreparationTask = task
            }
        } else {
            mediaPreparationTask = Task(priority: .userInitiated, operation: prepareOperation)
        }
    }
    private func startStartupMediaWarmup(for source: PlayerStreamSource) {
        startupMediaWarmupTask?.cancel()
        startupMediaWarmupTask = nil
        guard referencePlaybackContext == nil, engine.prefersLocalHLSWarmup else { return }
        let playbackTime = source.resumeTime > 0.25 ? source.resumeTime : nil
        guard let videoURL = source.videoURL, let audioURL = source.audioURL, let videoStream = source.videoStream,
            let audioStream = source.audioStream, videoStream.segmentBase?.indexByteRange != nil,
            audioStream.segmentBase?.indexByteRange != nil else { return }
        let videoTracks = [HLSBridgeTrack(
                url: videoURL, fallbackURLs: videoStream.backupPlayURLs(cdnPreference: source.cdnPreference),
                stream: videoStream, mediaType: .video, dynamicRange: source.dynamicRange)]
        let audioTrack = HLSBridgeTrack(url: audioURL,
            fallbackURLs: audioStream.fallbackPlayURLs(cdnPreference: source.cdnPreference, selectedURL: audioURL),
            stream: audioStream, mediaType: .audio)
        let headers = source.httpHeaders
        let metricsID = source.metricsID
        let title = source.title
        let targetDescription = playbackTime.map { String(format: "%.2fs", $0) } ?? "startup"
        PlayerMetricsLog.record(.manifestStage, metricsID: metricsID, title: title,
            message: "prepareWarm=queued target=\(targetDescription) video=\(videoTracks.count)")
        startupMediaWarmupTask = Task.detached(priority: .userInitiated) {
            [videoTracks, audioTrack, headers, metricsID, title, playbackTime] in
            let start = CACurrentMediaTime()
            let didWarm = await LocalHLSBridge.warmup(
                videoTracks: videoTracks, audioTrack: audioTrack, headers: headers, around: playbackTime,
                taskPriority: .userInitiated)
            guard !Task.isCancelled else { return }
            let elapsed = PlayerMetricsLog.elapsedMilliseconds(since: start)
            await PlayerMetricsLog.record(.manifestStage, metricsID: metricsID, title: title, message:
                    "prepareWarm=\(didWarm ? "ok" : "skip") target=\(targetDescription) elapsed=\(String(format: "%.0fms", elapsed))"
            )
        }
    }
    /// OS transitions borrow the currently owned reference plan. Native engines
    /// still own their presentation and preparation generations; this never
    /// creates a new PlayURL or substitutes the legacy mobile route planner.
    private struct ReferencePlatformPreparationRetired: Error {}
    private func preparePlatformMedia(
        source: PlayerStreamSource, using candidate: PlayerRenderingEngine,
        generation: Int, preservesCurrentItem: Bool = false, allowsInitialAdvertisedAVFallback:Bool=false
    ) async throws {
        if let receipt=referenceStandbyReceipt {
            guard !referenceStandbyBound,isStandbyPrewarm,let av=candidate as? AVPlayerHLSBridgeEngine,
                  let ownerCurrent=referenceStandbyOwnerCurrent,ownerCurrent(),
                  let securityOwner=referenceStandbySecurityOwner,securityOwner(),engine===candidate,
                  mediaPreparationGeneration==generation else{throw ReferencePlatformPreparationRetired()}
            try await av.prepareReferenceStandbySource(source,receipt:receipt,ownerCurrent:ownerCurrent,securityOwner:securityOwner,
                catalog:referenceStandbyCatalog,viewportOwnerID:referencePlaybackOwnerID)
            return
        }
        guard let context = referencePlaybackContext else {
            if preservesCurrentItem {
                try await candidate.preparePreservingCurrentItemUntilReplacement(source: source)
            } else { try await candidate.prepare(source: source) }
            return
        }
        let owner = referencePlaybackOwnerID
        var capturedPlanGeneration = context.planGeneration
        func currentReferencePreparation() -> Bool {
            !Task.isCancelled && !isTerminated && engine === candidate && mediaPreparationGeneration == generation
                && referencePlaybackContext === context && context.owns(ownerID: owner)
                && (!(candidate is AVPlayerHLSBridgeEngine) || context.planGeneration == capturedPlanGeneration)
        }
        guard currentReferencePreparation() else { throw ReferencePlatformPreparationRetired() }
        // Only actual initial video preparation may use the automatic decoder
        // compatibility policy. Manual and external/native mode transitions
        // preflight their exact chosen declaration and never silently switch.
        func commitInitialAVFallback()->PlayerStreamSource? {
            guard allowsInitialAdvertisedAVFallback,!preservesCurrentItem,!candidate.hasMedia,!hasPresentedPlayback,
                  capturedPlanGeneration==0,currentReferencePreparation(),let fence=referenceOwnerFence(for:candidate),
                  let fallback=context.advertisedAVFallback(ownerID:owner,base:source),
                  let committed=context.commitAdvertisedAVFallback(fallback,expected:context.currentPlan,ownerID:owner,base:source,
                    apply:{self.commitReferenceRecoveredSource(expected:source,replacement:$0,fence:fence,engine:candidate)}) else{return nil}
            capturedPlanGeneration=context.planGeneration
            return context.sourceForAVTransition(base:committed,position:source.resumeTime,mode:source.playbackContentMode)
        }
        let preparedSource: PlayerStreamSource
        if candidate is AVPlayerHLSBridgeEngine {
            if let current=context.sourceForAVTransition(base:source,position:source.resumeTime,mode:source.playbackContentMode),
               AVPlayerHLSBridgeEngine.canPrepareStreamSource(current){preparedSource=current}
            else if let fallback=commitInitialAVFallback(){preparedSource=fallback}
            else{throw PlayerEngineError.unsupportedMedia}
        } else if let mpvEngine = candidate as? MPVPlayerRenderingEngine {
            guard let current = context.sourceForPlatformTransition(base: source, position: source.resumeTime, mode: source.playbackContentMode),
                  source.playbackContentMode == .video else { throw PlayerEngineError.unsupportedMedia }
            preparedSource = current
            context.configureReferenceMPV(mpvEngine, ownerCurrent: { [weak self, weak candidate, weak context] in
                guard let self, let candidate, let context else { return false }
                return !self.isTerminated && self.engine === candidate && self.mediaPreparationGeneration == generation
                    && self.referencePlaybackContext === context && context.owns(ownerID: owner)
            })
        } else { throw PlayerEngineError.unsupportedMedia }
        do {
            if preservesCurrentItem {
                try await candidate.preparePreservingCurrentItemUntilReplacement(source: preparedSource)
            } else { try await candidate.prepare(source: preparedSource) }
        } catch {
            guard currentReferencePreparation(), !(error is CancellationError) else {
                throw ReferencePlatformPreparationRetired()
            }
            if candidate is AVPlayerHLSBridgeEngine,let reason=candidate.lastFailureReason,
               Self.admitsAdvertisedAVFallback(reason),let fallback=commitInitialAVFallback() {
                do{try await candidate.prepare(source:fallback)}catch {
                    guard currentReferencePreparation(),!(error is CancellationError) else{throw ReferencePlatformPreparationRetired()}
                    throw error
                }
            }else{throw error}
        }
        guard currentReferencePreparation() else { throw ReferencePlatformPreparationRetired() }
    }
    private func streamSourceForPreparation() -> PlayerStreamSource {
        let baseSource: PlayerStreamSource = if let directURL = airPlayDirectStreamURL, !isAudioOnlyPlayback {
            streamSource.withDirectExternalStream(url: directURL, isLive: isLiveStream)
        } else {
            streamSource
        }
        let pendingResumeTime = pendingStartupResume?.time ?? 0
        let currentResumeTime = currentTime.isFinite ? max(currentTime, 0) : 0
        let resumeTarget: TimeInterval
        if currentResumeTime > 0.25 {
            resumeTarget = currentResumeTime
        } else if pendingResumeTime > 0.25 {
            resumeTarget = pendingResumeTime
        } else { resumeTarget = baseSource.resumeTime }
        guard resumeTarget.isFinite, resumeTarget > 0.25 else { return baseSource }
        return baseSource.withResumeTime(resumeTarget, preservingInitialDiagnostic: true)
    }
    private func seekRecoveryPreparationSource(targetTime: TimeInterval?) -> PlayerStreamSource {
        guard let targetTime, targetTime.isFinite, targetTime > 0.25 else { return streamSourceForPreparation() }
        return streamSourceForPreparation().withResumeTime(targetTime)
    }
    private func startPreparedPlayback(allowsDetachedSurface: Bool = false) {
        guard !isTerminated else { return }
        guard engine.hasMedia else { return }
        guard canActivatePlayback(allowsDetachedSurface: allowsDetachedSurface) else { return }
        wantsAutoplay = true
        isPreparing = false
        isBuffering = !hasPresentedPlayback || isAwaitingAppBackgroundSurfaceRecovery
        playbackPhase = hasPresentedPlayback && !isAwaitingAppBackgroundSurfaceRecovery
            ? .playing : (hasPresentedPlayback ? .buffering : .waitingForFirstFrame)
        loadingProgress = max(loadingProgress, 0.78)
        isPlaying = true
        if !hasPresentedPlayback && !isStandbyReady {
            if expectsForegroundLocalVideoDisplay {
                isSuppressingAudioForStartupFirstFrame = true
                engine.setTemporaryAudioSuppressed(true)
            } else if canBypassStartupFirstFrameAudioSuppression {
                releaseStartupFirstFrameAudioSuppressionIfNeeded()
            }
        } else {
            isSuppressingAudioForStartupFirstFrame = false
        }
        PlayerMetricsLog.signpostEvent(
            "PlayerPlayback", message: "id=\(metricsID) start hasPresented=\(hasPresentedPlayback)")
        PlayerMetricsLog.logger.info(
            "playRequested id=\(self.metricsID, privacy: .public) elapsedMs=\(PlayerMetricsLog.elapsedMilliseconds(since: self.metricsStartTime), format: .fixed(precision: 1), privacy: .public)"
        )
        PlayerMetricsLog.record(.playRequested, metricsID: metricsID, title: title, message: elapsedMessage())
        #if DEBUG
            PlayerMetricsLog.recordStartupTraceEvent(
                metricsID: metricsID, event: "playIssued", fields: ["rate": String(playbackRate.rawValue)])
        #endif
        engine.play()
        engine.setPlaybackRate(playbackRate.rawValue)
        if startupResumePolicy == .deferred {
            applyResumeTimeIfNeeded()
        } else { scheduleImmediateResumeCorrectionIfNeeded() }
        refreshPlaybackState()
        invalidatePictureInPicturePlaybackState()
        schedulePlaybackRecoveryWatchdog(reason: hasPresentedPlayback ? .stall : .firstFrame)
        if !hasPresentedPlayback, startupStallCount > 0, !didTriggerStartupStallPressure, playbackPhase != .paused {
            scheduleStartupStallTimerIfNeeded()
        }
    }
    private func performTrackedStartupResumeSeek(
        seekTarget: TimeInterval, reportedTarget: TimeInterval, reason: String, logsInfo: Bool) -> String? {
        let seekStart = CACurrentMediaTime()
        guard let time = engine.seek(toTime: seekTarget) else { return nil }
        let seekElapsed = PlayerMetricsLog.elapsedMilliseconds(since: seekStart)
        updatePlaybackTime(time, force: true, countsAsNaturalPlayback: false, isExplicitSeek: true)
        beginStartupResumeRecoveryTracking(
            reason: reason, targetTime: reportedTarget, appliedTime: time, startedAt: seekStart,
            engineElapsedMilliseconds: seekElapsed)
        if logsInfo {
            PlayerMetricsLog.logger.info(
                "startupResumeSeek id=\(self.metricsID, privacy: .public) reason=\(reason, privacy: .public) target=\(reportedTarget, format: .fixed(precision: 2), privacy: .public) applied=\(time, format: .fixed(precision: 2), privacy: .public) engineMs=\(seekElapsed, format: .fixed(precision: 1), privacy: .public)"
            )
        }
        PlayerMetricsLog.record(.resumeDecision, metricsID: metricsID, title: title, message:
                "player applied reason=\(reason) target=\(String(format: "%.2fs", reportedTarget)) applied=\(String(format: "%.2fs", time)) engine=\(String(format: "%.0fms", seekElapsed))"
        )
        return "reason=\(reason) applied=\(String(format: "%.2f", time)) engine=\(String(format: "%.1f", seekElapsed))ms"
    }
    @discardableResult private func applyPendingStartupResumeIfPossible() -> Bool {
        guard let pendingResume = pendingStartupResume, engine.hasMedia, canActivatePlayback() else { return false }
        let signpostState = PlayerMetricsLog.beginSignpostedInterval("PlayerStartupResume",
            message: "reason=\(pendingResume.reason) target=\(String(format: "%.2f", pendingResume.time))")
        var signpostMessage = "reason=\(pendingResume.reason) pending"
        defer { PlayerMetricsLog.endSignpostedInterval("PlayerStartupResume", signpostState, message: signpostMessage) }
        let currentPlaybackTime = max(engine.snapshot(durationHint: durationHint).currentTime ?? 0, currentTime)
        guard pendingResume.time > currentPlaybackTime + forcedPlaybackTimeGuardTolerance
                || currentPlaybackTime <= forcedPlaybackTimeGuardTolerance else {
            PlayerMetricsLog.record(.resumeDecision, metricsID: metricsID, title: title, message:
                    "player skipped reason=\(pendingResume.reason) target=\(String(format: "%.2fs", pendingResume.time)) current=\(String(format: "%.2fs", currentPlaybackTime))"
            )
            self.pendingStartupResume = nil
            signpostMessage =
                "reason=\(pendingResume.reason) skipped current=\(String(format: "%.2f", currentPlaybackTime))"
            return false
        }
        guard let appliedSignpost = performTrackedStartupResumeSeek(
                seekTarget: pendingResume.time, reportedTarget: pendingResume.time, reason: pendingResume.reason,
                logsInfo: true) else {
            signpostMessage = "reason=\(pendingResume.reason) failed no-seek"
            return false
        }
        self.pendingStartupResume = nil
        signpostMessage = appliedSignpost
        if wantsAutoplay {
            resumePreparedPlaybackAfterSeek()
        } else {
            refreshPlaybackState()
            invalidatePictureInPicturePlaybackState()
        }
        return true
    }
    private func resumePreparedPlaybackAfterSeek() {
        guard !isTerminated else { return }
        guard engine.hasMedia else { return }
        guard canActivatePlayback() else { return }
        wantsAutoplay = true
        isPreparing = false
        isPlaying = true
        if hasPresentedPlayback {
            playbackPhase = isBuffering ? .buffering : .playing
        } else {
            isBuffering = true
            loadingProgress = max(loadingProgress, 0.78)
            playbackPhase = .waitingForFirstFrame
        }
        if expectsForegroundLocalVideoDisplay {
            engine.recoverSurfaceForSeekResume()
            refreshSurfaceLayout()
        }
        engine.play()
        engine.setPlaybackRate(playbackRate.rawValue)
        refreshPlaybackState()
        invalidatePictureInPicturePlaybackState()
        if !hasPresentedPlayback {
            schedulePlaybackRecoveryWatchdog(reason: .firstFrame)
        } else if isBuffering { schedulePlaybackRecoveryWatchdog(reason: .stall) }
    }
    private func cancelStartupResumeCorrectionAfterUserSeek() {
        if let token=streamSource.resumeMeasurement {
            StartupTapMeasurementLedger.shared.invalidateResumeMeasurement(token,reason:"userSeekBeforeResumeFrame")
        }
        deferredStartupResumeTask?.cancel()
        deferredStartupResumeTask = nil
        cancelStartupResumeRetryTask()
        cancelStartupResumeRecoveryTracking()
        if resumeTime > 0.25 { didApplyResumeTime = true }
    }
    private func beginStartupResumeRecoveryTracking(
        reason: String, targetTime: TimeInterval, appliedTime: TimeInterval, startedAt: CFTimeInterval,
        engineElapsedMilliseconds: Double?) {
        guard targetTime > 0.25 else { return }
        cancelStartupResumeRecoveryTracking()
        let metric = PendingStartupResumeRecoveryMetric(
            reason: reason, targetTime: targetTime, appliedTime: appliedTime, startedAt: startedAt,
            engineElapsedMilliseconds: engineElapsedMilliseconds)
        pendingResumeRecoveryMetric = metric
        let baselineSurfaceGeneration = surfaceAttachmentGeneration
        resumeRecoveryWatchdogTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: self.resumeRecoveryWatchdogDelayNanoseconds)
            guard !Task.isCancelled, !self.isTerminated, let pending = self.pendingResumeRecoveryMetric,
                pending.id == metric.id, self.hasCurrentSurface(generation: baselineSurfaceGeneration) else { return }
            let snapshot = self.engine.snapshot(durationHint: self.durationHint)
            if let snapshotTime = snapshot.currentTime, snapshot.isPlaying || self.hasPresentedPlayback,
                self.isStartupResumeRecoveryMatch(currentTime: snapshotTime, pending: pending) {
                self.finishStartupResumeRecoveryMetric(
                    pending, recovered: true, currentTime: snapshotTime, source: "watchdog")
                return }
            self.finishStartupResumeRecoveryMetric(
                pending, recovered: false, currentTime: snapshot.currentTime ?? self.currentTime, source: "watchdog")
        }
    }
    private func recordStartupResumeRecoveryIfNeeded(currentTime: TimeInterval, source: String) {
        guard let pending = pendingResumeRecoveryMetric else { return }
        guard isStartupResumeRecoveryMatch(currentTime: currentTime, pending: pending) else { return }
        finishStartupResumeRecoveryMetric(pending, recovered: true, currentTime: currentTime, source: source)
    }
    private func finishStartupResumeRecoveryMetric(
        _ pending: PendingStartupResumeRecoveryMetric, recovered: Bool, currentTime: TimeInterval, source: String) {
        guard pendingResumeRecoveryMetric?.id == pending.id else { return }
        resumeRecoveryWatchdogTask?.cancel()
        resumeRecoveryWatchdogTask = nil
        pendingResumeRecoveryMetric = nil
        PlayerMetricsLog.record(.resumeRecovery, metricsID: metricsID, title: title,
            message: startupResumeRecoveryMessage(
                reason: pending.reason, targetTime: pending.targetTime, appliedTime: pending.appliedTime,
                elapsedMilliseconds: PlayerMetricsLog.elapsedMilliseconds(since: pending.startedAt),
                engineElapsedMilliseconds: pending.engineElapsedMilliseconds, currentTime: currentTime,
                recovered: recovered, source: source))
    }
    private func startupResumeRecoveryMessage(
        reason: String, targetTime: TimeInterval, appliedTime: TimeInterval, elapsedMilliseconds: Double,
        engineElapsedMilliseconds: Double?, currentTime: TimeInterval, recovered: Bool, source: String) -> String {
        var parts = [reason, "recovered=\(recovered)"]
        parts.append("target=\(String(format: "%.2fs", targetTime))")
        parts.append("applied=\(String(format: "%.2fs", appliedTime))")
        parts.append("current=\(String(format: "%.2fs", currentTime))")
        parts.append("total=\(String(format: "%.0fms", elapsedMilliseconds))")
        if let engineElapsedMilliseconds {
            parts.append("engine=\(String(format: "%.0fms", engineElapsedMilliseconds))")
        }
        parts.append("source=\(source)")
        return parts.joined(separator: " ")
    }
    private func isStartupResumeRecoveryMatch(currentTime: TimeInterval, pending: PendingStartupResumeRecoveryMetric)
        -> Bool {
        let targetTime = pending.targetTime
        let toleranceBefore = max(0.9, min(targetTime * 0.03, 1.8))
        let toleranceAfter = max(4.0, min(targetTime * 0.12, 10.0))
        return currentTime >= max(targetTime - toleranceBefore, 0) && currentTime <= targetTime + toleranceAfter
    }
    private func cancelStartupResumeRecoveryTracking() {
        resumeRecoveryWatchdogTask?.cancel()
        resumeRecoveryWatchdogTask = nil
        pendingResumeRecoveryMetric = nil
    }
    private func bindEngine(_ engine: PlayerRenderingEngine, restoreVolumeState: Bool) {
        engine.setBackgroundPlaybackEnabled(continuesPlaybackInBackground)
        engineCallbackGeneration &+= 1
        let callbackGeneration = engineCallbackGeneration
        if restoreVolumeState {
            engine.setVolume(volume)
            engine.setMuted(isMuted)
            engine.setPlaybackRate(playbackRate.rawValue)
        } else {
            volume = engine.volume
            isMuted = engine.isMuted
        }
        engine.onPlaybackStateChange = { [weak self] state in
            guard let self, self.isCurrentEngineCallbackGeneration(callbackGeneration) else { return }
            self.handleEnginePlaybackState(state)
        }
        engine.onPlaybackIntentChange = { [weak self] wantsPlayback in
            guard let self, self.isCurrentEngineCallbackGeneration(callbackGeneration) else { return }
            self.handleEnginePlaybackIntentChange(wantsPlayback)
        }
        engine.onLoadingProgressChange = { [weak self] progress in
            guard let self, self.isCurrentEngineCallbackGeneration(callbackGeneration) else { return }
            self.handleEngineLoadingProgress(progress)
        }
        engine.onFirstFrame = { [weak self] currentTime in
            guard let self, self.isCurrentEngineCallbackGeneration(callbackGeneration) else { return }
            self.handleEngineFirstFrame(currentTime)
        }
        engine.onExternalPlaybackActiveChange = { [weak self] isActive in
            guard let self, self.isCurrentEngineCallbackGeneration(callbackGeneration) else { return }
            if self.isExternalPlaybackActivePublished != isActive {
                self.isExternalPlaybackActivePublished = isActive
            }
            if isActive, self.canBypassStartupFirstFrameAudioSuppression {
                self.releaseStartupFirstFrameAudioSuppressionIfNeeded()
            }
            self.syncStandbyPictureInPictureAnchorIfNeeded()
        }
        if let mpvEngine = engine as? MPVPlayerRenderingEngine {
            mpvEngine.onAcceptedLocalAudioSeekRetired = { [weak self] target, shouldPlay in
                guard let self, self.isCurrentEngineCallbackGeneration(callbackGeneration),
                      self.navigationAudioSuspension == nil, ActivePlaybackCoordinator.shared.isActive(self)
                else { return false }
                return self.onAcceptedLocalAudioSeekRetired?(target, shouldPlay) == true
            }
        }
        isExternalPlaybackActivePublished = engine.isExternalPlaybackActive
        engine.setViewModel(self)
        engineBindingRevision &+= 1
        syncEngineDiagnostics(force: true)
    }
    private func isCurrentEngineCallbackGeneration(_ generation: Int) -> Bool {
        !isTerminated && engineCallbackGeneration == generation
    }
    var currentStartConfirmedFailedVideoURLs: Set<URL> { engine.currentStartConfirmedFailedVideoURLs }
    func consumeFailurePlaybackIntent() -> Bool? {
        guard !isTerminated,
            let snapshot = failurePlaybackIntentSnapshot,
            snapshot.engineCallbackGeneration == engineCallbackGeneration
        else { return nil }
        failurePlaybackIntentSnapshot = nil
        return snapshot.intent
    }
    private func startTimeObserver() {
        timeObserver?.invalidate()
        let timer = Timer(timeInterval: playbackStateRefreshInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isTerminated else { return }
                let baselineSurfaceGeneration = self.surfaceAttachmentGeneration
                guard self.hasCurrentSurface(generation: baselineSurfaceGeneration) else { return }
                self.refreshPlaybackState()
            }
        }
        timer.tolerance = PlayerPlaybackPollingPolicy.timerTolerance(for: playbackStateRefreshInterval)
        RunLoop.main.add(timer, forMode: .common)
        timeObserver = timer
    }
    private func rescheduleTimeObserverIfNeeded(force: Bool = false) {
        let desiredInterval = desiredPlaybackStateRefreshInterval()
        guard force || timeObserver == nil || abs(desiredInterval - playbackStateRefreshInterval) > 0.05 else { return }
        playbackStateRefreshInterval = desiredInterval
        startTimeObserver()
    }
    private func desiredPlaybackStateRefreshInterval() -> TimeInterval {
        let env = PlaybackEnvironment.current
        let isTransitional = isPreparing || isBuffering || playbackPhase == .waitingForFirstFrame
            || playbackPhase == .recovering || playbackPhase == .seeking
        return PlayerPlaybackPollingPolicy.refreshInterval(
            isUserSeeking: isUserSeeking,
            isTransitional: isTransitional,
            hasActiveSponsorBlock: sponsorBlockEnabled && !sponsorBlockSegments.isEmpty && wantsAutoplay && engine.hasMedia,
            isActivelyPlaying: wantsAutoplay || isPlaying,
            playbackRate: playbackRate.rawValue,
            isPowerConstrained: env.isLowPowerModeEnabled || env.isThermallyConstrained,
            isAppInBackground: isAppInBackgroundForNowPlaying)
    }
    private func refreshPlaybackState() {
        guard !isTerminated else { return }
        let isActiveSession = ActivePlaybackCoordinator.shared.isActive(self)
        guard isActiveSession || !wantsAutoplay else { return }
        if !isActiveSession, !isPlaying, !isPreparing, !isBuffering, !isUserSeeking, !isPictureInPictureActive,
            errorMessage == nil, engine.playbackErrorMessage == nil
        { return }
        let baselineSurfaceGeneration = surfaceAttachmentGeneration
        syncEngineDiagnosticsForPeriodicRefresh()
        if let playbackErrorMessage = engine.playbackErrorMessage {
            if errorMessage != playbackErrorMessage { errorMessage = playbackErrorMessage }
            if isPreparing { isPreparing = false }
            if isPlaying { isPlaying = false }
            if wantsAutoplay { wantsAutoplay = false }
            let failedPhase: PlayerPlaybackPhase = .failed(playbackErrorMessage)
            if playbackPhase != failedPhase { playbackPhase = failedPhase }
            invalidatePictureInPicturePlaybackState()
            syncRemotePlaybackControls()
            return }
        let snapshot = engine.snapshot(durationHint: durationHint)
        if applyReferenceLateHistoryIfNeeded(snapshot: snapshot) { return }
        if isSwappedToAVPlayerForMPVBackgroundPiP, standbyPiPPendingResumeTime != nil,
            engine.hasMedia, snapshot.isPlaying, let snapshotTime = snapshot.currentTime, snapshotTime > 0.25
        {
            standbyPiPPendingResumeTime = nil
        }
        if snapshot.isPlaying { recordManualResumeTransportPlaying(at: CACurrentMediaTime()) }
        if snapshot.bufferObservationAvailable || isUsingMPVEngine {
            // MPV unknown cache ranges must clear the previous seek epoch's UI.
            playbackClock.updateBufferedRanges(snapshot.bufferedRanges)
        }
        updateSeekBufferProgressIfNeeded(snapshot)
        var acceptedSnapshotTime: TimeInterval?
        if let snapshotTime = snapshot.currentTime, updatePlaybackTime(snapshotTime) {
            acceptedSnapshotTime = currentTime
            if isPreparing { isPreparing = false }
            if isBuffering, hasPresentedPlayback, snapshot.isPlaying, !isAwaitingAppBackgroundSurfaceRecovery {
                isBuffering = false
            }
        }
        if let snapshotDuration = snapshot.duration { updateDuration(snapshotDuration) }
        if snapshot.isPlaying, canBypassStartupFirstFrameAudioSuppression {
            releaseStartupFirstFrameAudioSuppressionIfNeeded()
        }
        if !hasPresentedPlayback, snapshot.isPlaying, hasCurrentSurface(generation: baselineSurfaceGeneration),
            acceptFirstFramePresentationFallback(currentTime: snapshot.currentTime, source: "snapshot")
        { acceptedSnapshotTime = snapshot.currentTime ?? currentTime }
        if wantsAutoplay, !isUserSeeking, !isPreparing, mediaPreparationTask == nil, engine.hasMedia, !snapshot.isPlaying, errorMessage == nil,
            canActivatePlayback(generation: baselineSurfaceGeneration) {
            engine.play()
            engine.setPlaybackRate(playbackRate.rawValue)
            if !hasPresentedPlayback, !isBuffering { isBuffering = true }
        }
        let isPresentedPlaybackStalled: Bool
        if hasPresentedPlayback, wantsAutoplay, engine.hasMedia, !snapshot.isPlaying, !isUserSeeking, errorMessage == nil {
            let now = currentMonotonicTimeForStallGrace()
            let stalledSince = presentedPlaybackNotPlayingSince ?? now
            if presentedPlaybackNotPlayingSince == nil {
                presentedPlaybackNotPlayingSince = stalledSince
            }
            isPresentedPlaybackStalled = (now - stalledSince) >= Self.presentedPlaybackStallPlayingGraceSeconds
            if isPresentedPlaybackStalled, !isBuffering {
                isBuffering = true
            }
        } else {
            presentedPlaybackNotPlayingSince = nil
            isPresentedPlaybackStalled = false
        }
        let shouldDisplayPlaying = snapshot.isPlaying
            || (wantsAutoplay && engine.hasMedia && errorMessage == nil && !isPresentedPlaybackStalled)
        if isPlaying != shouldDisplayPlaying { isPlaying = shouldDisplayPlaying }
        if !clearUserSeekOverlayAfterPlaybackStartsIfNeeded(snapshot: snapshot) {
            let enteredSeeking = playbackPhase != .seeking
            if isPlaying { isPlaying = false }
            if isPreparing { isPreparing = false }
            if !isBuffering { isBuffering = true }
            if enteredSeeking {
                playbackPhase = .seeking
                rescheduleTimeObserverIfNeeded(force: true)
            }
            return }
        updatePhaseFromSnapshot(snapshot)
        if isSeekable != snapshot.isSeekable { isSeekable = snapshot.isSeekable }
        syncPictureInPictureState()
        if let snapshotTime = acceptedSnapshotTime { skipSponsorBlockSegmentIfNeeded(at: snapshotTime) }
        rescheduleTimeObserverIfNeeded()
    }
    private func updatePhaseFromSnapshot(_ snapshot: PlayerPlaybackSnapshot) {
        let nextPhase: PlayerPlaybackPhase
        if let errorMessage {
            nextPhase = .failed(errorMessage)
        } else if isAwaitingAppBackgroundSurfaceRecovery {
            if !isBuffering { isBuffering = true }
            nextPhase = .buffering
        } else if isPreparing {
            nextPhase = .preparing
        } else if playbackPhase == .recovering {
            if hasPresentedPlayback, snapshot.isPlaying { nextPhase = .playing } else { nextPhase = .recovering }
        } else if isBuffering {
            nextPhase = hasPresentedPlayback ? .buffering : .waitingForFirstFrame
        } else if snapshot.isPlaying {
            nextPhase = hasPresentedPlayback ? .playing : .waitingForFirstFrame
        } else if engine.hasMedia {
            nextPhase = wantsAutoplay ? .ready : .paused
        } else { nextPhase = .idle }
        if playbackPhase != nextPhase { playbackPhase = nextPhase }
    }
    private func applyResumeTimeIfNeeded() {
        guard !didApplyResumeTime, resumeTime > 0.25 else { return }
        didApplyResumeTime = true
        let milliseconds = Int32(min(resumeTime * 1000, Double(Int32.max)))
        let generation = mediaPreparationGeneration
        let baselineSurfaceGeneration = surfaceAttachmentGeneration
        let signpostState = PlayerMetricsLog.beginSignpostedInterval(
            "PlayerStartupResume", message: "reason=deferredStartup target=\(String(format: "%.2f", resumeTime))")
        deferredStartupResumeTask?.cancel()
        deferredStartupResumeTask = Task { @MainActor [weak self] in
            guard let self else {
                PlayerMetricsLog.endSignpostedInterval(
                    "PlayerStartupResume", signpostState, message: "reason=deferredStartup cancelled")
                return }
            var signpostMessage = "reason=deferredStartup waiting"
            defer {
                if self.mediaPreparationGeneration == generation { self.deferredStartupResumeTask = nil }
                PlayerMetricsLog.endSignpostedInterval("PlayerStartupResume", signpostState, message: signpostMessage)
            }
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled, !self.isTerminated, self.mediaPreparationGeneration == generation,
                self.hasCurrentSurface(generation: baselineSurfaceGeneration),
                ActivePlaybackCoordinator.shared.isActive(self) else {
                signpostMessage = "reason=deferredStartup cancelled"
                return }
            signpostMessage = self.performTrackedStartupResumeSeek(
                    seekTarget: TimeInterval(milliseconds) / 1000, reportedTarget: self.resumeTime,
                    reason: "deferredStartup", logsInfo: false) ?? "reason=deferredStartup failed no-seek"
            if self.wantsAutoplay, self.canActivatePlayback(generation: baselineSurfaceGeneration) {
                self.engine.play()
                self.engine.setPlaybackRate(self.playbackRate.rawValue)
            }
        }
    }
    private func applyImmediateResumeTimeIfNeeded() {
        guard !didApplyResumeTime, resumeTime > 0.25 else { return }
        didApplyResumeTime = true
        if isUsingMPVEngine, (engine.startupWaitState.reason == .preFileLoad || engine.startupWaitState.reason == .initialExternalAudioOpen) {
            // MPV already received `start=<resumeTime>` in prepare(source:); never issue an early seek pre-FILE_LOADED.
            scheduleImmediateResumeCorrectionIfNeeded()
            return
        }
        seekToStartupResumeTime(reason: "prepareReturned")
        scheduleImmediateResumeCorrectionIfNeeded()
    }
    private func scheduleImmediateResumeCorrectionIfNeeded() {
        guard startupResumePolicy == .immediate, resumeTime > 0.25, lastUserSeekAt == nil else { return }
        cancelStartupResumeRetryTask()
        let targetTime = resumeTime
        let retryGeneration = advanceStartupResumeRetryGeneration()
        let usesMPV = isUsingMPVEngine
        startupResumeRetryTask = Task { @MainActor [weak self] in
            if usesMPV {
                // Suppress 90/180ms pre-FILE_LOADED double-seeks when MPV already has `start=`;
                // wait until FILE_LOADED and only correct if post-FILE_LOADED position is clearly un-resumed.
                for delay: UInt64 in [250_000_000, 350_000_000, 500_000_000, 750_000_000, 1_000_000_000] {
                    try? await Task.sleep(nanoseconds: delay)
                    guard let self, !Task.isCancelled, !self.isTerminated,
                        self.startupResumeRetryGeneration == retryGeneration, self.canActivatePlayback()
                    else { return }
                    if self.engine.startupWaitState.reason == .preFileLoad || self.engine.startupWaitState.reason == .initialExternalAudioOpen { continue }
                    let currentPlaybackTime = max(
                        self.engine.snapshot(durationHint: self.durationHint).currentTime ?? 0, self.currentTime)
                    let clearlyUnresumed = targetTime > 5.0
                        ? currentPlaybackTime < 2.0
                        : !self.hasReachedStartupResumeTarget(currentPlaybackTime, targetTime: targetTime)
                    if !clearlyUnresumed {
                        self.recordStartupResumeRecoveryIfNeeded(currentTime: currentPlaybackTime, source: "mpvStart")
                        self.clearStartupResumeRetryTaskIfCurrent(retryGeneration)
                        return
                    }
                    self.seekToStartupResumeTime(reason: "mpvPostFileLoadedCorrection")
                    if self.wantsAutoplay, self.canActivatePlayback() {
                        self.engine.play()
                        self.engine.setPlaybackRate(self.playbackRate.rawValue)
                    }
                    self.clearStartupResumeRetryTaskIfCurrent(retryGeneration)
                    return
                }
                self?.clearStartupResumeRetryTaskIfCurrent(retryGeneration)
                return
            }
            for delay: UInt64 in [90_000_000, 180_000_000, 320_000_000, 520_000_000, 850_000_000] {
                try? await Task.sleep(nanoseconds: delay)
                guard let self, !Task.isCancelled, !self.isTerminated,
                    self.startupResumeRetryGeneration == retryGeneration, self.canActivatePlayback() else { return }
                let currentPlaybackTime = max(
                    self.engine.snapshot(durationHint: self.durationHint).currentTime ?? 0, self.currentTime)
                if self.hasReachedStartupResumeTarget(currentPlaybackTime, targetTime: targetTime) {
                    self.recordStartupResumeRecoveryIfNeeded(currentTime: currentPlaybackTime, source: "retry")
                    PlayerMetricsLog.record(.resumeDecision, metricsID: self.metricsID, title: self.title, message:
                            "player verified reason=retry target=\(String(format: "%.2fs", targetTime)) current=\(String(format: "%.2fs", currentPlaybackTime))"
                    )
                    self.clearStartupResumeRetryTaskIfCurrent(retryGeneration)
                    return }
                self.seekToStartupResumeTime(reason: "retry")
                if self.wantsAutoplay, self.canActivatePlayback() {
                    self.engine.play()
                    self.engine.setPlaybackRate(self.playbackRate.rawValue)
                }
            }
            self?.clearStartupResumeRetryTaskIfCurrent(retryGeneration)
        }
    }
    @discardableResult private func seekToStartupResumeTime(reason: String) -> Bool {
        guard resumeTime > 0.25, engine.hasMedia, canActivatePlayback() else { return false }
        let currentPlaybackTime = max(engine.snapshot(durationHint: durationHint).currentTime ?? 0, currentTime)
        guard !hasReachedStartupResumeTarget(currentPlaybackTime, targetTime: resumeTime) else {
            PlayerMetricsLog.record(.resumeDecision, metricsID: metricsID, title: title, message:
                    "player skipped reason=\(reason) target=\(String(format: "%.2fs", resumeTime)) current=\(String(format: "%.2fs", currentPlaybackTime))"
            )
            return false
        }
        let signpostState = PlayerMetricsLog.beginSignpostedInterval(
            "PlayerStartupResume", message: "reason=\(reason) target=\(String(format: "%.2f", resumeTime))")
        var signpostMessage = "reason=\(reason) pending"
        defer { PlayerMetricsLog.endSignpostedInterval("PlayerStartupResume", signpostState, message: signpostMessage) }
        guard let appliedSignpost = performTrackedStartupResumeSeek(
                seekTarget: resumeTime, reportedTarget: resumeTime, reason: reason, logsInfo: true) else {
            signpostMessage = "reason=\(reason) failed no-seek"
            return false
        }
        signpostMessage = appliedSignpost
        return true
    }
    private func hasReachedStartupResumeTarget(_ currentPlaybackTime: TimeInterval, targetTime: TimeInterval) -> Bool {
        currentPlaybackTime.isFinite
            && currentPlaybackTime >= max(targetTime - startupResumeVerificationToleranceBefore, 0)
    }
    @discardableResult private func updatePlaybackTime(
        _ time: TimeInterval, force: Bool = false, countsAsNaturalPlayback: Bool = true, isExplicitSeek: Bool = false
    ) -> Bool {
        let normalizedTime = max(time, 0)
        guard force || !shouldIgnoreStalePlaybackTimeAfterForcedSeek(normalizedTime) else { return false }
        guard force || !shouldIgnoreStartupPlaybackTimeOutlier(normalizedTime) else { return false }
        if countsAsNaturalPlayback, normalizedTime > 0 {
            if canBypassStartupFirstFrameAudioSuppression {
                releaseStartupFirstFrameAudioSuppressionIfNeeded()
            }
            cancelDeferredBufferingIndicator()
            if hasPresentedPlayback, !isAwaitingAppBackgroundSurfaceRecovery {
                if isBuffering { isBuffering = false }
                if loadingProgress != 1 { loadingProgress = 1 }
            }
            recordStartupResumeRecoveryIfNeeded(currentTime: normalizedTime, source: "playbackTime")
            recordSeekRecoveryIfNeeded(currentTime: normalizedTime, source: "playbackTime")
        }
        if force || (currentTime <= 0 && normalizedTime > 0) || abs(currentTime - normalizedTime) >= 0.2 {
            currentTime = normalizedTime
            playbackClock.update(
                time: normalizedTime, duration: displayDuration, force: force, isExplicitSeek: isExplicitSeek)
            syncRemotePlaybackControls(forceNowPlayingTimeUpdate: force)
        } else if force {
            playbackClock.update(
                time: normalizedTime, duration: displayDuration, force: true, isExplicitSeek: isExplicitSeek)
            syncRemotePlaybackControls(forceNowPlayingTimeUpdate: true)
        }
        if force {
            installForcedPlaybackTimeGuard(for: normalizedTime)
        } else { clearForcedPlaybackTimeGuardIfSatisfied(by: normalizedTime) }
        return true
    }
    private func handleEngineFirstFrame(_ time: TimeInterval) {
        guard !isTerminated, !failedAttemptFenceActive else { return }
        if isStandbyPrewarm {
            guard !didFailStandbyPrewarm else { return }
            pendingEngineFirstFrameTime = max(time, 0)
            return
        }
        standbyPiPPendingResumeTime = nil
        syncEnginePresentationSize()
        guard surfaceView != nil else {
            pendingEngineFirstFrameTime = max(time, 0)
            return }
        acceptEngineFirstFrame(time, source: "engine")
    }
    private func consumePendingEngineFirstFrameIfPossible() {
        guard let pendingEngineFirstFrameTime, !isTerminated, !isStandbyPrewarm, surfaceView != nil, engine.hasMedia,
            errorMessage == nil
        else { return }
        self.pendingEngineFirstFrameTime = nil
        acceptEngineFirstFrame(pendingEngineFirstFrameTime, source: "engine-deferred")
    }
    private func schedulePendingEngineFirstFrameConsumptionIfNeeded(generation: Int) {
        guard pendingEngineFirstFrameTime != nil else { return }
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, !self.isTerminated, self.hasCurrentSurface(generation: generation) else { return }
            self.consumePendingEngineFirstFrameIfPossible()
        }
    }
    private func schedulePlaybackActivationAfterSurfaceAttachIfNeeded(generation: Int) {
        guard wantsAutoplay, !isTerminated, errorMessage == nil,
            ActivePlaybackCoordinator.shared.isActive(self)
        else { return }
        if hasCurrentSurface(generation: generation) {
            if mediaPreparationTask != nil {
                return
            }
            if engine.hasMedia {
                if !isLiveStream, !hasPresentedPlayback {
                    refreshSeamlessPlaybackHandoffResumeTarget()
                    let didApplyPendingResume = applyPendingStartupResumeIfPossible()
                    if didApplyPendingResume { return }
                    if startupResumePolicy == .immediate { applyImmediateResumeTimeIfNeeded() }
                }
                startPreparedPlayback()
            } else {
                prepareMediaAndPlay()
            }
            return
        }
        Task { @MainActor [weak self] in
            guard let self, !self.isTerminated, self.hasCurrentSurface(generation: generation), self.wantsAutoplay,
                self.errorMessage == nil, ActivePlaybackCoordinator.shared.isActive(self) else { return }
            if self.mediaPreparationTask != nil { return }
            if self.engine.hasMedia { self.startPreparedPlayback() } else { self.prepareMediaAndPlay() }
        }
    }
    private func acceptEngineFirstFrame(_ time: TimeInterval, source: String) {
        syncEngineDiagnostics(force: true)
        if isUserSeeking, wantsAutoplay {
            guard clearUserSeekOverlayAfterPlaybackStartsIfNeeded(snapshot: engine.snapshot(durationHint: durationHint))
            else {
                isPlaying = false
                isPreparing = false
                isBuffering = true
                playbackPhase = .seeking
                loadingProgress = max(loadingProgress, 0.22)
                rescheduleTimeObserverIfNeeded(force: true)
                return }
        }
        markPlaybackSurfaceReady()
        recordFirstFrameIfNeeded(currentTime: time, source: source)
        recordStartupResumeRecoveryIfNeeded(currentTime: time, source: source)
        recordSeekRecoveryIfNeeded(currentTime: time, source: source)
        if time > 0 { _ = updatePlaybackTime(time, force: currentTime <= 0, countsAsNaturalPlayback: false) }
        retryPendingMiniPlayerPictureInPictureStartIfNeeded(reason: "firstFrame")
    }
    private func retryPendingMiniPlayerPictureInPictureStartIfNeeded(reason: String) {
        guard !isTerminated, isTrackingMiniPlayerPictureInPictureStart, !didReceiveMiniPlayerPictureInPictureWillStart,
            !isPictureInPictureActive
        else { return }
        configurePictureInPictureIfNeeded()
        guard let controller = pictureInPictureController, !controller.isPictureInPictureActive,
            controller.isPictureInPicturePossible
        else { return }
        miniPlayerPictureInPictureIssueCount += 1
        let layerReady = engine.pictureInPictureContentSource()?.playerLayer?.isReadyForDisplay == true
        let hasWindow = surfaceView?.window != nil
        PlayerMetricsLog.diagnostic(
            "pipMiniStart issue=\(reason) attempt=\(miniPlayerPictureInPictureIssueCount) layerReady=\(layerReady) possible=\(controller.isPictureInPicturePossible) hasWindow=\(hasWindow)"
        )
        controller.startPictureInPicture()
    }
    private func recordFirstFrameIfNeeded(currentTime: TimeInterval, source: String) {
        guard !didRecordFirstFrameEvent else { return }
        didRecordFirstFrameEvent = true
        let normalizedTime = max(currentTime, 0)
        PlayerMetricsLog.signpostEvent(
            "PlayerFirstFrame", message: "source=\(source) current=\(String(format: "%.2f", normalizedTime))")
        PlayerMetricsLog.logger.info(
            "firstFrame id=\(self.metricsID, privacy: .public) source=\(source, privacy: .public) elapsedMs=\(PlayerMetricsLog.elapsedMilliseconds(since: self.metricsStartTime), format: .fixed(precision: 1), privacy: .public) current=\(normalizedTime, format: .fixed(precision: 2), privacy: .public)"
        )
        #if DEBUG
            PlayerMetricsLog.recordStartupTraceEvent(metricsID: metricsID, event: "firstFrame",
                fields: ["source": source, "currentTime": String(format: "%.2f", normalizedTime)])
        #endif
        PlayerMetricsLog.record(.firstFrame, metricsID: metricsID, title: title,
            message: "\(elapsedMessage()) source=\(source) time=\(String(format: "%.2f", normalizedTime))s")
        firstFrameElapsedMilliseconds = elapsedMilliseconds()
    }
    private func markPlaybackSurfaceReady() {
        let shouldNotifyFirstFrame = !hasPresentedPlayback
        let wasAwaitingAppBackgroundSurfaceRecovery = isAwaitingAppBackgroundSurfaceRecovery
        cancelDeferredBufferingIndicator()
        cancelStartupStallTimers()
        playbackRecoveryWatchdogTask?.cancel()
        playbackRecoveryWatchdogTask = nil
        recoveryAttemptCount = 0
        resetPlaybackRecoveryWaitTracking()
        isPlaybackSurfaceReady = true
        isCurrentPlaybackSurfaceReadyForDisplay = surfaceView != nil
        surfaceReadinessConfirmationTask?.cancel()
        surfaceReadinessConfirmationTask = nil
        hasPresentedPlayback = true
        completeSeamlessPlaybackHandoffIfNeeded()
        isSuppressingAudioForStartupFirstFrame = false
        engine.setTemporaryAudioSuppressed(false)
        if shouldNotifyFirstFrame {
            if startupMediaWarmupTask == nil { startStartupMediaWarmup(for: streamSourceForPreparation()) }
            onFirstFramePresented?()
        }
        loadingProgress = 1
        isPreparing = false
        if wasAwaitingAppBackgroundSurfaceRecovery {
            isCurrentPlaybackSurfaceReadyForDisplay = false
            isBuffering = true
            playbackPhase = .buffering
            return }
        isBuffering = false
        playbackPhase = .playing
        if shouldNotifyFirstFrame, standbyPiPAnchor == nil,
            !engine.canHandOffToSystemPictureInPicture,
            playbackContentMode == .video,
            isPictureInPictureEnabled,
            allowsAutomaticPictureInPictureFromInline
        {
            scheduleDeferredStandbyPictureInPictureAnchorArming()
        } else if standbyPiPArmTask == nil {
            syncStandbyPictureInPictureAnchorIfNeeded()
        }
    }
    private func installForcedPlaybackTimeGuard(for time: TimeInterval) {
        guard time > forcedPlaybackTimeGuardTolerance else {
            forcedPlaybackTimeGuard = nil
            return }
        forcedPlaybackTimeGuard = ForcedPlaybackTimeGuard(
            targetTime: time, expiresAt: CACurrentMediaTime() + forcedPlaybackTimeGuardDuration)
    }
    private func shouldIgnoreStalePlaybackTimeAfterForcedSeek(_ time: TimeInterval) -> Bool {
        guard let guardState = forcedPlaybackTimeGuard else { return false }
        guard CACurrentMediaTime() <= guardState.expiresAt else {
            forcedPlaybackTimeGuard = nil
            return false
        }
        let lowerBound = forcedPlaybackGuardLowerBound(for: guardState.targetTime)
        let upperBound = forcedPlaybackGuardUpperBound(for: guardState.targetTime)
        if isForcedPlaybackTimeSettled(time, for: guardState.targetTime) {
            forcedPlaybackTimeGuard = nil
            return false
        }
        guard currentTime >= lowerBound, currentTime <= upperBound else { return false }
        guard time < lowerBound || time > upperBound else { return false }
        PlayerMetricsLog.logger.info(
            "ignoredStalePlaybackTimeAfterSeek id=\(self.metricsID, privacy: .public) target=\(guardState.targetTime, format: .fixed(precision: 2), privacy: .public) current=\(self.currentTime, format: .fixed(precision: 2), privacy: .public) candidate=\(time, format: .fixed(precision: 2), privacy: .public)"
        )
        return true
    }
    private func clearForcedPlaybackTimeGuardIfSatisfied(by time: TimeInterval) {
        guard let guardState = forcedPlaybackTimeGuard else { return }
        if isForcedPlaybackTimeSettled(time, for: guardState.targetTime) || CACurrentMediaTime() > guardState.expiresAt
        { forcedPlaybackTimeGuard = nil }
    }
    private func isForcedPlaybackTimeSettled(_ time: TimeInterval, for targetTime: TimeInterval) -> Bool {
        let lowerBound = forcedPlaybackGuardLowerBound(for: targetTime)
        let upperBound = forcedPlaybackGuardUpperBound(for: targetTime)
        if let displayDuration, targetTime >= max(displayDuration - 0.35, 0) {
            return time >= lowerBound && time <= upperBound
        }
        return time >= targetTime + forcedPlaybackTimeSettleAdvance && time <= upperBound
    }
    private func forcedPlaybackGuardLowerBound(for targetTime: TimeInterval) -> TimeInterval {
        max(targetTime - forcedPlaybackTimeRollbackTolerance, 0)
    }
    private func forcedPlaybackGuardUpperBound(for targetTime: TimeInterval) -> TimeInterval {
        targetTime + forcedPlaybackTimeForwardJumpTolerance
    }
    private func shouldIgnoreStartupPlaybackTimeOutlier(_ time: TimeInterval) -> Bool {
        guard resumeTime < 10, !didApplyResumeTime, currentTime < 2, time - currentTime > 8,
            PlayerMetricsLog.elapsedMilliseconds(since: metricsStartTime) < 15_000,
            ignoredStartupPlaybackTimeOutliers < 24 else { return false }
        ignoredStartupPlaybackTimeOutliers += 1
        PlayerMetricsLog.logger.info(
            "ignoredStartupPlaybackTimeOutlier id=\(self.metricsID, privacy: .public) current=\(self.currentTime, format: .fixed(precision: 2), privacy: .public) candidate=\(time, format: .fixed(precision: 2), privacy: .public)"
        )
        return true
    }
    private func updateDuration(_ newDuration: TimeInterval) {
        guard newDuration > 0 else { return }
        if let duration, abs(duration - newDuration) < 0.5 { return }
        duration = newDuration
        playbackClock.update(time: currentTime, duration: displayDuration, force: true)
        syncRemotePlaybackControls()
    }
    private func recordPlaybackFailure(message: String, reason: HLSBridgeFailureReason?) {
        errorMessage = message
        lastFailureReason = reason
    }
    private func syncRemotePlaybackControls(forceNowPlayingTimeUpdate: Bool = false) {
        guard shouldPublishNowPlayingMetadata else {
            hasPublishedNowPlayingInCurrentBackgroundSession = false
            PlayerRemoteControlSession.shared.clearIfCurrent(self)
            return
        }
        hasPublishedNowPlayingInCurrentBackgroundSession = true
        PlayerRemoteControlSession.shared.activate(for: self, forceNowPlayingTimeUpdate: forceNowPlayingTimeUpdate)
    }
    private func handleEnginePlaybackState(_ state: PlayerEnginePlaybackState) {
        guard !isTerminated else { return }
        if isStandbyPrewarm, didFailStandbyPrewarm { return }
        if failedAttemptFenceActive { return }
        let wasPlaybackEnded = playbackPhase == .ended
        syncEngineDiagnostics()
        switch state {
        case .idle: cancelDeferredBufferingIndicator()
            cancelStartupStallTimers()
            isBuffering = false
            playbackPhase = .idle
        case .preparing: cancelDeferredBufferingIndicator()
            errorMessage = nil
            lastFailureReason = nil
            isPreparing = true
            isBuffering = false
            if !hasPresentedPlayback {
                isPlaybackSurfaceReady = false
                isCurrentPlaybackSurfaceReadyForDisplay = false
            }
            loadingProgress = max(loadingProgress, 0.18)
            playbackPhase = .preparing
        case .ready: cancelDeferredBufferingIndicator()
            isPreparing = false
            isBuffering = false
            loadingProgress = max(loadingProgress, 0.86)
            errorMessage = nil
            lastFailureReason = nil
            playbackPhase = hasPresentedPlayback ? .ready : .waitingForFirstFrame
            if wantsAutoplay { schedulePlaybackRecoveryWatchdog(reason: .firstFrame) }
        case .buffering: guard !isSurfaceMigrating else {
                isPreparing = false
                isBuffering = false
                isPlaying = true
                playbackPhase = .playing
                return }
            isPreparing = false
            loadingProgress = max(loadingProgress, isUserSeeking && hasPresentedPlayback ? 0.22 : 0.72)
            if hasPresentedPlayback {
                if isBuffering {
                    playbackPhase = .buffering
                    schedulePlaybackRecoveryWatchdog(reason: .stall)
                } else {
                    playbackPhase = .playing
                    scheduleDeferredBufferingIndicator()
                }
            } else {
                if !isBuffering {
                    startupBufferCount += 1
                    lastBufferingElapsedMilliseconds = elapsedMilliseconds()
                    PlayerMetricsLog.record(
                        .buffering, metricsID: metricsID, title: title,
                        message: "\(elapsedMessage()) phase=startupBuffer count=\(startupBufferCount)")
                }
                isBuffering = true
                playbackPhase = .waitingForFirstFrame
                if wantsAutoplay {
                    scheduleStartupStallTimerIfNeeded()
                    schedulePlaybackRecoveryWatchdog(reason: .firstFrame)
                }
            }
        case .playing: recordManualResumeTransportPlaying(at: CACurrentMediaTime())
            if isUserSeeking {
                if wantsAutoplay {
                    guard clearUserSeekOverlayAfterPlaybackStartsIfNeeded(
                            snapshot: engine.snapshot(durationHint: durationHint)) else {
                        isPlaying = false
                        isPreparing = false
                        isBuffering = true
                        playbackPhase = .seeking
                        loadingProgress = max(loadingProgress, 0.22)
                        rescheduleTimeObserverIfNeeded(force: true)
                        return }
                } else {
                    wantsAutoplay = false
                    isPlaying = false
                    isPreparing = false
                    isBuffering = true
                    playbackPhase = .seeking
                    loadingProgress = max(loadingProgress, 0.22)
                    engine.pauseForUserScrub()
                    engine.setTemporaryAudioSuppressed(true)
                    rescheduleTimeObserverIfNeeded(force: true)
                    return }
            }
            cancelDeferredBufferingIndicator()
            isPlaying = true
            errorMessage = nil
            lastFailureReason = nil
            isPreparing = false
            if hasPresentedPlayback, !isAwaitingAppBackgroundSurfaceRecovery {
                markPlaybackSurfaceReady()
            } else if hasPresentedPlayback {
                isBuffering = true
                playbackPhase = .buffering
            } else {
                if canBypassStartupFirstFrameAudioSuppression {
                    releaseStartupFirstFrameAudioSuppressionIfNeeded()
                }
                isBuffering = true
                loadingProgress = max(loadingProgress, 0.86)
                playbackPhase = .waitingForFirstFrame
                schedulePlaybackRecoveryWatchdog(reason: .firstFrame)
                if wantsAutoplay, startupStallCount > 0, !didTriggerStartupStallPressure {
                    scheduleStartupStallTimerIfNeeded()
                }
            }
        case .paused: guard !isSurfaceMigrating else {
                isPreparing = false
                isBuffering = false
                isPlaying = wantsAutoplay
                playbackPhase = wantsAutoplay ? .playing : .paused
                return }
            cancelDeferredBufferingIndicator()
            cancelStartupStallTimers(preservesPressureRemaining: true)
            isPlaying = false
            isBuffering = isUserSeeking
            playbackPhase = isUserSeeking ? .seeking : .paused
        case .ended: cancelDeferredBufferingIndicator()
            cancelStartupStallTimers()
            isPreparing = false
            isBuffering = false
            isPlaying = false
            wantsAutoplay = false
            playbackPhase = .ended
        case .failed(let message): cancelDeferredBufferingIndicator()
            cancelStartupStallTimers()
            let intentBeforeFailure = wantsAutoplay || isPlaying || preservesPlaybackIntentDuringUserScrub
            failurePlaybackIntentSnapshot = (
                intent: intentBeforeFailure, engineCallbackGeneration: engineCallbackGeneration)
            defer { failurePlaybackIntentSnapshot = nil }
            isPreparing = false
            isBuffering = false
            isPlaying = false
            wantsAutoplay = false
            let resolvedMessage = message ?? PlayerEngineError.unsupportedMedia.localizedDescription
            if isStandbyPrewarm {
                didFailStandbyPrewarm = true
                isStandbyReady = false
                mediaPreparationGeneration &+= 1
                mediaPreparationTask?.cancel()
                mediaPreparationTask = nil
                recordPlaybackFailure(message: resolvedMessage, reason: engine.lastFailureReason)
                playbackPhase = .failed(errorMessage)
                PlayerMetricsLog.record(.failed, metricsID: metricsID, title: title, message: errorMessage)
                return
            }
            recordPlaybackFailure(message: resolvedMessage, reason: engine.lastFailureReason)
            playbackPhase = .failed(errorMessage)
            PlayerMetricsLog.record(.failed, metricsID: metricsID, title: title, message: errorMessage)
            if !recoverReferencePlaybackFailure(reason:lastFailureReason,preservedIntent:intentBeforeFailure) {
                onPlaybackFailureWithReason?(errorMessage, lastFailureReason)
                onPlaybackFailure?(errorMessage)
            }
        }
        if standbyPiPArmTask != nil {
            switch state {
            case .playing, .buffering, .ready:
                break
            case .idle, .preparing, .paused, .ended, .failed:
                cancelDeferredStandbyPictureInPictureArming()
                if standbyPiPAnchor != nil {
                    syncStandbyPictureInPictureAnchorIfNeeded()
                }
            }
        } else {
            syncStandbyPictureInPictureAnchorIfNeeded()
        }
        syncRemotePlaybackControls()
        rescheduleTimeObserverIfNeeded()
        if case .ended = state, !wasPlaybackEnded {
            Task { @MainActor [weak self] in
                guard let self, !self.isTerminated, self.playbackPhase == .ended else { return }
                self.onPlaybackEnded?()
            }
        }
    }
    private func notifyBufferingPressureIfNeeded(reason: String = "rebuffer") {
        guard PlaybackBufferingAccountingPolicy.shouldTriggerPressure(
            count: bufferingCount, reason: reason, isAppInBackground: isAppInBackgroundForNowPlaying),
            bufferingCount != lastBufferingPressureNotificationCount
        else { return }
        lastBufferingPressureNotificationCount = bufferingCount
        lastBufferingPressureReason = reason
        onBufferingPressure?(bufferingCount)
    }
    private func handleEnginePlaybackIntentChange(_ wantsPlayback: Bool) {
        guard !isTerminated, !failedAttemptFenceActive else { return }
        let terminalCommittedSeekStop = !wantsPlayback && committedSeekRevealAudioPermit != nil
        // Ignore the intentional scrub pause, but respect a real terminal
        // stop after the current committed seek has resumed transport.
        if isUserSeeking, !terminalCommittedSeekStop { return }
        if terminalCommittedSeekStop { cancelScrubSeekTasks(resetUserSeeking: true) }
        if !wantsPlayback, isSurfaceMigrating, !terminalCommittedSeekStop {
            wantsAutoplay = true
            if engine.hasMedia { engine.play() }
            return }
        wantsAutoplay = wantsPlayback
        if wantsPlayback {
            retainedPausedNativeForBackground = nil
            if isPlaybackStoppedForAppBackground {
                let resumeTime = max(
                    appBackgroundPlaybackRestoreTime ?? engine.snapshot(durationHint: durationHint).currentTime
                        ?? currentTime,
                    0)
                isPlaybackStoppedForAppBackground = false
                didPrepareStoppedAppBackgroundPlayback = false
                appBackgroundPlaybackRestoreTime = nil
                shouldResumePlaybackAfterAppBackground = false
                cancelAppBackgroundResumeRecovery()
                if isAwaitingAppBackgroundSurfaceRecovery {
                    scheduleStoppedAppBackgroundResumeRecovery(from: resumeTime)
                }
            }
        } else {
            cancelDeferredBufferingIndicator()
            cancelSeekRecoveryTracking()
            isPlaying = false
            isBuffering = false
            if playbackPhase != .idle, playbackPhase != .ended { playbackPhase = .paused }
            invalidatePictureInPicturePlaybackState()
            syncRemotePlaybackControls()
        }
        if !wantsPlayback {
            cancelDeferredStandbyPictureInPictureArming()
            if standbyPiPAnchor != nil {
                syncStandbyPictureInPictureAnchorIfNeeded()
            }
        } else if standbyPiPArmTask == nil {
            syncStandbyPictureInPictureAnchorIfNeeded()
        }
    }
    @discardableResult private func clearUserSeekOverlayAfterPlaybackStartsIfNeeded(snapshot: PlayerPlaybackSnapshot)
        -> Bool {
        guard isUserSeeking, wantsAutoplay, snapshot.isPlaying, !shouldResumePlaybackAfterUserScrub else {
            cancelUserSeekRevealDeadline(reason: "playbackGate")
            #if DEBUG
                if isUserSeeking {
                    debugSeekRevealFields = [
                        "wantsAutoplay": String(wantsAutoplay), "snapshotPlayingFromRate": String(snapshot.isPlaying),
                        "resumeAfterScrubPending": String(shouldResumePlaybackAfterUserScrub), ]
                    debugRecordSeekRevealDecision("blocked", reason: "playbackGate")
                }
            #endif
            return !isUserSeeking
        }
        if pendingUserSeekRevealTargetTime != nil {
            guard hasSettledPendingUserSeekReveal(snapshot: snapshot) else { return false }
        } else if let pending = pendingSeekRecoveryMetric {
            guard isSeekRecoveryFrameReadyForReveal(pending: pending, snapshot: snapshot) else { return false }
        }
        if let pending = pendingSeekRecoveryMetric {
            finishSeekRecoveryMetric(pending, recovered: true,
                currentTime: snapshot.renderedVideoTime ?? snapshot.currentTime ?? pending.targetTime ?? currentTime,
                source: "seekReveal")
        }
        #if DEBUG
            engine.debugRecoveryEvent("uiRevealTiming", fields: debugSeekRevealTiming.fields)
            engine.debugRecoveryEvent("uiReveal",
                fields: ["reason": "overlayRemoved", "observation": "seekStateClearedNotDisplayPresentation"])
        #endif
        isUserSeeking = false
        isBuffering = false
        shouldResumePlaybackAfterUserScrub = false
        clearPendingUserSeekRevealTarget()
        playbackRecoveryWatchdogTask?.cancel()
        playbackRecoveryWatchdogTask = nil
        return true
    }
    func finishUserSeekVisualReveal() {
        guard !isTerminated, !isUserSeeking else { return }
        if let permit = committedSeekRevealAudioPermit,
           permit.engineGeneration == engineCallbackGeneration,
           currentScrubExternalAudioEpoch != permit.externalAudioEpoch {
            pause(source: "seekRevealExternalEpochMismatch")
            return
        }
        engine.setTemporaryAudioSuppressed(false)
        committedSeekRevealAudioPermit = nil
        scrubExternalAudioEpoch = nil
    }
    private func markUserSeekIntent() {
        invalidateReferenceHistoryResume()
        pendingPausedSeekRecoveryMetric = nil
        manualResumeRecoveryTiming = nil
        lastUserSeekAt = Date()
        explicitSeekGeneration &+= 1
        cancelReferenceNativeRecovery(preservingDeferredReconnect:true)
        lastExplicitSeekTarget = nil
        onExplicitRecoverySeek?()
        cancelStartupResumeCorrectionAfterUserSeek()
    }
    private func startPausedSeekRecoveryForPlaybackIfNeeded() {
        guard engine.hasMedia, let paused = pendingPausedSeekRecoveryMetric else { return }
        pendingPausedSeekRecoveryMetric = nil
        // Paused time is not stalled playback. Start a full recovery budget only
        // when playback is actually requested, retaining the target/frame guards.
        beginSeekRecoveryTracking(reason: "\(paused.reason)-paused-resume", targetTime: paused.targetTime,
            targetProgress: paused.targetProgress, startedAt: CACurrentMediaTime(), engineElapsedMilliseconds: nil,
            baselineContext: paused.baselineContext)
    }
    private func beginSeekRecoveryTracking(
        reason: String, targetTime: TimeInterval?, targetProgress: Double?, startedAt: CFTimeInterval,
        engineElapsedMilliseconds: Double?, baselineContext: String? = nil) {
        guard wantsAutoplay || isPlaying || isUserSeeking else { return }
        seekRecoveryWatchdogTask?.cancel()
        let metric = PendingSeekRecoveryMetric(
            reason: reason, targetTime: targetTime, targetProgress: targetProgress, startedAt: startedAt,
            engineElapsedMilliseconds: engineElapsedMilliseconds, baselineContext: baselineContext)
        pendingSeekRecoveryMetric = metric
        lastSeekBufferReadyMetricID = nil
        let baselineSurfaceGeneration = surfaceAttachmentGeneration
        seekRecoveryWatchdogTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: self.seekRecoveryWatchdogDelayNanoseconds)
            guard !Task.isCancelled, !self.isTerminated, let pending = self.pendingSeekRecoveryMetric,
                pending.id == metric.id, self.hasCurrentSurface(generation: baselineSurfaceGeneration) else { return }
            let snapshot = self.engine.snapshot(durationHint: self.durationHint)
            if let snapshotTime = snapshot.currentTime, snapshot.isPlaying,
                self.hasVerifiedSeekRecoveryForPlayback(pending: pending, snapshot: snapshot, currentTime: snapshotTime)
            {
                self.finishSeekRecoveryMetric(
                    pending, recovered: true, currentTime: snapshot.renderedVideoTime ?? snapshotTime,
                    source: "watchdog")
                return }
            if self.retryStalledSeekIfNeeded(
                pending: pending, snapshot: snapshot, baselineSurfaceGeneration: baselineSurfaceGeneration)
            { return }
            if self.rebuildStalledSeekIfNeeded(
                pending: pending, snapshot: snapshot, baselineSurfaceGeneration: baselineSurfaceGeneration)
            { return }
            self.finishSeekRecoveryMetric(
                pending, recovered: false, currentTime: snapshot.currentTime ?? self.currentTime, source: "watchdog")
        }
    }
    private func recordSeekTransition(
        reason: String, targetTime: TimeInterval?, targetProgress: Double?, totalElapsedMilliseconds: Double,
        engineElapsedMilliseconds: Double?, baselineContext: String? = nil) {
        PlayerMetricsLog.record(.seek, metricsID: metricsID, title: title,
            message: seekTransitionMessage(reason: reason, targetTime: targetTime, targetProgress: targetProgress,
                totalElapsedMilliseconds: totalElapsedMilliseconds,
                engineElapsedMilliseconds: engineElapsedMilliseconds, baselineContext: baselineContext))
    }
    private func recordSeekRecoveryIfNeeded(currentTime: TimeInterval, source: String) {
        guard let pending = pendingSeekRecoveryMetric else { return }
        let snapshot = engine.snapshot(durationHint: durationHint)
        guard hasVerifiedSeekRecoveryForPlayback(pending: pending, snapshot: snapshot, currentTime: currentTime) else {
            return }
        finishSeekRecoveryMetric(
            pending, recovered: true, currentTime: snapshot.renderedVideoTime ?? currentTime, source: source)
    }
    private func hasVerifiedSeekRecoveryForPlayback(
        pending: PendingSeekRecoveryMetric, snapshot: PlayerPlaybackSnapshot, currentTime: TimeInterval) -> Bool {
        guard isSeekRecoveryMatch(currentTime: currentTime, pending: pending) else { return false }
        if hasStableSeekRecoveryFrameForReveal(pending: pending, snapshot: snapshot) { return true }
        guard usesNativePlaybackSurfaceController, snapshot.isPlaying else { return false }
        guard let targetTime = pending.targetTime else { return true }
        if currentTime > targetTime + 0.15 { return true }
        if let resolvedDuration = snapshot.duration ?? duration ?? durationHint,
            targetTime >= max(resolvedDuration - 0.35, 0), currentTime >= max(targetTime - 0.08, 0)
        { return true }
        return false
    }
    private func finishSeekRecoveryMetric(
        _ pending: PendingSeekRecoveryMetric, recovered: Bool, currentTime: TimeInterval, source: String) {
        guard pendingSeekRecoveryMetric?.id == pending.id else { return }
        seekRecoveryWatchdogTask?.cancel()
        seekRecoveryWatchdogTask = nil
        pendingSeekRecoveryMetric = nil
        lastSeekBufferReadyMetricID = nil
        PlayerMetricsLog.record(.seekRecovery, metricsID: metricsID, title: title, message: seekRecoveryMessage(
                reason: pending.reason, targetTime: pending.targetTime, targetProgress: pending.targetProgress,
                elapsedMilliseconds: PlayerMetricsLog.elapsedMilliseconds(since: pending.startedAt),
                engineElapsedMilliseconds: pending.engineElapsedMilliseconds, currentTime: currentTime,
                recovered: recovered, source: source, baselineContext: pending.baselineContext))
    }
    private func retryStalledSeekIfNeeded(
        pending: PendingSeekRecoveryMetric, snapshot: PlayerPlaybackSnapshot, baselineSurfaceGeneration: Int) -> Bool {
        guard !pending.reason.contains("-recovery"), wantsAutoplay, errorMessage == nil, engine.hasMedia,
            hasCurrentSurface(generation: baselineSurfaceGeneration),
            canActivatePlayback(generation: baselineSurfaceGeneration) else { return false }
        let recoveryStart = CACurrentMediaTime()
        let resolvedTargetTime = pending.targetTime ?? snapshot.currentTime ?? (currentTime > 0 ? currentTime : nil)
        playbackPhase = .recovering
        isPreparing = false
        isBuffering = true
        loadingProgress = max(loadingProgress, 0.28)
        if expectsForegroundLocalVideoDisplay {
            engine.recoverSurface()
            refreshSurfaceLayout()
        }
        var appliedTargetTime = resolvedTargetTime
        if let resolvedTargetTime, let seekTime = engine.seek(toTime: resolvedTargetTime) {
            appliedTargetTime = seekTime
            _ = updatePlaybackTime(seekTime, force: true, countsAsNaturalPlayback: false, isExplicitSeek: true)
        }
        engine.play()
        engine.setPlaybackRate(playbackRate.rawValue)
        schedulePlaybackRecoveryWatchdog(reason: .stall)
        let recoveryReason = "\(pending.reason)-recovery"
        let recoveryElapsedMilliseconds = PlayerMetricsLog.elapsedMilliseconds(since: recoveryStart)
        recordSeekTransition(
            reason: recoveryReason, targetTime: appliedTargetTime, targetProgress: pending.targetProgress,
            totalElapsedMilliseconds: PlayerMetricsLog.elapsedMilliseconds(since: pending.startedAt),
            engineElapsedMilliseconds: recoveryElapsedMilliseconds, baselineContext: pending.baselineContext)
        beginSeekRecoveryTracking(
            reason: recoveryReason, targetTime: appliedTargetTime, targetProgress: pending.targetProgress,
            startedAt: recoveryStart, engineElapsedMilliseconds: recoveryElapsedMilliseconds,
            baselineContext: pending.baselineContext)
        return true
    }
    private func rebuildStalledSeekIfNeeded(
        pending: PendingSeekRecoveryMetric, snapshot: PlayerPlaybackSnapshot, baselineSurfaceGeneration: Int) -> Bool {
        guard pending.reason.contains("-recovery"), !pending.reason.contains("-rebuild"), wantsAutoplay,
            errorMessage == nil, mediaPreparationTask == nil, hasCurrentSurface(generation: baselineSurfaceGeneration),
            canActivatePlayback(generation: baselineSurfaceGeneration), ActivePlaybackCoordinator.shared.isActive(self)
        else { return false }
        let rebuildStart = CACurrentMediaTime()
        let resolvedTargetTime = pending.targetTime ?? snapshot.currentTime ?? (currentTime > 0 ? currentTime : nil)
        let preparationSource = seekRecoveryPreparationSource(targetTime: resolvedTargetTime)
        playbackPhase = .recovering
        isPreparing = true
        isBuffering = true
        loadingProgress = max(loadingProgress, 0.18)
        pendingEngineFirstFrameTime = nil
        if let resolvedTargetTime {
            _ = updatePlaybackTime(resolvedTargetTime, force: true, countsAsNaturalPlayback: false, isExplicitSeek: true)
        }
        PlayerMetricsLog.record(.playbackRecovery, metricsID: metricsID, title: title, message:
                "stage=mediaRebuild status=started reason=\(pending.reason) target=\(String(format: "%.2fs", resolvedTargetTime ?? currentTime))"
        )
        mediaPreparationGeneration &+= 1
        let preparationGeneration = mediaPreparationGeneration
        startStartupMediaWarmup(for: preparationSource)
        mediaPreparationTask = Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            do {
                try await self.preparePlatformMedia(source: preparationSource, using: self.engine, generation: preparationGeneration)
                guard !Task.isCancelled, !self.isTerminated, preparationGeneration == self.mediaPreparationGeneration,
                    self.hasCurrentSurface(generation: baselineSurfaceGeneration),
                    ActivePlaybackCoordinator.shared.isActive(self) else {
                    self.clearMediaPreparationTaskIfCurrent(preparationGeneration)
                    return }
                self.clearMediaPreparationTaskIfCurrent(preparationGeneration)
                var appliedTargetTime = resolvedTargetTime
                if let resolvedTargetTime, let seekTime = self.engine.seek(toTime: resolvedTargetTime) {
                    appliedTargetTime = seekTime
                    self.updatePlaybackTime(
                        seekTime, force: true, countsAsNaturalPlayback: false, isExplicitSeek: true)
                }
                let rebuildReason = "\(pending.reason)-rebuild"
                let rebuildElapsedMilliseconds = PlayerMetricsLog.elapsedMilliseconds(since: rebuildStart)
                self.recordSeekTransition(
                    reason: rebuildReason, targetTime: appliedTargetTime, targetProgress: pending.targetProgress,
                    totalElapsedMilliseconds: PlayerMetricsLog.elapsedMilliseconds(since: pending.startedAt),
                    engineElapsedMilliseconds: rebuildElapsedMilliseconds, baselineContext: pending.baselineContext)
                self.beginSeekRecoveryTracking(
                    reason: rebuildReason, targetTime: appliedTargetTime, targetProgress: pending.targetProgress,
                    startedAt: rebuildStart, engineElapsedMilliseconds: rebuildElapsedMilliseconds,
                    baselineContext: pending.baselineContext)
                if self.wantsAutoplay {
                    self.startPreparedPlayback()
                } else {
                    self.isPreparing = false
                    self.refreshPlaybackState()
                }
            } catch {
                if error is ReferencePlatformPreparationRetired {
                    self.clearMediaPreparationTaskIfCurrent(preparationGeneration)
                    return
                }
                guard !Task.isCancelled, !self.isTerminated, preparationGeneration == self.mediaPreparationGeneration,
                    self.hasCurrentSurface(generation: baselineSurfaceGeneration),
                    ActivePlaybackCoordinator.shared.isActive(self) else {
                    self.clearMediaPreparationTaskIfCurrent(preparationGeneration)
                    return }
                self.clearMediaPreparationTaskIfCurrent(preparationGeneration)
                self.finishSeekRecoveryMetric(pending, recovered: false,
                    currentTime: resolvedTargetTime ?? snapshot.currentTime ?? self.currentTime, source: "rebuild")
                self.recordPlaybackFailure(message: error.localizedDescription, reason: self.engine.lastFailureReason)
                self.isPreparing = false
                self.onPlaybackFailureWithReason?(self.errorMessage, self.lastFailureReason)
                self.onPlaybackFailure?(self.errorMessage)
            }
        }
        return true
    }
    private func formatSeekMetricMessage(
        header: [String], targetTime: TimeInterval?, targetProgress: Double?, currentTime: TimeInterval? = nil,
        totalMilliseconds: Double, engineMilliseconds: Double?, source: String? = nil, baselineContext: String? = nil
    ) -> String {
        var parts = header
        if let targetProgress { parts.append("progress=\(String(format: "%.3f", targetProgress))") }
        if let targetTime { parts.append("target=\(String(format: "%.2fs", targetTime))") }
        if let currentTime { parts.append("current=\(String(format: "%.2fs", currentTime))") }
        parts.append("total=\(String(format: "%.0fms", totalMilliseconds))")
        if let engineMilliseconds { parts.append("engine=\(String(format: "%.0fms", engineMilliseconds))") }
        if let source { parts.append("source=\(source)") }
        if let baselineContext { parts.append(baselineContext) }
        return parts.joined(separator: " ")
    }
    private func seekTransitionMessage(
        reason: String, targetTime: TimeInterval?, targetProgress: Double?, totalElapsedMilliseconds: Double,
        engineElapsedMilliseconds: Double?, baselineContext: String? = nil) -> String {
        formatSeekMetricMessage(header: [reason], targetTime: targetTime, targetProgress: targetProgress,
            totalMilliseconds: totalElapsedMilliseconds, engineMilliseconds: engineElapsedMilliseconds,
            baselineContext: baselineContext)
    }
    private func seekRecoveryMessage(
        reason: String, targetTime: TimeInterval?, targetProgress: Double?, elapsedMilliseconds: Double,
        engineElapsedMilliseconds: Double?, currentTime: TimeInterval, recovered: Bool, source: String,
        baselineContext: String? = nil) -> String {
        formatSeekMetricMessage(
            header: [reason, "recovered=\(recovered)"], targetTime: targetTime, targetProgress: targetProgress,
            currentTime: currentTime, totalMilliseconds: elapsedMilliseconds,
            engineMilliseconds: engineElapsedMilliseconds, source: source, baselineContext: baselineContext)
    }
    private func isSeekRecoveryMatch(currentTime: TimeInterval, pending: PendingSeekRecoveryMetric) -> Bool {
        guard let targetTime = pending.targetTime else { return currentTime > max(self.currentTime, 0) + 0.2 }
        let toleranceBefore = max(0.9, min(targetTime * 0.03, 2.0))
        let toleranceAfter = max(4.5, min(targetTime * 0.12, 12.0))
        return currentTime >= max(targetTime - toleranceBefore, 0) && currentTime <= targetTime + toleranceAfter
    }
    private func cancelSeekRecoveryTracking() {
        pendingPausedSeekRecoveryMetric = nil
        seekRecoveryWatchdogTask?.cancel()
        seekRecoveryWatchdogTask = nil
        pendingSeekRecoveryMetric = nil
        lastSeekBufferReadyMetricID = nil
        clearPendingUserSeekRevealTarget()
    }
    private func setPendingUserSeekRevealTarget(_ targetTime: TimeInterval) {
        cancelUserSeekRevealDeadline(reason: "targetChanged")
        guard targetTime.isFinite, targetTime >= 0 else {
            clearPendingUserSeekRevealTarget()
            return }
        #if DEBUG
            debugSeekRevealState = RecoveryRevealDiagnosticState()
            debugSeekRevealFields = [:]
            debugSeekRevealTiming = RecoveryRevealTiming()
        #endif
        pendingUserSeekRevealTargetTime = targetTime
        pendingUserSeekRevealSettling.reset()
        pendingUserSeekRevealStartedAt = CACurrentMediaTime()
    }
    #if DEBUG
        private func debugRecordSeekRevealDecision(_ decision: String, reason: String) {
            if let fields = debugSeekRevealState.transition(
                decision: decision, reason: reason, at: CACurrentMediaTime(), fields: debugSeekRevealFields)
            { engine.debugRecoveryEvent("uiRevealDecision", fields: fields) }
        }
    #endif
    private func clearPendingUserSeekRevealTarget() {
        cancelUserSeekRevealDeadline(reason: "targetCleared")
        pendingUserSeekRevealTargetTime = nil
        pendingUserSeekRevealSettling.reset()
        pendingUserSeekRevealStartedAt = nil
    }
    private func cancelUserSeekRevealDeadline(reason: String) {
        #if DEBUG
            if pendingUserSeekRevealDeadline != nil {
                engine.debugRecoveryEvent("uiRevealDeadlineCancelled", fields: ["reason": reason])
            }
        #endif
        userSeekRevealDeadlineTask?.cancel()
        userSeekRevealDeadlineTask = nil
        pendingUserSeekRevealDeadline = nil
    }
    private func scheduleUserSeekRevealDeadlineIfNeeded() {
        guard isUserSeeking, wantsAutoplay, !shouldResumePlaybackAfterUserScrub,
            let target = pendingUserSeekRevealTargetTime, let readySince = pendingUserSeekRevealSettling.readySince,
            let deadline = UserSeekRevealDeadline(
                targetTime: target, readySince: readySince, settleDelay: userSeekRevealSettleDelay,
                seekGeneration: scrubSeekGeneration, surfaceGeneration: surfaceAttachmentGeneration),
            deadline.remainingDelay(at: CACurrentMediaTime()) != nil else {
            cancelUserSeekRevealDeadline(reason: "windowUnavailableOrElapsed")
            return }
        guard deadline != pendingUserSeekRevealDeadline else { return }
        cancelUserSeekRevealDeadline(reason: "windowChanged")
        pendingUserSeekRevealDeadline = deadline
        let callbackGeneration = engineCallbackGeneration
        #if DEBUG
            engine.debugRecoveryEvent("uiRevealDeadlineScheduled", fields: ["deadlineAt": String(deadline.deadline)])
        #endif
        userSeekRevealDeadlineTask = Task { @MainActor [weak self] in
            // Recalculate when the task starts so queueing does not extend the window.
            if let delay = deadline.remainingDelay(at: CACurrentMediaTime()) {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
            guard !Task.isCancelled, let self, self.pendingUserSeekRevealDeadline == deadline else { return }
            self.userSeekRevealDeadlineTask = nil
            self.pendingUserSeekRevealDeadline = nil
            guard !self.isTerminated, self.isUserSeeking, self.wantsAutoplay, !self.shouldResumePlaybackAfterUserScrub,
                self.engineCallbackGeneration == callbackGeneration,
                self.hasCurrentSurface(generation: deadline.surfaceGeneration), deadline.matches(
                    targetTime: self.pendingUserSeekRevealTargetTime,
                    readySince: self.pendingUserSeekRevealSettling.readySince, seekGeneration: self.scrubSeekGeneration,
                    surfaceGeneration: self.surfaceAttachmentGeneration) else { return }
            #if DEBUG
                self.engine.debugRecoveryEvent(
                    "uiRevealDeadlineCheck", fields: ["deadlineAt": String(deadline.deadline)])
            #endif
            // Take a fresh snapshot through the existing path. Reaching the deadline
            // is only a reason to check; it never authorizes reveal by itself.
            self.refreshPlaybackState()
        }
    }
    private func userSeekRevealMetric(targetTime: TimeInterval) -> PendingSeekRecoveryMetric {
        PendingSeekRecoveryMetric(
            reason: "user-seek-reveal", targetTime: targetTime, targetProgress: nil, startedAt: CACurrentMediaTime(),
            engineElapsedMilliseconds: nil)
    }
    private func hasSettledPendingUserSeekReveal(snapshot: PlayerPlaybackSnapshot) -> Bool {
        guard let targetTime = pendingUserSeekRevealTargetTime else { return true }
        let now = CACurrentMediaTime()
        #if DEBUG
            var diagnosticSettled = false
            defer {
                debugSeekRevealTiming.recordEvaluation(startedAt: now, completedAt: CACurrentMediaTime(),
                    readySince: pendingUserSeekRevealSettling.readySince, settleDelay: userSeekRevealSettleDelay,
                    settled: diagnosticSettled)
            }
            debugSeekRevealFields = [
                "targetTime": String(targetTime), "currentTime": snapshot.currentTime.map { String($0) } ?? "-",
                "renderedVideoTime": snapshot.renderedVideoTime.map { String($0) } ?? "-",
                "requiresRenderedVideoTime": String(snapshot.requiresRenderedVideoTimeForRecovery),
                "snapshotPlayingFromRate": String(snapshot.isPlaying),
                "revealElapsedMs": pendingUserSeekRevealStartedAt.map { String((now - $0) * 1_000) } ?? "-",
                "readySince": pendingUserSeekRevealSettling.readySince.map { String($0) } ?? "-",
                "settleMs": String(userSeekRevealSettleDelay * 1_000), ]
        #endif
        if let startedAt = pendingUserSeekRevealStartedAt, now - startedAt >= userSeekRevealMaximumWait {
            #if DEBUG
                debugRecordSeekRevealDecision("timeoutFallback", reason: "maximumWait")
            #endif
            return true
        }
        let pending = userSeekRevealMetric(targetTime: targetTime)
        let targetFrameReady = isSeekRecoveryFrameReadyForReveal(pending: pending, snapshot: snapshot)
        let previousReadySince = pendingUserSeekRevealSettling.readySince
        let isNearEnd = (snapshot.duration ?? duration ?? durationHint).map { targetTime >= max($0 - 0.35, 0) } ?? false
        let requiresAdvancingVideo =
            playbackContentMode == .video && snapshot.requiresRenderedVideoTimeForRecovery && !isNearEnd
        let continuingVerifiedProgression = !targetFrameReady && requiresAdvancingVideo
            && pendingUserSeekRevealSettling.canContinueAdvancingFrame(
                renderedVideoTime: snapshot.renderedVideoTime, currentTime: snapshot.currentTime,
                isPlaying: snapshot.isPlaying, playbackRate: playbackRate.rawValue, at: now)
        let frameReady = targetFrameReady || continuingVerifiedProgression
        let missingSampleCanContinue = !frameReady
            && UserSeekRevealSettling.canContinueMissingSample(renderedVideoTime: snapshot.renderedVideoTime,
                requiresRenderedVideoTime: snapshot.requiresRenderedVideoTimeForRecovery, isPlaying: snapshot.isPlaying,
                currentTime: snapshot.currentTime, playbackTimeNearTarget: snapshot.currentTime.map {
                    isSeekRevealTimeNearTarget($0, targetTime: targetTime, snapshot: snapshot)
                } == true)
        let settled = pendingUserSeekRevealSettling.observe(
            frameReady: frameReady, renderedVideoTime: snapshot.renderedVideoTime,
            missingSampleCanContinue: missingSampleCanContinue, requiresAdvancingVideo: requiresAdvancingVideo, at: now,
            settleDelay: userSeekRevealSettleDelay)
        if settled {
            cancelUserSeekRevealDeadline(reason: "windowSettled")
        } else { scheduleUserSeekRevealDeadlineIfNeeded() }
        #if DEBUG
            diagnosticSettled = settled
            debugSeekRevealFields["hasAdvancingRenderedFrames"] = String(
                pendingUserSeekRevealSettling.hasAdvancingRenderedFrames)
            debugSeekRevealFields["continuedVerifiedProgression"] = String(continuingVerifiedProgression)
            if let readySince = pendingUserSeekRevealSettling.readySince {
                debugSeekRevealFields.removeValue(forKey: "blockingReason")
                debugSeekRevealFields["stableElapsedMs"] = String((now - readySince) * 1_000)
                debugSeekRevealFields["preservedMissingSample"] = String(!frameReady)
                debugRecordSeekRevealDecision(
                    settled ? "ready" : previousReadySince == nil ? "settleStarted" : "settling",
                    reason: continuingVerifiedProgression
                        ? "verifiedForwardProgression" : frameReady ? "frameEligible" : "verifiedFrameSampleGap")
            } else {
                debugSeekRevealFields["settleWasReset"] = String(previousReadySince != nil)
                debugRecordSeekRevealDecision("blocked",
                    reason: requiresAdvancingVideo && !pendingUserSeekRevealSettling.hasAdvancingRenderedFrames
                        && (frameReady || missingSampleCanContinue) ? "awaitingAdvancingTargetFrame"
                        : debugSeekRevealFields["blockingReason"] ?? "frameReadinessRejected")
            }
        #endif
        return settled
    }
    @discardableResult private func advanceStartupResumeRetryGeneration() -> Int {
        startupResumeRetryGeneration &+= 1
        return startupResumeRetryGeneration
    }
    private func cancelStartupResumeRetryTask() {
        startupResumeRetryTask?.cancel()
        startupResumeRetryTask = nil
        advanceStartupResumeRetryGeneration()
    }
    private func clearStartupResumeRetryTaskIfCurrent(_ generation: Int) {
        guard startupResumeRetryGeneration == generation else { return }
        startupResumeRetryTask = nil
    }
    @discardableResult private func advancePictureInPictureStartRetryGeneration() -> Int {
        pictureInPictureStartRetryGeneration &+= 1
        return pictureInPictureStartRetryGeneration
    }
    private func cancelPictureInPictureStartRetryTask() {
        pictureInPictureStartRetryTask?.cancel()
        pictureInPictureStartRetryTask = nil
        cancelMiniPlayerPictureInPictureStartTracking()
        advancePictureInPictureStartRetryGeneration()
    }
    private func cancelMiniPlayerPictureInPictureStartTracking() {
        pictureInPicturePossibleObservation?.invalidate()
        pictureInPicturePossibleObservation = nil
        pictureInPictureMiniPlayerStartTimeoutTask?.cancel()
        pictureInPictureMiniPlayerStartTimeoutTask = nil
        pictureInPictureMiniPlayerFailureHandler = nil
        isTrackingMiniPlayerPictureInPictureStart = false
        didReceiveMiniPlayerPictureInPictureWillStart = false
        miniPlayerPictureInPictureIssueCount = 0
    }
    private func clearPictureInPictureStartRetryTaskIfCurrent(_ generation: Int) {
        guard pictureInPictureStartRetryGeneration == generation else { return }
        pictureInPictureStartRetryTask = nil
    }
    private func hasSeekRecoveryPausedTargetFrameForReveal(
        pending: PendingSeekRecoveryMetric, snapshot: PlayerPlaybackSnapshot) -> Bool {
        guard !snapshot.isPlaying, let targetTime = pending.targetTime, let playbackTime = snapshot.currentTime,
            playbackTime.isFinite, isSeekRecoveryMatch(currentTime: playbackTime, pending: pending),
            hasVisibleSeekRecoveryFrame(pending: pending, snapshot: snapshot) else { return false }
        let lowerBound = max(targetTime, 0)
        let resolvedDuration = snapshot.duration ?? duration ?? durationHint
        if let resolvedDuration, targetTime >= max(resolvedDuration - 0.35, 0) {
            return playbackTime >= max(targetTime - 0.08, 0)
        }
        return playbackTime >= lowerBound && playbackTime <= targetTime + 0.5
    }
    private func hasStableSeekRecoveryFrameForReveal(
        pending: PendingSeekRecoveryMetric, snapshot: PlayerPlaybackSnapshot) -> Bool {
        guard hasVisibleSeekRecoveryFrame(pending: pending, snapshot: snapshot) else { return false }
        guard let targetTime = pending.targetTime else { return true }
        let revealTime = snapshot.renderedVideoTime ?? snapshot.currentTime
        guard let revealTime, revealTime.isFinite else { return false }
        let resolvedDuration = snapshot.duration ?? duration ?? durationHint
        if let resolvedDuration, targetTime >= max(resolvedDuration - 0.35, 0) {
            return revealTime >= max(targetTime - 0.08, 0)
        }
        return isSeekRevealTimeNearTarget(revealTime, targetTime: targetTime, snapshot: snapshot)
    }
    private func isSeekRecoveryFrameReadyForReveal(pending: PendingSeekRecoveryMetric, snapshot: PlayerPlaybackSnapshot)
        -> Bool {
        if hasStableSeekRecoveryFrameForReveal(pending: pending, snapshot: snapshot) { return true }
        guard snapshot.isPlaying, let targetTime = pending.targetTime else {
            #if DEBUG
                if !snapshot.isPlaying { debugSeekRevealFields["blockingReason"] = "snapshotNotPlaying" }
            #endif
            return false
        }
        if let renderedVideoTime = snapshot.renderedVideoTime, renderedVideoTime.isFinite {
            return isSeekRevealTimeNearTarget(renderedVideoTime, targetTime: targetTime, snapshot: snapshot)
        }
        guard !snapshot.requiresRenderedVideoTimeForRecovery, let playbackTime = snapshot.currentTime,
            playbackTime.isFinite else {
            #if DEBUG
                debugSeekRevealFields["blockingReason"] = "renderedVideoTimeMissing"
            #endif
            return false
        }
        return isSeekRevealTimeNearTarget(playbackTime, targetTime: targetTime, snapshot: snapshot)
    }
    private func isSeekRevealTimeNearTarget(
        _ time: TimeInterval, targetTime: TimeInterval, snapshot: PlayerPlaybackSnapshot) -> Bool {
        let resolvedDuration = snapshot.duration ?? duration ?? durationHint
        let isNearEnd = resolvedDuration.map { targetTime >= max($0 - 0.35, 0) } ?? false
        let toleranceBefore: TimeInterval = isNearEnd ? 0.12 : 0.5
        let toleranceAfter: TimeInterval = isNearEnd ? 0.75 : 0.5
        #if DEBUG
            debugSeekRevealFields["evaluatedFrameTime"] = String(time)
            debugSeekRevealFields["windowStart"] = String(max(targetTime - toleranceBefore, 0))
            debugSeekRevealFields["windowEnd"] = String(targetTime + toleranceAfter)
            if !(time >= max(targetTime - toleranceBefore, 0) && time <= targetTime + toleranceAfter) {
                debugSeekRevealFields["blockingReason"] = "outsideRevealWindow"
            }
        #endif
        return time >= max(targetTime - toleranceBefore, 0) && time <= targetTime + toleranceAfter
    }
    private func handleEngineLoadingProgress(_ progress: Double) {
        let normalizedProgress = min(max(progress, 0), 0.98)
        guard !isTerminated else { return }
        let snapshot = engine.snapshot(durationHint: durationHint)
        if snapshot.bufferObservationAvailable || isUsingMPVEngine {
            // MPV unknown cache ranges must clear the previous seek epoch's UI.
            playbackClock.updateBufferedRanges(snapshot.bufferedRanges)
        }
        updateSeekBufferProgressIfNeeded(snapshot)
        guard isPreparing || isBuffering || isUserSeeking || playbackPhase == .seeking || playbackPhase == .buffering
                || playbackPhase == .recovering || !isPlaybackSurfaceReady else { return }
        guard normalizedProgress > loadingProgress + 0.01 else { return }
        loadingProgress = normalizedProgress
    }
    private func updateSeekBufferProgressIfNeeded(_ snapshot: PlayerPlaybackSnapshot) {
        guard let pending = pendingSeekRecoveryMetric, let targetTime = pending.targetTime, targetTime.isFinite,
            isUserSeeking || playbackPhase == .seeking || playbackPhase == .buffering || isBuffering else { return }
        let coverage = snapshot.bufferedCoverageProgress(around: targetTime)
        let seekProgress = min(max(0.22 + coverage * 0.76, 0.22), 0.98)
        if seekProgress > loadingProgress + 0.005 { loadingProgress = seekProgress }
        guard coverage >= 0.92, lastSeekBufferReadyMetricID != pending.id else { return }
        lastSeekBufferReadyMetricID = pending.id
        PlayerMetricsLog.record(.seek, metricsID: metricsID, title: title, message:
                "bufferReady reason=\(pending.reason) target=\(String(format: "%.2fs", targetTime)) coverage=\(String(format: "%.0f%%", coverage * 100))"
        )
    }
    private func skipSponsorBlockSegmentIfNeeded(at time: TimeInterval) {
        guard sponsorBlockEnabled, engine.hasMedia, wantsAutoplay, canActivatePlayback(), !sponsorBlockSegments.isEmpty
        else {
            if activeSponsorBlockSegment != nil { activeSponsorBlockSegment = nil }
            return }
        guard let segment = sponsorBlockSegment(at: time) else {
            if activeSponsorBlockSegment != nil { activeSponsorBlockSegment = nil }
            return }
        if activeSponsorBlockSegment != segment { activeSponsorBlockSegment = segment }
        guard !skippedSponsorBlockIDs.contains(segment.id) else { return }
        guard let skippedTo = engine.seek(toTime: segment.endTime) else { return }
        skippedSponsorBlockIDs.insert(segment.id)
        updatePlaybackTime(skippedTo, force: true, countsAsNaturalPlayback: false, isExplicitSeek: true)
        PlayerMetricsLog.logger.info(
            "sponsorBlockSkipped id=\(self.metricsID, privacy: .public) category=\(segment.category, privacy: .public) from=\(time, format: .fixed(precision: 2), privacy: .public) to=\(skippedTo, format: .fixed(precision: 2), privacy: .public)"
        )
        if wantsAutoplay {
            guard canActivatePlayback() else { return }
            engine.play()
            engine.setPlaybackRate(playbackRate.rawValue)
        }
        invalidatePictureInPicturePlaybackState()
        presentSponsorBlockSkipNotice(segment: segment, fromTime: time, toTime: skippedTo)
        reportSponsorBlockSkip(segment, from: time)
    }
    private func sponsorBlockSegment(at time: TimeInterval) -> SponsorBlockSegment? {
        if sponsorBlockSearchIndex >= sponsorBlockSegments.count {
            sponsorBlockSearchIndex = max(sponsorBlockSegments.count - 1, 0)
        }
        while sponsorBlockSearchIndex > 0,
            time < max(sponsorBlockSegments[sponsorBlockSearchIndex].startTime - sponsorBlockPrerollTolerance, 0)
        { sponsorBlockSearchIndex -= 1 }
        while sponsorBlockSearchIndex < sponsorBlockSegments.count {
            let segment = sponsorBlockSegments[sponsorBlockSearchIndex]
            let startBoundary = max(segment.startTime - sponsorBlockPrerollTolerance, 0)
            let endBoundary = max(segment.endTime - sponsorBlockTailTolerance, startBoundary)
            if time < startBoundary { return nil }
            if time < endBoundary { return segment }
            sponsorBlockSearchIndex += 1
        }
        return nil
    }
    private func reportSponsorBlockSkip(_ segment: SponsorBlockSegment, from time: TimeInterval) {
        guard !sponsorBlockReportedIDs.contains(segment.id), let onSponsorBlockSegmentSkipped else { return }
        sponsorBlockReportedIDs.insert(segment.id)
        let event = SponsorBlockSkipEvent(segment: segment, fromTime: time, skippedAt: Date())
        let taskID = UUID()
        let task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await onSponsorBlockSegmentSkipped(event)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, !self.isTerminated else { return }
                self.sponsorBlockSkipReportTasks[taskID] = nil
            }
        }
        sponsorBlockSkipReportTasks[taskID] = task
    }
    private func configurePictureInPictureIfNeeded() {
        guard isPictureInPictureEnabled, !engine.supportsPictureInPicture,
            AVPictureInPictureController.isPictureInPictureSupported(),
            let contentSource = engine.pictureInPictureContentSource() else { return }
        let layerID = contentSource.playerLayer.map { ObjectIdentifier($0) }
        if didConfigurePictureInPicture, let existing = pictureInPictureController,
            configuredPictureInPictureLayerID == layerID {
            existing.canStartPictureInPictureAutomaticallyFromInline =
                isPictureInPictureEnabled && allowsAutomaticPictureInPictureFromInline
            return }
        if let existing = pictureInPictureController {
            guard !existing.isPictureInPictureActive else { return }
            releasePictureInPictureController()
        }
        let controller = AVPictureInPictureController(contentSource: contentSource)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline =
            isPictureInPictureEnabled && allowsAutomaticPictureInPictureFromInline
        pictureInPictureController = controller
        configuredPictureInPictureLayerID = layerID
        didConfigurePictureInPicture = true
    }
    private func releasePictureInPictureControllerIfDisabled() {
        guard !isPictureInPictureEnabled else { return }
        releasePictureInPictureController()
    }
    private func releasePictureInPictureController() {
        guard let controller = pictureInPictureController, !controller.isPictureInPictureActive else { return }
        controller.canStartPictureInPictureAutomaticallyFromInline = false
        controller.delegate = nil
        pictureInPictureController = nil
        configuredPictureInPictureLayerID = nil
        didConfigurePictureInPicture = false
    }
    private func applyPictureInPicturePreferenceToNativePlaybackController() {
        guard let nativePlaybackController else { return }
        let effectivePictureInPictureEnabled = (nativePlaybackController as? NativeFullScreenPlayerViewController)?
            .nativeAllowsPictureInPicturePlaybackOverride ?? isPictureInPictureEnabled
        let isSupportedAndEnabled =
            effectivePictureInPictureEnabled && AVPictureInPictureController.isPictureInPictureSupported()
        nativePlaybackController.allowsPictureInPicturePlayback = isSupportedAndEnabled
        nativePlaybackController.canStartPictureInPictureAutomaticallyFromInline =
            isSupportedAndEnabled && isPictureInPictureEnabled && allowsAutomaticPictureInPictureFromInline
    }
    private func invalidatePictureInPicturePlaybackState() {
        pictureInPictureController?.invalidatePlaybackState()
        engine.invalidatePictureInPicturePlaybackState()
        syncPictureInPictureState()
    }
    private func syncPictureInPictureState() {
        let nextActive = isNativePictureInPictureActive || isCustomPictureInPictureStarting
            || pictureInPictureController?.isPictureInPictureActive == true || engine.isPictureInPictureActive
        if isPictureInPictureActive != nextActive { isPictureInPictureActive = nextActive }
        if nextActive, canBypassStartupFirstFrameAudioSuppression {
            releaseStartupFirstFrameAudioSuppressionIfNeeded()
        }
    }
    private func currentStandbyStreamSource() -> PlayerStreamSource? {
        let source = streamSourceForPreparation()
        if let context = referencePlaybackContext {
            guard context.owns(ownerID: referencePlaybackOwnerID) else { return nil }
            return context.sourceForAVTransition(base: source, position: source.resumeTime, mode: source.playbackContentMode)
        }
        guard source.videoURL != nil || source.audioURL != nil else { return nil }
        return source
    }
    nonisolated static func shouldArmStandbyPictureInPictureAnchor(
        hasPresentedPlayback: Bool,
        isTerminated: Bool,
        isSwappedToAVPlayerForMPVBackgroundPiP: Bool,
        canEngineHandOffToSystemPiP: Bool,
        isVideoContent: Bool,
        canPrepareStandbyAVPlayer: Bool,
        isPictureInPictureEnabled: Bool,
        allowsAutomaticPiPFromInline: Bool,
        isSystemPiPSupported: Bool,
        hasWindow: Bool,
        isActivePlayer: Bool,
        isExternalPlaybackActive: Bool
    ) -> Bool {
        hasPresentedPlayback
            && !isTerminated
            && !isSwappedToAVPlayerForMPVBackgroundPiP
            && !canEngineHandOffToSystemPiP
            && isVideoContent
            && canPrepareStandbyAVPlayer
            && isPictureInPictureEnabled
            && allowsAutomaticPiPFromInline
            && isSystemPiPSupported
            && hasWindow
            && isActivePlayer
            && !isExternalPlaybackActive
    }
    private func cancelDeferredStandbyPictureInPictureArming() {
        standbyPiPArmTask?.cancel()
        standbyPiPArmTask = nil
    }
    private func scheduleDeferredStandbyPictureInPictureAnchorArming(delayNanoseconds: UInt64 = 400_000_000) {
        cancelDeferredStandbyPictureInPictureArming()
        let expectedMediaGeneration = mediaPreparationGeneration
        let expectedEngineGeneration = engineCallbackGeneration
        standbyPiPArmTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNanoseconds)
            guard let self, !Task.isCancelled, !self.isTerminated,
                self.mediaPreparationGeneration == expectedMediaGeneration,
                self.engineCallbackGeneration == expectedEngineGeneration
            else { return }
            self.standbyPiPArmTask = nil
            self.syncStandbyPictureInPictureAnchorIfNeeded()
        }
    }
    func syncStandbyPictureInPictureAnchorIfNeeded() {
        cancelDeferredStandbyPictureInPictureArming()
        let canPrepareStandbyAVPlayer:Bool
        if let context=referencePlaybackContext {
            canPrepareStandbyAVPlayer=context.owns(ownerID:referencePlaybackOwnerID) &&
                context.canOfferAVTransition(base:streamSourceForPreparation())
        }else{
            canPrepareStandbyAVPlayer=currentStandbyStreamSource().map(AVPlayerHLSBridgeEngine.canPrepareStreamSource)==true
        }
        let shouldArmStandbyPiP = Self.shouldArmStandbyPictureInPictureAnchor(
            hasPresentedPlayback: hasPresentedPlayback,
            isTerminated: isTerminated,
            isSwappedToAVPlayerForMPVBackgroundPiP: isSwappedToAVPlayerForMPVBackgroundPiP,
            canEngineHandOffToSystemPiP: engine.canHandOffToSystemPictureInPicture,
            isVideoContent: playbackContentMode == .video,
            canPrepareStandbyAVPlayer: canPrepareStandbyAVPlayer,
            isPictureInPictureEnabled: isPictureInPictureEnabled,
            allowsAutomaticPiPFromInline: allowsAutomaticPictureInPictureFromInline,
            isSystemPiPSupported: AVPictureInPictureController.isPictureInPictureSupported(),
            hasWindow: surfaceView?.window != nil,
            isActivePlayer: ActivePlaybackCoordinator.shared.isActive(self),
            isExternalPlaybackActive: isExternalPlaybackActive)

        if shouldArmStandbyPiP, let drawableView = surfaceView?.drawableView {
            let anchor = standbyPiPAnchor ?? MPVStandbyPictureInPictureAnchor()
            standbyPiPAnchor = anchor
            anchor.arm(in: drawableView, delegate: self, allowsAutomaticInline: true)
            anchor.setPlaying(isPlaying && !isBuffering)
        } else if standbyPiPAnchor != nil, !isCustomPictureInPictureStarting, !isSwappedToAVPlayerForMPVBackgroundPiP {
            deactivateStandbyPictureInPictureAnchor()
        }
    }
    func deactivateStandbyPictureInPictureAnchor() {
        cancelDeferredStandbyPictureInPictureArming()
        standbyPiPAnchor?.tearDown()
        standbyPiPAnchor = nil
    }
    /// Actual standby native PiP demand; refresh the current exact signed
    /// declaration with the same Mac recovery owner before replacing MPV.
    /// The temporary standby clip is never treated as an admissible user item.
    private typealias StandbyPiPNativeHandoff=(player:AVPlayer,layer:AVPlayerLayer,controller:AVPictureInPictureController)
    private func refreshReferenceForwardPiP(candidate:MPVPlayerRenderingEngine,context:ReferencePlaybackContext,
        anchor:MPVStandbyPictureInPictureAnchor,controller:AVPictureInPictureController)->Bool {
        if referenceForwardPiPController===controller,referenceNativeRecoveryTask != nil{return true}
        guard referenceNativeRecoveryTask==nil,referenceForwardPiPController==nil,
              standbyPiPAnchor===anchor,anchor.pictureInPictureController===controller,
              let fence=referenceOwnerFence(for:candidate,allowsPlatformPiP:true),!isUserSeeking,
              context.ownsNativeSubmission(ownerID:referencePlaybackOwnerID,attempt:candidate.referenceNativeAttempt) else{return false}
        let recovery=context.recoveryOwner,initialPlan=context.currentPlan,base=streamSourceForPreparation()
        let attempt=candidate.referenceNativeAttempt,revision=context.planGeneration
        let current:@MainActor @Sendable ()->Bool={[weak self,weak candidate,weak context,weak anchor,weak controller] in
            guard let self,let candidate,let context,let anchor,let controller,
                  self.referencePlaybackContext===context,self.referenceOwnerFenceIsCurrent(fence,for:candidate),
                  context.recoveryOwner===recovery,context.planGeneration==revision,
                  context.ownsNativeSubmission(ownerID:self.referencePlaybackOwnerID,attempt:attempt),
                  self.standbyPiPAnchor===anchor,anchor.pictureInPictureController===controller,
                  self.isPictureInPictureEnabled,!self.isSwappedToAVPlayerForMPVBackgroundPiP,!self.isUserSeeking,
                  self.isCustomPictureInPictureStarting || controller.isPictureInPictureActive else{return false}
            return true
        }
        guard let ticket=recovery.reserveDeclaredRefresh(plan:initialPlan,trigger:.expiredSignedManifest,
            ownerCurrent:current(),actualNativeTerminal:false) else{return false}
        let taskID=UUID();referenceNativeRecoveryTaskID=taskID;referenceForwardPiPController=controller;referenceForwardPiPDidStart=false
        didFailStandbyPiPHandoff=false
        // iOS may enter the background while the shared fetch is suspended.
        // Stop MoltenVK submissions now, retain the actual MPV item/audio and
        // do not detach the standby layer until the new exact plan commits.
        candidate.suspendVideoSurfaceForBackgroundPlayback()
        let bgTaskID=beginStandbyPiPBackgroundTask()
        referenceNativeRecoveryTask=Task{@MainActor [weak self,weak candidate,weak context,weak controller] in
            defer{recovery.abandonDeclaredRefresh(ticket)}
            guard let self,let candidate,let context,let controller else{return}
            defer{
                self.endStandbyPiPBackgroundTask(bgTaskID)
                if self.referenceNativeRecoveryTaskID==taskID {
                    self.referenceNativeRecoveryTask=nil;self.referenceNativeRecoveryTaskID=nil
                    self.referenceForwardPiPController=nil;self.referenceForwardPiPDidStart=false
                    self.rejectReferenceForwardPiP(controller,reason:"declaredRefreshFailed")
                }
            }
            do{
                let result=try await recovery.resolveDeclaredRefresh(ticket,ownerCurrent:current)
                let resumeTime=max(self.currentTime,candidate.snapshot(durationHint:self.durationHint).currentTime ?? 0)
                guard current(),!Task.isCancelled,
                      context.canPrepareRecoveredAVTransition(result.plan,base:base,position:resumeTime) else{return}
                // Claim the actual native standby anchor before changing the
                // selected plan. If the exact source commitment fails, retire
                // only that temporary placeholder and retain old native media.
                var handoff:StandbyPiPNativeHandoff?
                let didStart=self.referenceForwardPiPDidStart
                guard context.commitRecoveredPlan(result.plan,expected:initialPlan,ownerID:self.referencePlaybackOwnerID,
                    base:base,apply:{replacement in
                        guard current(),let actual=anchor.detachAndTakeOwnershipForHandoff() else{return false}
                        handoff=actual
                        return self.commitReferenceRecoveredSource(expected:base,replacement:replacement,fence:fence,engine:candidate)
                    },beforePublish:{
                        guard let handoff else{return}
                        self.referenceNativeRecoveryTask=nil;self.referenceNativeRecoveryTaskID=nil
                        self.referenceForwardPiPController=nil;self.referenceForwardPiPDidStart=false
                        self.performStandbyPictureInPictureHandoff(source:self.streamSourceForPreparation(),resumeTime:resumeTime,
                            anchor:anchor,handoff:handoff)
                        if didStart {self.finishPictureInPictureNativeDidStart()}
                    }) != nil else{
                    if let handoff {
                        self.discardUnadoptedReferencePiPHandoff(anchor:anchor,handoff:handoff,candidate:candidate)
                    }
                    return
                }
            }catch{
                // The defer performs exact failure cleanup, without a second fetch.
                return
            }
        }
        return true
    }
    private func discardUnadoptedReferencePiPHandoff(anchor:MPVStandbyPictureInPictureAnchor,
        handoff:StandbyPiPNativeHandoff,candidate:MPVPlayerRenderingEngine) {
        handoff.controller.delegate=nil
        handoff.controller.stopPictureInPicture()
        anchor.disableLooping()
        handoff.player.pause()
        handoff.player.replaceCurrentItem(with:nil)
        handoff.layer.player=nil
        handoff.layer.removeFromSuperlayer()
        if standbyPiPAnchor===anchor {standbyPiPAnchor=nil}
        guard !isTerminated,engine===candidate else{return}
        didFailStandbyPiPHandoff=true;isCustomPictureInPictureStarting=false
        if UIApplication.shared.applicationState == .active {candidate.restoreVideoSurfaceAfterBackgroundPlayback()}
        else if UIApplication.shared.applicationState == .background {pauseForBackgroundPictureInPictureDismissal()}
        syncPictureInPictureState()
    }
    private func rejectReferenceForwardPiP(_ controller:AVPictureInPictureController,reason:String) {
        guard !isTerminated,!isSwappedToAVPlayerForMPVBackgroundPiP,
              standbyPiPAnchor?.pictureInPictureController===controller else{return}
        didFailStandbyPiPHandoff=true
        isCustomPictureInPictureStarting=false
        controller.stopPictureInPicture()
        if UIApplication.shared.applicationState == .active {
            engine.restoreVideoSurfaceAfterBackgroundPlayback()
        }else if UIApplication.shared.applicationState == .background,reason != "cancelled" {
            // A rejected standby clip must never keep background MPV running.
            pauseForBackgroundPictureInPictureDismissal()
        }
        syncPictureInPictureState()
        PlayerMetricsLog.diagnostic("referencePiPForward=\(reason)")
    }
    private func beginStandbyPictureInPictureHandoffToAVPlayer() {
        guard !isTerminated, !isSwappedToAVPlayerForMPVBackgroundPiP else { return }
        let source = streamSourceForPreparation()
        let resumeTime = max(currentTime, engine.snapshot(durationHint: durationHint).currentTime ?? 0)
        if let context = referencePlaybackContext {
            guard context.owns(ownerID: referencePlaybackOwnerID),
                  let current = context.sourceForAVTransition(base: source, position: resumeTime, mode: source.playbackContentMode),
                  AVPlayerHLSBridgeEngine.canPrepareStreamSource(current) else {
                // An actually expired exact current declaration can spend one
                // shared refresh, not a second mobile/AV resolver.
                if let candidate=engine as? MPVPlayerRenderingEngine,let anchor=standbyPiPAnchor,
                   let controller=anchor.pictureInPictureController,context.canOfferAVTransition(base:source),
                   refreshReferenceForwardPiP(candidate:candidate,context:context,anchor:anchor,controller:controller){return}
                if let controller=standbyPiPAnchor?.pictureInPictureController {
                    rejectReferenceForwardPiP(controller,reason:"noCurrentPlan")
                }
                return
            }
        }
        guard let anchor = standbyPiPAnchor,
            let handoff = anchor.detachAndTakeOwnershipForHandoff()
        else { return }
        performStandbyPictureInPictureHandoff(source:source,resumeTime:resumeTime,anchor:anchor,handoff:handoff)
    }
    private func performStandbyPictureInPictureHandoff(source:PlayerStreamSource,resumeTime:TimeInterval,
        anchor:MPVStandbyPictureInPictureAnchor,handoff:StandbyPiPNativeHandoff) {
        let targetRate = playbackRate
        let targetVolume = volume
        let targetMuted = isMuted
        let targetIntent=referencePlaybackContext==nil || wantsAutoplay

        PlayerMetricsLog.diagnostic(
            "mpvStandbyPiP handoffBegin id=\(metricsID) resume=\(String(format: "%.2fs", resumeTime)) rate=\(targetRate.rawValue)"
        )

        standbyPiPBackgroundGraceTask?.cancel()
        standbyPiPBackgroundGraceTask = nil
        isPlaybackStoppedForAppBackground = false
        didPrepareStoppedAppBackgroundPlayback = false
        shouldResumePlaybackAfterAppBackground = false
        appBackgroundPlaybackRestoreTime = nil
        cancelAppBackgroundSurfaceRecovery()
        didFailStandbyPiPHandoff = false
        standbyPiPPendingResumeTime = resumeTime > 0.25 ? resumeTime : nil
        if resumeTime > 0.25 {
            _ = updatePlaybackTime(resumeTime, force: true, countsAsNaturalPlayback: false)
        }

        standbyPiPReturnToMPVTask?.cancel()
        standbyPiPReturnToMPVTask = nil
        standbyPiPHandoffTask?.cancel()
        standbyPiPHandoffTask = nil
        mediaPreparationTask?.cancel()
        mediaPreparationTask = nil
        mediaPreparationGeneration &+= 1
        let handoffGeneration = mediaPreparationGeneration
        cancelActivePlaybackTracking()

        pictureInPictureController = handoff.controller
        configuredPictureInPictureLayerID = ObjectIdentifier(handoff.layer)
        didConfigurePictureInPicture = true
        isSwappedToAVPlayerForMPVBackgroundPiP = true
        needsRestoreMPVOnForeground = false
        standbyPiPAnchor = nil

        let oldEngine = self.engine
        oldEngine.onPlaybackStateChange = nil
        oldEngine.onPlaybackIntentChange = nil
        oldEngine.onLoadingProgressChange = nil
        oldEngine.onFirstFrame = nil
        oldEngine.onExternalPlaybackActiveChange = nil
        (oldEngine as? MPVPlayerRenderingEngine)?.onAcceptedLocalAudioSeekRetired = nil
        oldEngine.setViewModel(nil)
        if let mpvEngine = oldEngine as? MPVPlayerRenderingEngine {
            // Background PiP handoff must synchronously stop MoltenVK submits before
            // swapping to AVPlayer so iOS cannot terminate the app for background GPU work.
            mpvEngine.stop(synchronousVideoSuspend: true)
        } else {
            oldEngine.stop()
        }

        let avEngine = AVPlayerHLSBridgeEngine(
            adoptedPlayer: handoff.player,
            adoptedPlayerLayer: handoff.layer,
            preservesExistingPlayerItemUntilReplacement: true,
            onWillReplaceAdoptedItem: {
                anchor.disableLooping()
            }
        )
        self.engine = avEngine
        bindEngine(avEngine, restoreVolumeState: true)
        avEngine.setVideoGravity(currentVideoGravity)
        avEngine.setBackgroundPlaybackEnabled(true)
        avEngine.setPictureInPictureEnabled(true)
        avEngine.setAutomaticPictureInPictureFromInlineAllowed(allowsAutomaticPictureInPictureFromInline)
        wantsAutoplay=targetIntent

        let bgTaskID = beginStandbyPiPBackgroundTask()

        standbyPiPHandoffTask = Task { @MainActor [weak self, weak avEngine] in
            defer {
                self?.endStandbyPiPBackgroundTask(bgTaskID)
                if let self, let avEngine, !Task.isCancelled,
                   self.engine === avEngine, self.mediaPreparationGeneration == handoffGeneration {
                    self.standbyPiPHandoffTask = nil
                }
            }
            guard let self, let avEngine else {
                anchor.disableLooping()
                return
            }
            do {
                try await self.preparePlatformMedia(source: source.withResumeTime(resumeTime), using: avEngine, generation: handoffGeneration)
                guard !Task.isCancelled, !self.isTerminated, self.engine === avEngine, self.mediaPreparationGeneration == handoffGeneration else {
                    anchor.disableLooping()
                    return
                }
                if resumeTime > 0.25 {
                    _ = avEngine.seek(toTime: resumeTime)
                }
                avEngine.setVolume(targetVolume)
                avEngine.setMuted(targetMuted)
                avEngine.setTemporaryAudioSuppressed(false)
                avEngine.setPlaybackRate(targetRate.rawValue)
                if self.wantsAutoplay {
                    avEngine.play()
                }
                self.syncRemotePlaybackControls(forceNowPlayingTimeUpdate: true)
                self.invalidatePictureInPicturePlaybackState()
                PlayerMetricsLog.diagnostic(
                    "mpvStandbyPiP handoffReady id=\(self.metricsID) resume=\(String(format: "%.2fs", resumeTime))"
                )
            } catch {
                anchor.disableLooping()
                guard !(error is ReferencePlatformPreparationRetired), !Task.isCancelled, !self.isTerminated,
                      self.engine === avEngine, self.mediaPreparationGeneration == handoffGeneration else { return }
                PlayerMetricsLog.diagnostic(
                    "mpvStandbyPiP handoffFailed id=\(self.metricsID) err=\(error.localizedDescription)"
                )
                self.didFailStandbyPiPHandoff = true
                self.isCustomPictureInPictureStarting = false
                self.isPictureInPictureActive = false
                self.isPreparing = false
                self.isBuffering = false
                self.playbackPhase = .paused
                avEngine.pause()
                self.pictureInPictureController?.stopPictureInPicture()
                self.needsRestoreMPVOnForeground = true
                self.syncPictureInPictureState()
                if UIApplication.shared.applicationState != .background {
                    self.scheduleReturnFromStandbyPiPToMPV(immediate: true)
                }
            }
        }
    }
    @discardableResult
    private func beginStandbyPiPBackgroundTask() -> UIBackgroundTaskIdentifier {
        endStandbyPiPBackgroundTask()
        var startedID: UIBackgroundTaskIdentifier = .invalid
        startedID = UIApplication.shared.beginBackgroundTask(
            withName: "cc.bili.mpv-pip-handoff"
        ) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else{return}
                if self.standbyPiPBackgroundTaskID==startedID,self.referenceForwardPiPController != nil {
                    self.cancelReferenceNativeRecovery()
                    if self.isAppInBackground {self.pauseForBackgroundPictureInPictureDismissal()}
                }
                self.endStandbyPiPBackgroundTask(startedID)
            }
        }
        standbyPiPBackgroundTaskID = startedID
        return startedID
    }
    private func endStandbyPiPBackgroundTask(_ expectedID: UIBackgroundTaskIdentifier? = nil) {
        guard standbyPiPBackgroundTaskID != .invalid else { return }
        if let expectedID, expectedID != standbyPiPBackgroundTaskID { return }
        let taskID = standbyPiPBackgroundTaskID
        standbyPiPBackgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(taskID)
    }
    private func scheduleReturnFromStandbyPiPToMPV(immediate: Bool = false) {
        guard !isTerminated, isSwappedToAVPlayerForMPVBackgroundPiP else { return }
        standbyPiPReturnToMPVTask?.cancel()
        if immediate {
            standbyPiPReturnToMPVTask = nil
            returnFromStandbyPiPToMPV()
            return
        }
        standbyPiPReturnToMPVTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard let self, !Task.isCancelled, !self.isTerminated else { return }
            self.standbyPiPReturnToMPVTask = nil
            self.returnFromStandbyPiPToMPV()
        }
    }
    private func returnFromStandbyPiPToMPV() {
        guard !isTerminated, isSwappedToAVPlayerForMPVBackgroundPiP else { return }
        guard !isPictureInPictureActive, !isTrackingMiniPlayerPictureInPictureStart else { return }
        guard UIApplication.shared.applicationState != .background else {
            needsRestoreMPVOnForeground = true
            return
        }

        if let context = referencePlaybackContext {
            let prospectiveTime = max(standbyPiPPendingResumeTime ?? engine.snapshot(durationHint: durationHint).currentTime ?? currentTime, 0)
            let prospectiveSource = streamSourceForPreparation()
            guard context.owns(ownerID: referencePlaybackOwnerID),
                  context.sourceForPlatformTransition(base: prospectiveSource, position: prospectiveTime,
                    mode: prospectiveSource.playbackContentMode) != nil else {
                // Keep the existing AV item and its playback state intact until
                // the shared provider supplies a valid current plan.
                needsRestoreMPVOnForeground = true
                if let av=engine as? AVPlayerHLSBridgeEngine,let item=av.currentReferenceNativeItem,
                   context.owns(ownerID:referencePlaybackOwnerID),
                   refreshReferenceAVDeclaration(av:av,context:context,item:item,trigger:.expiredSignedManifest,
                     returnsToMPV:true,preservedIntent:wantsAutoplay) {return}
                PlayerMetricsLog.diagnostic("referencePiPReturn=awaitingCurrentPlan")
                return
            }
        }
        pictureInPictureInlineRecoveryTask?.cancel()
        pictureInPictureInlineRecoveryTask = nil
        standbyPiPHandoffTask?.cancel()
        standbyPiPHandoffTask = nil
        endStandbyPiPBackgroundTask()

        let pendingResumeTime = standbyPiPPendingResumeTime
        standbyPiPPendingResumeTime = nil
        let returnTime: TimeInterval
        if let pendingResumeTime {
            returnTime = max(pendingResumeTime, 0)
        } else {
            returnTime = max(engine.snapshot(durationHint: durationHint).currentTime ?? currentTime, 0)
        }
        let shouldResume = wantsAutoplay
        let source = streamSourceForPreparation()
        isSwappedToAVPlayerForMPVBackgroundPiP = false
        needsRestoreMPVOnForeground = false
        didFailStandbyPiPHandoff = false
        isCustomPictureInPictureStarting = false
        releasePictureInPictureController()
        performReturnToMPV(source:source,returnTime:returnTime,shouldResume:shouldResume,diagnosticPrefix:"mpvStandbyPiP")
    }
    /// Native decoder/surface transition shared by PiP and AirPlay local return.
    /// The caller has already verified the exact common playback plan.
    private func performReturnToMPV(source:PlayerStreamSource,returnTime:TimeInterval,shouldResume:Bool,
        diagnosticPrefix:String,enginePreference:PlaybackEnginePreference = .mpv) {
        let targetRate=playbackRate,targetVolume=volume,targetMuted=isMuted
        PlayerMetricsLog.diagnostic("\(diagnosticPrefix) returnBegin id=\(metricsID) resume=\(String(format: "%.2fs",returnTime)) shouldResume=\(shouldResume)")
        let oldAVEngine = self.engine
        oldAVEngine.onPlaybackStateChange = nil
        oldAVEngine.onPlaybackIntentChange = nil
        oldAVEngine.onLoadingProgressChange = nil
        oldAVEngine.onFirstFrame = nil
        oldAVEngine.onExternalPlaybackActiveChange = nil
        oldAVEngine.setViewModel(nil)
        if let frame = oldAVEngine.currentVideoFrameImage() {
            rememberUsablePlaybackSnapshotImage(frame)
        }
        if let owner=nativePlaybackController {
            owner.delegate=nil
            owner.allowsPictureInPicturePlayback=false
            oldAVEngine.detachNativePlaybackController(owner)
            nativePlaybackController=nil
        }
        isCurrentPlaybackSurfaceReadyForDisplay = false
        oldAVEngine.stop()

        let mpvEngine:PlayerRenderingEngine
        if enginePreference == .avPlayer {mpvEngine=AVPlayerHLSBridgeEngine()}
        else {
#if canImport(Libmpv)
            mpvEngine=MPVPlayerRenderingEngine()
#else
            mpvEngine=AVPlayerHLSBridgeEngine()
#endif
        }
        self.engine = mpvEngine
        bindEngine(mpvEngine, restoreVolumeState: true)
        if let surfaceView {
            // Use the existing native-controls capability, without scheduling
            // a second startup from the public surface-attachment entry.
            let nativeControls=mpvEngine.usesNativePlaybackControls && prefersNativePlaybackControls
            surfaceView.setNativePlaybackControllerEnabled(nativeControls)
            if nativeControls {
                let controller=surfaceView.nativePlayerViewController
                nativePlaybackController=controller
                controller.delegate=self
                mpvEngine.attachNativePlaybackController(controller)
                applyPictureInPicturePreferenceToNativePlaybackController()
            }else{mpvEngine.attachSurface(surfaceView.drawableView)}
            mpvEngine.setVideoGravity(currentVideoGravity)
            mpvEngine.refreshSurfaceLayout()
        } else {
            mpvEngine.setVideoGravity(currentVideoGravity)
        }
        mpvEngine.setVolume(targetVolume)
        mpvEngine.setMuted(targetMuted)
        mpvEngine.setTemporaryAudioSuppressed(false)
        mpvEngine.setPlaybackRate(targetRate.rawValue)

        if timeObserver == nil { startTimeObserver() }
        if returnTime > 0.25 {
            _ = updatePlaybackTime(returnTime, force: true, countsAsNaturalPlayback: false)
        }

        mediaPreparationTask?.cancel()
        mediaPreparationGeneration &+= 1
        let generation = mediaPreparationGeneration
        mediaPreparationTask = Task { @MainActor [weak self, weak mpvEngine] in
            defer {
                if let self, self.mediaPreparationGeneration == generation {
                    self.mediaPreparationTask = nil
                }
            }
            guard let self, let mpvEngine else { return }
            do {
                try await self.preparePlatformMedia(source: source.withResumeTime(returnTime), using: mpvEngine, generation: generation)
                guard !Task.isCancelled, !self.isTerminated, self.engine === mpvEngine, self.mediaPreparationGeneration == generation else { return }
                mpvEngine.setVolume(targetVolume)
                mpvEngine.setMuted(targetMuted)
                mpvEngine.setTemporaryAudioSuppressed(false)
                mpvEngine.setPlaybackRate(targetRate.rawValue)
                if shouldResume, self.wantsAutoplay {
                    mpvEngine.play()
                }
                self.syncStandbyPictureInPictureAnchorIfNeeded()
                self.syncRemotePlaybackControls(forceNowPlayingTimeUpdate: true)
                self.rescheduleTimeObserverIfNeeded(force: true)
                PlayerMetricsLog.diagnostic(
                    "\(diagnosticPrefix) returnedToMPV id=\(self.metricsID) resume=\(String(format: "%.2fs", returnTime)) shouldResume=\(shouldResume)"
                )
            } catch {
                guard !(error is ReferencePlatformPreparationRetired), !Task.isCancelled, !self.isTerminated,
                      self.engine === mpvEngine, self.mediaPreparationGeneration == generation else { return }
                PlayerMetricsLog.diagnostic(
                    "\(diagnosticPrefix) returnToMPVFailed id=\(self.metricsID) err=\(error.localizedDescription)"
                )
                self.isPreparing = false
                self.isBuffering = false
                self.playbackPhase = .failed(error.localizedDescription)
                self.recordPlaybackFailure(message: error.localizedDescription, reason: mpvEngine.lastFailureReason)
            }
        }
        syncStandbyPictureInPictureAnchorIfNeeded()
    }
    #if DEBUG
        var hasConfiguredPictureInPictureControllerForTesting: Bool { pictureInPictureController != nil }
        var debugHasStandbyPictureInPictureAnchor: Bool { standbyPiPAnchor != nil }
        var debugStandbyPictureInPictureAnchorDesiredPlaying: Bool { standbyPiPAnchor?.desiredPlaying ?? false }
    #endif
    private func elapsedMessage() -> String { "\(elapsedMilliseconds())ms" }
    private func elapsedMilliseconds() -> Int {
        Int(PlayerMetricsLog.elapsedMilliseconds(since: metricsStartTime).rounded())
    }
    private func syncEngineDiagnostics(force: Bool = false) {
        syncEnginePresentationSize()
        if force { lastPeriodicEngineDiagnosticsSyncTime = CACurrentMediaTime() }
        let diagnostics = engine.diagnostics
        guard force || diagnostics != engineDiagnostics else { return }
        engineDiagnostics = diagnostics
    }
    private func syncEnginePresentationSize() {
        let nextSize = engine.presentationSize
        guard nextSize != videoPresentationSize else { return }
        videoPresentationSize = nextSize
    }
    private func syncEngineDiagnosticsForPeriodicRefresh() {
        guard !isAppInBackgroundForNowPlaying else { return }
        let now = CACurrentMediaTime()
        let isTransitional = isPreparing || isBuffering || isUserSeeking || playbackPhase == .waitingForFirstFrame
            || playbackPhase == .recovering || playbackPhase == .seeking
        let minimumInterval: TimeInterval = isTransitional ? 0.5 : ((wantsAutoplay || isPlaying) ? 2.5 : 4.0)
        guard now - lastPeriodicEngineDiagnosticsSyncTime >= minimumInterval else { return }
        lastPeriodicEngineDiagnosticsSyncTime = now
        syncEngineDiagnostics()
    }
}

private struct ForcedPlaybackTimeGuard {
    let targetTime: TimeInterval
    let expiresAt: CFTimeInterval
}

private struct PendingStartupResume {
    let time: TimeInterval
    let reason: String
}

private struct PendingStartupResumeRecoveryMetric {
    let id = UUID()
    let reason: String
    let targetTime, appliedTime: TimeInterval
    let startedAt: CFTimeInterval
    let engineElapsedMilliseconds: Double?
}

private struct PendingSeekRecoveryMetric {
    let id = UUID()
    let reason: String
    let targetTime: TimeInterval?
    let targetProgress: Double?
    let startedAt: CFTimeInterval
    let engineElapsedMilliseconds: Double?
    var baselineContext: String? = nil
}

nonisolated private final class PictureInPictureRestoreCompletion: @unchecked Sendable {
    private let handler: (Bool) -> Void
    init(_ handler: @escaping (Bool) -> Void) { self.handler = handler }
    func callAsFunction(_ didRestore: Bool) { handler(didRestore) }
}

extension PlayerStateViewModel: AVPictureInPictureControllerDelegate {
    private func ownsPiPCallbackController(_ controller:AVPictureInPictureController)->Bool {
        pictureInPictureController===controller ||
            (referencePlaybackContext != nil && standbyPiPAnchor?.pictureInPictureController===controller &&
             (referenceForwardPiPController===controller || didFailStandbyPiPHandoff))
    }
    private func finishPictureInPictureNativeDidStart(){
        isCustomPictureInPictureStarting=false
        didReceiveMiniPlayerPictureInPictureWillStart=true
        isPictureInPictureActive=true
        cancelMiniPlayerPictureInPictureStartTracking()
        (engine as? AVPlayerHLSBridgeEngine)?.setCurrentPiPForwardBufferActive(true)
        onPictureInPictureDidStart?()
    }
    private nonisolated func dispatchIfCurrentPiPController(
        _ controller: AVPictureInPictureController, _ action: @escaping @MainActor (PlayerStateViewModel) -> Void) {
        Task { @MainActor [weak self] in
            guard let self, !self.isTerminated, self.ownsPiPCallbackController(controller) else { return }
            action(self)
        }
    }
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        let handleWillStart: @MainActor () -> Void = { [weak self] in
            guard let self, !self.isTerminated else {
                pictureInPictureController.stopPictureInPicture()
                return
            }
            let isStandbyController = self.standbyPiPAnchor?.pictureInPictureController === pictureInPictureController
            let isCurrentController = self.pictureInPictureController === pictureInPictureController
            guard (isStandbyController || isCurrentController), self.isPictureInPictureEnabled else {
                pictureInPictureController.stopPictureInPicture()
                return
            }
            PlayerMetricsLog.diagnostic(
                "pipDelegate willStart id=\(self.metricsID) standby=\(isStandbyController)"
            )
            self.isCustomPictureInPictureStarting = true
            self.isHybridMiniPlayerHandoffTarget = false
            self.didReceiveMiniPlayerPictureInPictureWillStart = true
            self.isPictureInPictureActive = true
            self.cancelMiniPlayerPictureInPictureStartTracking()
            if isStandbyController {
                self.beginStandbyPictureInPictureHandoffToAVPlayer()
            }
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated { handleWillStart() }
        } else {
            Task { @MainActor in handleWillStart() }
        }
    }
    nonisolated func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        dispatchIfCurrentPiPController(pictureInPictureController) { player in
            if player.didFailStandbyPiPHandoff {
                pictureInPictureController.stopPictureInPicture()
                return
            }
            if player.referenceForwardPiPController===pictureInPictureController {
                // The native layer started its local standby clip, not the
                // user's media. Publish actual PiP only after shared adoption.
                player.referenceForwardPiPDidStart=true
                return
            }
            player.finishPictureInPictureNativeDidStart()
        }
    }
    nonisolated func pictureInPictureControllerWillStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        dispatchIfCurrentPiPController(pictureInPictureController) { player in
            if player.referenceForwardPiPController===pictureInPictureController {
                player.cancelReferenceNativeRecovery()
            }
            player.handlePictureInPictureWillStop()
        }
    }
    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        dispatchIfCurrentPiPController(pictureInPictureController) { player in
            if player.referenceForwardPiPController===pictureInPictureController {
                player.cancelReferenceNativeRecovery()
            }
            PlayerMetricsLog.diagnostic("pipDelegate didStop id=\(player.metricsID)")
            player.handlePictureInPictureDidStop(isNativeController: false)
        }
    }
    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        let completion = PictureInPictureRestoreCompletion(completionHandler)
        Task { @MainActor [weak self] in
            guard let self, !self.isTerminated, self.ownsPiPCallbackController(pictureInPictureController) else {
                completion(false)
                return }
            if self.referenceForwardPiPController===pictureInPictureController {
                self.cancelReferenceNativeRecovery()
            }
            completion(await self.restoreUserInterfaceAfterPictureInPictureStopIfNeeded())
        }
    }
    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error
    ) {
        Task { @MainActor [weak self] in
            guard let self, !self.isTerminated else { return }
            let isStandbyController = self.standbyPiPAnchor?.pictureInPictureController === pictureInPictureController
            let isCurrentController = self.pictureInPictureController === pictureInPictureController
            guard isStandbyController || isCurrentController else { return }

            let nsError = error as NSError
            let layerReady = self.engine.pictureInPictureContentSource()?.playerLayer?.isReadyForDisplay == true
            PlayerMetricsLog.diagnostic(
                "pipDelegate failedToStart id=\(self.metricsID) standby=\(isStandbyController) swapped=\(self.isSwappedToAVPlayerForMPVBackgroundPiP) domain=\(nsError.domain) code=\(nsError.code) desc=\(nsError.localizedDescription) issueCount=\(self.miniPlayerPictureInPictureIssueCount) tracking=\(self.isTrackingMiniPlayerPictureInPictureStart) layerReady=\(layerReady) hasWindow=\(self.surfaceView?.window != nil)"
            )
            self.isCustomPictureInPictureStarting = false
            self.isPictureInPictureActive = false
            self.syncPictureInPictureState()
            if self.isSwappedToAVPlayerForMPVBackgroundPiP {
                self.standbyPiPHandoffTask?.cancel()
                self.standbyPiPHandoffTask = nil
                self.endStandbyPiPBackgroundTask()
                self.needsRestoreMPVOnForeground = true
                if UIApplication.shared.applicationState != .background {
                    self.scheduleReturnFromStandbyPiPToMPV(immediate: true)
                }
                return
            }
            if isStandbyController {
                if self.referenceForwardPiPController===pictureInPictureController {
                    self.cancelReferenceNativeRecovery()
                    if self.isAppInBackground {self.pauseForBackgroundPictureInPictureDismissal()}
                }
                return
            }
            if self.isTrackingMiniPlayerPictureInPictureStart && self.miniPlayerPictureInPictureIssueCount < 2 {
                return }
            self.releasePictureInPictureControllerIfDisabled()
            self.pictureInPictureErrorMessage = "画中画启动失败：\(error.localizedDescription)"
            let failureHandler = self.pictureInPictureMiniPlayerFailureHandler
            self.cancelMiniPlayerPictureInPictureStartTracking()
            failureHandler?()
            self.onPictureInPictureFailedToStart?()
        }
    }
}

extension PlayerStateViewModel: AVPlayerViewControllerDelegate {
    private nonisolated func dispatchIfCurrentNativeController(
        _ controller: AVPlayerViewController, _ action: @escaping @MainActor (PlayerStateViewModel) -> Void) {
        Task { @MainActor [weak self] in
            guard let self, !self.isTerminated, self.nativePlaybackController === controller else { return }
            action(self)
        }
    }
    func setNativeFullScreenPresented(_ presented: Bool, in scene: UIWindowScene?) {
        guard !isTerminated else { return }
        isNativeFullScreenPresented = presented
    }
    nonisolated func playerViewController(_ playerViewController: AVPlayerViewController,
        willBeginFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator) {
        let fullscreenController = coordinator.viewController(forKey: .to) ?? playerViewController
        let applyWillBegin: @MainActor () -> Void = { [weak self] in
            fullscreenController.overrideUserInterfaceStyle = .dark
            fullscreenController.viewIfLoaded?.overrideUserInterfaceStyle = .dark
            guard let self, !self.isTerminated, self.nativePlaybackController === playerViewController else { return }
            let scene = fullscreenController.viewIfLoaded?.window?.windowScene
                ?? playerViewController.viewIfLoaded?.window?.windowScene
            let lease = NativeFullscreenOrientationLease.shared
            lease.onRelease = { [weak self] in
                guard let self, !self.isTerminated, NativePlaybackControlsExperiment.stored() else { return }
                AppOrientationLock.update(to: .allButUpsideDown, in: scene)
            }
            print(
                "[NativeFullscreen] AVKit willBegin scene=\(scene != nil) controllerPlayer=\(playerViewController.player != nil)"
            )
            self.setNativeFullScreenPresented(true, in: scene)
            if lease.phase == nil {
                lease.beginEntry(target: NativeFullscreenOrientationLease.fullscreenTargetOrientation(
                        presentationSize: playerViewController.player?.currentItem?.presentationSize ?? .zero,
                        currentInterfaceOrientation: scene?.effectiveGeometry.interfaceOrientation,
                        deviceOrientation: UIDevice.current.orientation),
                    entry: scene?.effectiveGeometry.interfaceOrientation ?? .portrait, scene: scene,
                    orientationController: fullscreenController)
            }
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated { applyWillBegin() }
        } else {
            Task { @MainActor in applyWillBegin() }
        }
        coordinator.animate(alongsideTransition: { _ in
            MainActor.assumeIsolated {
                fullscreenController.overrideUserInterfaceStyle = .dark
                fullscreenController.viewIfLoaded?.overrideUserInterfaceStyle = .dark
            }
        }) { context in
            guard !context.isCancelled else {
                self.dispatchIfCurrentNativeController(playerViewController) { player in
                    NativeFullscreenOrientationLease.shared.cancel()
                    player.isNativeFullScreenPresented = false
                }
                return }
            Task { @MainActor in NativeFullscreenOrientationLease.shared.beginFullscreenRotation() }
        }
    }
    nonisolated func playerViewController(_ playerViewController: AVPlayerViewController,
        willEndFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator) {
        dispatchIfCurrentNativeController(playerViewController) { player in
            print("[NativeFullscreen] AVKit willEnd")
            NativeFullscreenOrientationLease.shared.beginRestore()
            player.isNativeFullScreenPresented = false
        }
        coordinator.animate(alongsideTransition: nil) { context in
            if context.isCancelled {
                self.dispatchIfCurrentNativeController(playerViewController) { player in
                    NativeFullscreenOrientationLease.shared.restoreFullscreenAfterCancelledExit(
                        scene: playerViewController.viewIfLoaded?.window?.windowScene,
                        orientationController: playerViewController
                    )
                    player.isNativeFullScreenPresented = true
                }
                return
            }
            self.dispatchIfCurrentNativeController(playerViewController) { _ in
                NativeFullscreenOrientationLease.shared.finishRestoreIfNeeded()
            }
        }
    }
    nonisolated func playerViewControllerWillStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
        dispatchIfCurrentNativeController(playerViewController) { player in
            player.isNativePictureInPictureActive = true
            player.syncPictureInPictureState()
        }
    }
    nonisolated func playerViewControllerDidStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
        dispatchIfCurrentNativeController(playerViewController) { player in
            player.isNativePictureInPictureActive = true
            player.syncPictureInPictureState()
            (player.engine as? AVPlayerHLSBridgeEngine)?.setCurrentPiPForwardBufferActive(true)
        }
    }
    nonisolated func playerViewControllerWillStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
        dispatchIfCurrentNativeController(playerViewController) { $0.handlePictureInPictureWillStop() }
    }
    nonisolated func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
        dispatchIfCurrentNativeController(playerViewController) {
            $0.handlePictureInPictureDidStop(isNativeController: true)
        }
    }
    nonisolated func playerViewController(_ playerViewController: AVPlayerViewController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        let completion = PictureInPictureRestoreCompletion(completionHandler)
        Task { @MainActor [weak self] in
            guard let self, !self.isTerminated, self.nativePlaybackController === playerViewController else {
                completion(false)
                return }
            completion(await self.restoreUserInterfaceAfterPictureInPictureStopIfNeeded())
        }
    }
    nonisolated func playerViewController(
        _ playerViewController: AVPlayerViewController, failedToStartPictureInPictureWithError error: Error) {
        dispatchIfCurrentNativeController(playerViewController) { player in
            player.isNativePictureInPictureActive = false
            player.syncPictureInPictureState()
            player.errorMessage = "画中画启动失败：\(error.localizedDescription)"
        }
    }
}

nonisolated enum PlayerPlaybackPollingPolicy {
    static func refreshInterval(
        isUserSeeking: Bool, isTransitional: Bool, hasActiveSponsorBlock: Bool, isActivelyPlaying: Bool,
        playbackRate: Double, isPowerConstrained: Bool, isAppInBackground: Bool = false
    ) -> TimeInterval {
        if isUserSeeking { return 0.04 }
        if isAppInBackground {
            return hasActiveSponsorBlock ? 5.0 : 8.0
        }
        if isTransitional { return 0.35 }
        if hasActiveSponsorBlock { return 0.5 }
        if isActivelyPlaying {
            if playbackRate > 1.15 { return 0.9 }
            return isPowerConstrained ? 1.5 : 1.2
        }
        return isPowerConstrained ? 8.0 : 5.0
    }
    static func timerTolerance(for interval: TimeInterval) -> TimeInterval {
        if interval <= 0.05 { return 0.01 }
        return min(0.8, max(0.05, interval * 0.25))
    }
}
