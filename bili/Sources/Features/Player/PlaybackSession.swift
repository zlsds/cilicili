import AVFoundation
import AVKit
import Combine
import Foundation
import QuartzCore
import UIKit
import os

@MainActor final class AVPlayerLayoutCoordinator {
    static let shared = AVPlayerLayoutCoordinator()
    private init() {}
    func apply(playerLayer: AVPlayerLayer?, in containerView: UIView?, gravity: AVLayerVideoGravity) {
        guard let playerLayer, let containerView else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.videoGravity = gravity
        playerLayer.frame = containerView.bounds
        playerLayer.position = CGPoint(x: containerView.bounds.midX, y: containerView.bounds.midY)
        playerLayer.setNeedsLayout()
        playerLayer.setNeedsDisplay()
        playerLayer.layoutIfNeeded()
        CATransaction.commit()
    }
    func apply(playerController: AVPlayerViewController, in containerView: UIView, gravity: AVLayerVideoGravity) {
        apply(playerController: playerController, bounds: containerView.bounds, gravity: gravity)
    }
    func apply(playerController: AVPlayerViewController, bounds: CGRect, gravity: AVLayerVideoGravity) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        UIView.performWithoutAnimation {
            playerController.videoGravity = gravity
            playerController.view.frame = bounds
            playerController.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            playerController.view.setNeedsLayout()
        }
        CATransaction.commit()
    }
    func transition(
        to _: CGSize, coordinator: UIViewControllerTransitionCoordinator, layout: @escaping @MainActor () -> Void) {
        layout()
        coordinator.animate(alongsideTransition: { _ in Task { @MainActor in layout() } },
            completion: { _ in Task { @MainActor in layout() } })
    }
}

@MainActor final class ActivePlaybackCoordinator {
    static let shared = ActivePlaybackCoordinator()
    private weak var activePlayer: PlayerStateViewModel?
    private var registeredPlayers: [ObjectIdentifier: WeakPlayerReference] = [:]
    private var historyFlushHandlers: [ObjectIdentifier: WeakHistoryFlushHandler] = [:]
    private var activeGeneration = UUID()
    private var displayWakeLifecycleCancellables = Set<AnyCancellable>()
    private var isApplicationActiveForDisplayWake = UIApplication.shared.applicationState == .active
    private let deactivatingWakeScenes = NSHashTable<UIWindowScene>.weakObjects()

    private init() {
        let notifications = NotificationCenter.default
        notifications.publisher(for: UIApplication.willResignActiveNotification).sink { [weak self] _ in
            self?.isApplicationActiveForDisplayWake = false
            self?.refreshDisplayWake()
        }.store(in: &displayWakeLifecycleCancellables)
        notifications.publisher(for: UIApplication.didBecomeActiveNotification).sink { [weak self] _ in
            self?.isApplicationActiveForDisplayWake = true
            self?.refreshDisplayWake()
        }.store(in: &displayWakeLifecycleCancellables)
        notifications.publisher(for: UIScene.willDeactivateNotification).sink { [weak self] notification in
            guard let self, let scene = notification.object as? UIWindowScene else { return }
            self.deactivatingWakeScenes.add(scene)
            self.refreshDisplayWake()
        }.store(in: &displayWakeLifecycleCancellables)
        notifications.publisher(for: UIScene.didActivateNotification).sink { [weak self] notification in
            guard let self, let scene = notification.object as? UIWindowScene else { return }
            self.deactivatingWakeScenes.remove(scene)
            self.refreshDisplayWake()
        }.store(in: &displayWakeLifecycleCancellables)
    }

    func refreshDisplayWake() {
        let isForegroundSurface = activePlayerWindowScene.map {
            isApplicationActiveForDisplayWake && $0.activationState == .foregroundActive
                && !deactivatingWakeScenes.contains($0)
        } ?? false
        PlaybackDisplayWakeCoordinator.shared.updatePlayback(
            keepsAwake: activePlayer?.shouldKeepDisplayAwake(isForegroundSurface: isForegroundSurface) ?? false)
    }
    func register(_ player: PlayerStateViewModel) {
        cleanupRegisteredPlayers()
        registeredPlayers[ObjectIdentifier(player)] = WeakPlayerReference(player)
    }
    func unregister(_ player: PlayerStateViewModel) {
        let playerID = ObjectIdentifier(player)
        registeredPlayers[playerID] = nil
        historyFlushHandlers[playerID] = nil
        if activePlayer === player {
            activePlayer = nil
            activeGeneration = UUID()
            refreshDisplayWake()
        }
        cleanupRegisteredPlayers()
    }
    func registerHistoryFlushHandler(for player: PlayerStateViewModel, handler: @escaping @MainActor () -> Void) {
        cleanupRegisteredPlayers()
        historyFlushHandlers[ObjectIdentifier(player)] = WeakHistoryFlushHandler(player: player, handler: handler)
    }
    func unregisterHistoryFlushHandler(for player: PlayerStateViewModel) {
        historyFlushHandlers[ObjectIdentifier(player)] = nil
    }
    func flushActivePlaybackHistory() {
        cleanupRegisteredPlayers()
        guard let player = activePlayer, !player.isTerminated else { return }
        if let entryID = player.explicitOfflineProgressEntryID {
            if player.hasPresentedPlayback {
                OfflineVideoCacheStore.shared.saveExplicitLocalProgress(
                    entryID: entryID, bvid: player.metricsID,
                    videoURL: player.videoStreamURL, audioURL: player.audioStreamURL,
                    time: player.currentTime)
            }
            return
        }
        if player.saveReferenceHistoryProgress(player.currentTime, duration: player.duration, closing: true) {
            return
        }
        historyFlushHandlers[ObjectIdentifier(player)]?.handler()
    }
    @discardableResult func activate(_ player: PlayerStateViewModel) -> UUID {
        register(player)
        if let activePlayer, activePlayer !== player { activePlayer.pauseForNavigation() }
        activePlayer = player
        activeGeneration = UUID()
        refreshDisplayWake()
        return activeGeneration
    }
    func deactivate(_ player: PlayerStateViewModel) {
        guard activePlayer === player else { return }
        activePlayer = nil
        activeGeneration = UUID()
        refreshDisplayWake()
    }
    func stopActivePlayback() {
        let players = registeredPlayersIncludingActive()
        players.forEach { $0.stop(reason: .navigation) }
        activePlayer = nil
        activeGeneration = UUID()
        refreshDisplayWake()
        cleanupRegisteredPlayers()
    }
    func pauseActivePlaybackForNavigation() { activePlayer?.pauseForNavigation() }
    @discardableResult func pauseActivePlaybackForAppBackground(pausesActivePictureInPicture: Bool = false) -> Bool {
        cleanupRegisteredPlayers()
        return activePlayer?.pauseForAppBackground(pausesActivePictureInPicture: pausesActivePictureInPicture) ?? false
    }
    func restoreActivePlaybackForAppForeground() {
        cleanupRegisteredPlayers()
        activePlayer?.restoreVideoSurfaceForAppForegroundIfNeeded()
    }
    @discardableResult func resumeActivePlaybackAfterCancelledNavigation() -> Bool {
        activePlayer?.restoreAudioAfterCancelledNavigation() ?? false
    }
    func isActive(_ player: PlayerStateViewModel) -> Bool { activePlayer === player }
    func currentActivePlayer() -> PlayerStateViewModel? { activePlayer }
    var activePlayerWindowScene: UIWindowScene? { activePlayer?.surfaceHostWindowScene }
    private func registeredPlayersIncludingActive() -> [PlayerStateViewModel] {
        cleanupRegisteredPlayers()
        var players = registeredPlayers.values.compactMap(\.player)
        if let activePlayer, !players.contains(where: { $0 === activePlayer }) { players.append(activePlayer) }
        return players
    }
    private func cleanupRegisteredPlayers() {
        registeredPlayers = registeredPlayers.filter { $0.value.player != nil }
        historyFlushHandlers = historyFlushHandlers.filter { $0.value.player != nil }
    }
}

private struct WeakPlayerReference {
    weak var player: PlayerStateViewModel?
    init(_ player: PlayerStateViewModel) { self.player = player }
}

private struct WeakHistoryFlushHandler {
    weak var player: PlayerStateViewModel?
    let handler: @MainActor () -> Void
}

enum PlayerStopReason { case navigation, replacedByAnotherPlayer, deallocated }

enum PlaybackSessionPhase: Equatable { case idle, preparing, buffering, playing, paused, failed }

struct PlaybackSessionSnapshot: Equatable {
    var playerID: ObjectIdentifier?
    var phase: PlaybackSessionPhase
    var isSeekable, hasPresentedPlayback, isPictureInPictureActive: Bool
    static let idle = PlaybackSessionSnapshot(
        playerID: nil, phase: .idle, isSeekable: false, hasPresentedPlayback: false, isPictureInPictureActive: false)
}

@MainActor final class PlaybackSession: ObservableObject {
    @Published private(set) var activePlayer: PlayerStateViewModel?
    @Published private(set) var snapshot = PlaybackSessionSnapshot.idle
    private var stateCancellable: AnyCancellable?
    func replaceActivePlayer(with player: PlayerStateViewModel?) {
        if let activePlayer, let player, activePlayer === player { return }
        guard activePlayer != nil || player != nil else { return }
        stateCancellable = nil
        activePlayer = player
        guard let player else {
            publish(.idle)
            return }
        stateCancellable = Publishers.CombineLatest4(
            player.isPreparingPublisher, player.isPlayingPublisher, player.isBufferingPublisher, player.errorMessagePublisher).combineLatest(
            Publishers.CombineLatest3(
                player.isSeekablePublisher, player.hasPresentedPlaybackPublisher, player.isPictureInPictureActivePublisher)
        ).map { playback, presentation in
            Self.makeSnapshot(player: player, isPreparing: playback.0, isPlaying: playback.1, isBuffering: playback.2,
                errorMessage: playback.3, isSeekable: presentation.0, hasPresentedPlayback: presentation.1,
                isPictureInPictureActive: presentation.2)
        }.removeDuplicates().sink { [weak self] snapshot in self?.publish(snapshot) }
    }
    func detach() { replaceActivePlayer(with: nil) }
    func play() { activePlayer?.play() }
    func pause() { activePlayer?.pause() }
    @discardableResult func togglePlayback() -> Bool { activePlayer?.togglePlayback() ?? false }
    func seek(to progress: Double) { activePlayer?.seek(to: progress) }
    func stop(reason: PlayerStopReason = .navigation) { activePlayer?.stop(reason: reason) }
    private func publish(_ next: PlaybackSessionSnapshot) {
        if snapshot != next { snapshot = next }
    }
    private static func makeSnapshot(
        player: PlayerStateViewModel, isPreparing: Bool, isPlaying: Bool, isBuffering: Bool, errorMessage: String?,
        isSeekable: Bool, hasPresentedPlayback: Bool, isPictureInPictureActive: Bool) -> PlaybackSessionSnapshot {
        let phase: PlaybackSessionPhase = errorMessage?.isEmpty == false
            ? .failed : isPreparing ? .preparing : isBuffering ? .buffering : (isPlaying ? .playing : .paused)
        return PlaybackSessionSnapshot(playerID: ObjectIdentifier(player), phase: phase, isSeekable: isSeekable,
            hasPresentedPlayback: hasPresentedPlayback, isPictureInPictureActive: isPictureInPictureActive)
    }
}

/// Only the media item that was actually playing can consume the system's interruption resume recommendation once.
nonisolated struct PlaybackInterruptionIntent<Item: Equatable> {
    private(set) var source: Item?
    private(set) var rate: Float = 0
    private(set) var interrupted = false

    mutating func play(_ item: Item, rate: Float) {
        guard rate.isFinite, rate > 0 else {
            cancel()
            return
        }
        source = item
        self.rate = rate
        interrupted = false
    }

    mutating func interrupt(_ item: Item) {
        guard item == source else { return }
        interrupted = true
    }

    mutating func finish(_ item: Item, allowed: Bool) -> Float? {
        let result = (interrupted && item == source && allowed) ? rate : nil
        cancel()
        return result
    }

    mutating func cancel() {
        self = Self()
    }
}

extension PlaybackInterruptionIntent: Sendable where Item: Sendable {}

nonisolated enum PlaybackAudioSessionSignal: Equatable, Sendable {
    case systemInterruption
    case recommendation(Bool)
    case appInactive
    case unknownInactive
    case outputLost
}

nonisolated enum PlaybackAudioSessionEventDecoder {
    static func decodeLegacyInterruption(userInfo: [AnyHashable: Any]?) -> PlaybackAudioSessionSignal? {
        guard let code = userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber,
            let kind = AVAudioSession.InterruptionType(rawValue: code.uintValue)
        else { return nil }
        switch kind {
        case .began:
            if let reason = userInfo?[AVAudioSessionInterruptionReasonKey] as? NSNumber,
                reason.uintValue != AVAudioSession.InterruptionReason.default.rawValue
            {
                return .outputLost
            }
            return .systemInterruption
        case .ended:
            let flags = (userInfo?[AVAudioSessionInterruptionOptionKey] as? NSNumber)?.uintValue ?? 0
            return .recommendation(AVAudioSession.InterruptionOptions(rawValue: flags).contains(.shouldResume))
        @unknown default:
            return nil
        }
    }

    static func decodeRouteChange(userInfo: [AnyHashable: Any]?) -> PlaybackAudioSessionSignal? {
        guard let rawReason = userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber,
            rawReason.uintValue == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
        else { return nil }
        return .outputLost
    }

    @available(iOS 27, *)
    static func decodeDidBecomeInactive(userInfo: [AnyHashable: Any]?) -> PlaybackAudioSessionSignal {
        guard let state = userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
        else { return .unknownInactive }
        switch state.source {
        case .app: return .appInactive
        case .system:
            if let reason = state.interruptionContext?.reason, reason != .default { return .outputLost }
            return .systemInterruption
        @unknown default: return .unknownInactive
        }
    }

    @available(iOS 27, *)
    static func decodeResumptionRecommendation(userInfo: [AnyHashable: Any]?) -> PlaybackAudioSessionSignal {
        let advice = userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext
        return .recommendation(advice?.recommendation == .shouldResume)
    }
}

/// A grant can cross to mpv's serial queue without crossing back to the main actor.
nonisolated final class PlaybackAudioSessionPermit: Sendable {
    private let valid = OSAllocatedUnfairLock(initialState: true)
    var isValid: Bool { valid.withLock { $0 } }
    fileprivate func revoke() { valid.withLock { $0 = false } }
    /// Only a non-blocking native submission may run under this lock.
    func submitIfValid(_ submit: () -> Int32) -> Int32? {
        valid.withLockUnchecked { isValid in
            guard isValid else { return nil }
            return submit()
        }
    }
}

/// Unified audio-session eligibility policy shared by AVPlayer and MPV engines.
/// Ensures silent standby prewarm, suppressed audio, stopped/terminated players,
/// and non-active coordinator owners never prewarm or steal process-wide audio focus.
nonisolated struct PlaybackAudioSessionEligibility: Equatable, Sendable {
    let isStopped: Bool
    let isStandbyPrewarm: Bool
    let isTemporaryAudioSuppressed: Bool
    let isViewModelTerminated: Bool
    let isCoordinatorActive: Bool
    let hasPlaybackContext: Bool
    let wantsPlayback: Bool

    var canPrewarm: Bool {
        !isStopped
            && !isStandbyPrewarm
            && !isTemporaryAudioSuppressed
            && !isViewModelTerminated
            && isCoordinatorActive
            && hasPlaybackContext
    }

    var canActivateForPlayback: Bool {
        canPrewarm && wantsPlayback
    }
}

nonisolated enum PlaybackAudioActivationInvalidation: String, Sendable {
    case systemInterruption, outputLost, unknownInactive, unownedAppInactive, mediaReset, explicit, unknown
}
nonisolated enum PlaybackAudioActivationOutcome: Equatable, Sendable {
    case active
    case systemFailure
    case staleOwnedDeactivation
    case staleExternal(PlaybackAudioActivationInvalidation)
    var succeeded: Bool { self == .active }
    var diagnosticValue: String {
        switch self {
        case .active: "active"
        case .systemFailure: "systemFailure"
        case .staleOwnedDeactivation: "staleOwnedDeactivation"
        case .staleExternal(let reason): "staleExternal:\(reason.rawValue)"
        }
    }
    func allowsSingleRetry(mayRetry: Bool, originalEpoch: UInt64, currentEpoch: UInt64) -> Bool {
        guard mayRetry else { return false }
        switch self {
        case .systemFailure: return originalEpoch == currentEpoch
        case .staleOwnedDeactivation: return true
        default: return false
        }
    }
}

/// AVAudioSession is process-wide: a new player must wait for the old player's
/// deactivation before activating. Only the blocking system call leaves MainActor.
@MainActor final class PlaybackAudioSession {
    static let shared = PlaybackAudioSession(
        usesBackgroundActivation: true,
        deactivationGraceNanoseconds: 400_000_000)
    private static let systemAudioSessionQueue = DispatchQueue(
        label: "cc.bili.playback-audio-session", qos: .userInitiated)
    private let deactivateOperation: @Sendable () -> Bool
    private let activateOperation: (@MainActor () -> Bool)?
    private let asyncActivateOperation: (@Sendable () -> Bool)?
    private let deactivationGraceNanoseconds: UInt64
    private static let ownedDeactivationTrailingCoalesceWindowSeconds: TimeInterval = 0.35
    private var pendingDeactivation, pendingActivation, pendingGraceDeactivation: Task<Void, Never>?
    private var activePermit: PlaybackAudioSessionPermit?
    private(set) var activationEpoch: UInt64 = 0
    // A later owned deactivation must not erase any external invalidation.
    private(set) var externalInvalidationEpoch: UInt64 = 0
    private var lastExternalInvalidation: PlaybackAudioActivationInvalidation = .unknown
    private var ownedDeactivationEpoch: UInt64 = 0
    private var coalescedOwnedDeactivationEpoch: UInt64 = 0
    private var lastOwnedDeactivationCompletedAt: CFTimeInterval?
    private var isSessionActive: Bool { activePermit != nil }
    var playbackPermit: PlaybackAudioSessionPermit? { isActiveForPlayback ? activePermit : nil }
    private func clearActivePermit() {
        activePermit?.revoke()
        activePermit = nil
    }
    private nonisolated(unsafe) var notificationObservers: [NSObjectProtocol] = []
    var isDeactivating: Bool { pendingDeactivation != nil }
    var isActiveForPlayback: Bool { isSessionActive && pendingDeactivation == nil && pendingGraceDeactivation == nil }
    private nonisolated static func defaultDeactivate() -> Bool {
        (try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])) != nil
    }
    private nonisolated static func defaultActivate() -> Bool {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)
            return true
        } catch {
            let failure = error as NSError
            // No localizedDescription, device names, userInfo or identifiers.
            let domain = failure.domain.filter { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
            PlayerMetricsLog.diagnostic("mpvAudioSessionSystemActivateV1 succeeded=0 errorDomain=\(String(domain.prefix(80))) errorCode=\(failure.code)")
            return false
        }
    }
    init(deactivate: @escaping @Sendable () -> Bool = PlaybackAudioSession.defaultDeactivate,
        activate: @escaping @MainActor () -> Bool = { PlaybackAudioSession.defaultActivate() },
        deactivationGraceNanoseconds: UInt64 = 0) {
        deactivateOperation = deactivate
        activateOperation = activate
        asyncActivateOperation = nil
        self.deactivationGraceNanoseconds = deactivationGraceNanoseconds
    }
    init(usesBackgroundActivation: Bool,
        deactivate: @escaping @Sendable () -> Bool = PlaybackAudioSession.defaultDeactivate,
        asyncActivate: @escaping @Sendable () -> Bool = PlaybackAudioSession.defaultActivate,
        deactivationGraceNanoseconds: UInt64 = 0) {
        deactivateOperation = deactivate
        self.deactivationGraceNanoseconds = deactivationGraceNanoseconds
        if usesBackgroundActivation {
            activateOperation = nil
            asyncActivateOperation = asyncActivate
            let center = NotificationCenter.default
            var observers: [NSObjectProtocol] = []
            if #available(iOS 27, *) {
                observers.append(
                    center.addObserver(forName: AVAudioSession.didBecomeInactiveNotification, object: nil, queue: .main) {
                        [weak self] notification in
                        let signal = PlaybackAudioSessionEventDecoder.decodeDidBecomeInactive(
                            userInfo: notification.userInfo)
                        // Already delivered on .main: do not reorder an old app
                        // deactivation behind the next activation with another hop.
                        MainActor.assumeIsolated { self?.handleSessionSignal(signal) }
                    })
                observers.append(
                    center.addObserver(
                        forName: AVAudioSession.resumptionRecommendationNotification, object: nil, queue: .main
                    ) { [weak self] notification in
                        let signal = PlaybackAudioSessionEventDecoder.decodeResumptionRecommendation(
                            userInfo: notification.userInfo)
                        MainActor.assumeIsolated { self?.handleSessionSignal(signal) }
                    })
            } else {
                observers.append(
                    center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) {
                        [weak self] notification in
                        guard let signal = PlaybackAudioSessionEventDecoder.decodeLegacyInterruption(
                            userInfo: notification.userInfo)
                        else { return }
                        MainActor.assumeIsolated { self?.handleSessionSignal(signal) }
                    })
            }
            observers.append(
                center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) {
                    [weak self] notification in
                    let reason = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue
                    PlayerMetricsLog.diagnostic("audioSessionRouteV1 reason=\(reason.map(String.init) ?? "unknown")")
                    guard let signal = PlaybackAudioSessionEventDecoder.decodeRouteChange(
                        userInfo: notification.userInfo)
                    else { return }
                    MainActor.assumeIsolated { self?.handleSessionSignal(signal) }
                })
            observers.append(
                center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) {
                    [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        PlayerMetricsLog.recordReleaseTerminalDiagnostic(
                            event: "audioMediaServicesReset",
                            metricsID: "audioSession",
                            message: "reason=mediaServicesWereReset wasActive=\(self.isSessionActive ? 1 : 0) epoch=\(self.activationEpoch)")
                        self.invalidateActiveState(reason: .mediaReset)
                    }
                })
            if deactivationGraceNanoseconds > 0 {
                observers.append(
                    center.addObserver(
                        forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
                    ) { [weak self] _ in
                        Task { @MainActor [weak self] in self?.flushPendingGraceDeactivationImmediately() }
                    })
            }
            notificationObservers = observers
        } else {
            activateOperation = { asyncActivate() }
            asyncActivateOperation = nil
        }
    }
    deinit { for observer in notificationObservers { NotificationCenter.default.removeObserver(observer) } }
    private func handleSessionSignal(_ signal: PlaybackAudioSessionSignal) {
        switch signal {
        case .appInactive:
            // The pending owned deactivation already revoked the permit and
            // epoch. A new activation cannot start before that operation drains.
            // An unowned/delayed app signal after it drains remains unsafe.
            if pendingDeactivation != nil, !isSessionActive {
                coalescedOwnedDeactivationEpoch = ownedDeactivationEpoch
                PlayerMetricsLog.diagnostic("audioSessionSignalV1 reason=appInactive coalesced=1 epoch=\(activationEpoch)")
            } else if let graceTask = pendingGraceDeactivation {
                graceTask.cancel()
                pendingGraceDeactivation = nil
                ownedDeactivationEpoch &+= 1
                coalescedOwnedDeactivationEpoch = ownedDeactivationEpoch
                lastOwnedDeactivationCompletedAt = CACurrentMediaTime()
                clearActivePermit()
                PlayerMetricsLog.diagnostic("audioSessionSignalV1 reason=appInactive coalesced=1 epoch=\(activationEpoch)")
            } else if !isSessionActive,
                      ownedDeactivationEpoch > 0,
                      let completedAt = lastOwnedDeactivationCompletedAt,
                      CACurrentMediaTime() - completedAt <= Self.ownedDeactivationTrailingCoalesceWindowSeconds {
                coalescedOwnedDeactivationEpoch = ownedDeactivationEpoch
                PlayerMetricsLog.diagnostic("audioSessionSignalV1 reason=appInactive coalesced=1 trailingOwned=1 epoch=\(activationEpoch)")
            } else { invalidateActiveState(reason: .unownedAppInactive) }
        case .systemInterruption: invalidateActiveState(reason: .systemInterruption)
        case .outputLost: invalidateActiveState(reason: .outputLost)
        case .unknownInactive: invalidateActiveState(reason: .unknownInactive)
        case .recommendation(let resume):
            PlayerMetricsLog.diagnostic("audioSessionSignalV1 reason=recommendation resume=\(resume) epoch=\(activationEpoch)")
        }
    }
    #if DEBUG
        func debugHandleSessionSignalForTest(_ signal: PlaybackAudioSessionSignal) { handleSessionSignal(signal) }
    #endif
    func invalidateActiveState(reason: PlaybackAudioActivationInvalidation = .explicit) {
        pendingGraceDeactivation?.cancel()
        pendingGraceDeactivation = nil
        lastOwnedDeactivationCompletedAt = nil
        activationEpoch &+= 1
        externalInvalidationEpoch &+= 1
        lastExternalInvalidation = reason
        clearActivePermit()
        PlayerMetricsLog.diagnostic("audioSessionSignalV1 reason=\(reason.rawValue) coalesced=0 epoch=\(activationEpoch) externalEpoch=\(externalInvalidationEpoch)")
    }
    nonisolated static func shouldPrewarmForForegroundVideoOpen(
        wantsPlayback: Bool,
        isAppActive: Bool,
        isRunningUnitTests: Bool = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil,
        hasOtherActivePlayback: Bool = false
    ) -> Bool {
        wantsPlayback && isAppActive && !isRunningUnitTests && !hasOtherActivePlayback
    }

    func prewarmIfNeeded(when isCurrent: @escaping @MainActor () -> Bool = { true }) {
        guard asyncActivateOperation != nil, !isActiveForPlayback, pendingActivation == nil else { return }
        guard isCurrent() else { return }
        activate(when: isCurrent, completion: { _ in })
    }
    private func flushPendingGraceDeactivationImmediately() {
        guard let graceTask = pendingGraceDeactivation else { return }
        graceTask.cancel()
        pendingGraceDeactivation = nil
        performSystemDeactivation(completion: { _, _ in })
    }
    private func performSystemDeactivation(completion: @escaping @MainActor (Double, Bool) -> Void) {
        guard pendingDeactivation == nil else { return }
        activationEpoch &+= 1
        ownedDeactivationEpoch &+= 1
        let myOwnedDeactivationEpoch = ownedDeactivationEpoch
        lastOwnedDeactivationCompletedAt = nil
        clearActivePermit()
        let operation = deactivateOperation
        pendingDeactivation = Task {
            let result: (Double, Bool) = await withCheckedContinuation { continuation in
                Self.systemAudioSessionQueue.async {
                    let startedAt = CACurrentMediaTime()
                    let succeeded = operation()
                    continuation.resume(returning: ((CACurrentMediaTime() - startedAt) * 1_000, succeeded))
                }
            }
            pendingDeactivation = nil
            if result.1, ownedDeactivationEpoch == myOwnedDeactivationEpoch {
                lastOwnedDeactivationCompletedAt = CACurrentMediaTime()
            }
            completion(result.0, result.1)
        }
    }
    func deactivate(
        immediate: Bool = false,
        completion: @escaping @MainActor (Double, Bool) -> Void
    ) {
        let shouldDeactivateImmediately =
            immediate
            || deactivationGraceNanoseconds == 0
            || UIApplication.shared.applicationState == .background
        if shouldDeactivateImmediately {
            pendingGraceDeactivation?.cancel()
            pendingGraceDeactivation = nil
            performSystemDeactivation(completion: completion)
            return
        }
        guard pendingDeactivation == nil, pendingGraceDeactivation == nil else { return }
        // Preserve the foreground handoff optimization, but revoke already-issued queue
        // grants and attempts. A new eligible play can reclaim the still-active session.
        activationEpoch &+= 1
        if let previous = activePermit {
            previous.revoke()
            activePermit = PlaybackAudioSessionPermit()
        }
        let graceNanoseconds = deactivationGraceNanoseconds
        pendingGraceDeactivation = Task { [weak self] in
            try? await Task.sleep(nanoseconds: graceNanoseconds)
            guard !Task.isCancelled, let self else { return }
            self.pendingGraceDeactivation = nil
            self.performSystemDeactivation(completion: completion)
        }
    }
    func activate(force: Bool = false, when isCurrent: @escaping @MainActor () -> Bool,
        completion: @escaping @MainActor (Bool) -> Void) {
        activateDetailed(force: force, when: isCurrent, completion: { completion($0.succeeded) })
    }
    func activateDetailed(force: Bool = false, when isCurrent: @escaping @MainActor () -> Bool,
        completion: @escaping @MainActor (PlaybackAudioActivationOutcome) -> Void) {
        activate(epoch: activationEpoch, externalEpoch: externalInvalidationEpoch, force: force,
            when: isCurrent, completion: completion)
    }
    private func invalidatedOutcome(epoch: UInt64, externalEpoch: UInt64) -> PlaybackAudioActivationOutcome {
        if externalEpoch != externalInvalidationEpoch { return .staleExternal(lastExternalInvalidation) }
        if epoch != activationEpoch { return .staleOwnedDeactivation }
        return .staleExternal(.unknown)
    }
    private func activate(epoch: UInt64, externalEpoch: UInt64, force: Bool,
        when isCurrent: @escaping @MainActor () -> Bool,
        completion: @escaping @MainActor (PlaybackAudioActivationOutcome) -> Void) {
        func finishInvalidated() {
            let outcome = invalidatedOutcome(epoch: epoch, externalEpoch: externalEpoch)
            PlayerMetricsLog.diagnostic("audioActivationOutcomeV1 outcome=\(outcome.diagnosticValue) admittedEpoch=\(epoch) currentEpoch=\(activationEpoch) admittedExternalEpoch=\(externalEpoch) currentExternalEpoch=\(externalInvalidationEpoch)")
            completion(outcome)
        }
        guard isCurrent() else { return }
        guard epoch == activationEpoch else { finishInvalidated(); return }
        if let graceTask = pendingGraceDeactivation {
            graceTask.cancel()
            pendingGraceDeactivation = nil
        }
        if let pendingDeactivation {
            Task {
                await pendingDeactivation.value
                activate(epoch: epoch, externalEpoch: externalEpoch, force: force, when: isCurrent, completion: completion)
            }
            return }
        if !force, isSessionActive {
            guard isCurrent() else { return }
            completion(.active)
            return }
        func finish(_ succeeded: Bool) {
            guard isCurrent() else { return }
            guard epoch == activationEpoch, !isDeactivating, pendingGraceDeactivation == nil else {
                finishInvalidated()
                return
            }
            if succeeded {
                lastOwnedDeactivationCompletedAt = nil
                if activePermit == nil { activePermit = PlaybackAudioSessionPermit() }
            } else {
                clearActivePermit()
            }
            completion(succeeded ? .active : .systemFailure)
        }
        if let asyncActivateOperation {
            if let pendingActivation {
                Task {
                    await pendingActivation.value
                    activate(epoch: epoch, externalEpoch: externalEpoch, force: force, when: isCurrent, completion: completion)
                }
                return }
            guard isCurrent() else { return }
            let task = Task {
                guard isCurrent(), epoch == activationEpoch else {
                    pendingActivation = nil
                    if isCurrent() { finishInvalidated() }
                    return
                }
                let succeeded: Bool = await withCheckedContinuation { continuation in
                    Self.systemAudioSessionQueue.async { continuation.resume(returning: asyncActivateOperation()) }
                }
                pendingActivation = nil
                finish(succeeded)
            }
            pendingActivation = task
            return }
        guard isCurrent() else { return }
        let succeeded = activateOperation?() ?? false
        finish(succeeded)
    }
}
