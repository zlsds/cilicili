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
        registeredPlayers[ObjectIdentifier(player)] = nil
        if activePlayer === player {
            activePlayer = nil
            activeGeneration = UUID()
            refreshDisplayWake()
        }
        cleanupRegisteredPlayers()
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
        activePlayer = nil
        activeGeneration = UUID()
        refreshDisplayWake()
        players.forEach { $0.stop(reason: .navigation) }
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
    private func cleanupRegisteredPlayers() { registeredPlayers = registeredPlayers.filter { $0.value.player != nil } }
}

private struct WeakPlayerReference {
    weak var player: PlayerStateViewModel?
    init(_ player: PlayerStateViewModel) { self.player = player }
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
        guard let state = userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext,
            state.source == .system
        else { return .appInactive }
        if let reason = state.interruptionContext?.reason, reason != .default {
            return .outputLost
        }
        return .systemInterruption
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
    private var pendingDeactivation, pendingActivation, pendingGraceDeactivation: Task<Void, Never>?
    private var activePermit: PlaybackAudioSessionPermit?
    private(set) var activationEpoch: UInt64 = 0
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
                        Task { @MainActor [weak self] in
                            self?.handleSessionSignal(signal)
                        }
                    })
                observers.append(
                    center.addObserver(
                        forName: AVAudioSession.resumptionRecommendationNotification, object: nil, queue: .main
                    ) { [weak self] notification in
                        let signal = PlaybackAudioSessionEventDecoder.decodeResumptionRecommendation(
                            userInfo: notification.userInfo)
                        Task { @MainActor [weak self] in
                            self?.handleSessionSignal(signal)
                        }
                    })
            } else {
                observers.append(
                    center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) {
                        [weak self] notification in
                        guard let signal = PlaybackAudioSessionEventDecoder.decodeLegacyInterruption(
                            userInfo: notification.userInfo)
                        else { return }
                        Task { @MainActor [weak self] in
                            self?.handleSessionSignal(signal)
                        }
                    })
            }
            observers.append(
                center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) {
                    [weak self] notification in
                    guard let signal = PlaybackAudioSessionEventDecoder.decodeRouteChange(
                        userInfo: notification.userInfo)
                    else { return }
                    Task { @MainActor [weak self] in
                        self?.handleSessionSignal(signal)
                    }
                })
            observers.append(
                center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) {
                    [weak self] _ in
                    Task { @MainActor [weak self] in self?.invalidateActiveState() }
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
        case .systemInterruption, .appInactive, .outputLost:
            invalidateActiveState()
        case .recommendation:
            break
        }
    }
    func invalidateActiveState() {
        pendingGraceDeactivation?.cancel()
        pendingGraceDeactivation = nil
        activationEpoch &+= 1
        clearActivePermit()
    }
    func prewarmIfNeeded(when isCurrent: @escaping @MainActor () -> Bool = { true }) {
        guard asyncActivateOperation != nil, !isSessionActive, !isDeactivating, pendingActivation == nil else { return }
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
        activate(epoch: activationEpoch, force: force, when: isCurrent, completion: completion)
    }
    private func activate(epoch: UInt64, force: Bool, when isCurrent: @escaping @MainActor () -> Bool,
        completion: @escaping @MainActor (Bool) -> Void) {
        guard isCurrent() else { return }
        guard epoch == activationEpoch else { completion(false); return }
        if let graceTask = pendingGraceDeactivation {
            graceTask.cancel()
            pendingGraceDeactivation = nil
        }
        if let pendingDeactivation {
            Task {
                await pendingDeactivation.value
                activate(epoch: epoch, force: force, when: isCurrent, completion: completion)
            }
            return }
        if !force, isSessionActive {
            guard isCurrent() else { return }
            completion(true)
            return }
        func finish(_ succeeded: Bool) {
            guard isCurrent() else { return }
            guard epoch == activationEpoch, !isDeactivating, pendingGraceDeactivation == nil else {
                completion(false)
                return
            }
            if succeeded {
                if activePermit == nil { activePermit = PlaybackAudioSessionPermit() }
            } else {
                clearActivePermit()
            }
            completion(succeeded)
        }
        if let asyncActivateOperation {
            if let pendingActivation {
                Task {
                    await pendingActivation.value
                    activate(epoch: epoch, force: force, when: isCurrent, completion: completion)
                }
                return }
            guard isCurrent() else { return }
            let task = Task {
                guard isCurrent(), epoch == activationEpoch else {
                    pendingActivation = nil
                    if isCurrent() { completion(false) }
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
