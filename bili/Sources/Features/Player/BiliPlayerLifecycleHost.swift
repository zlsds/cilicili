import AVFoundation
import Combine
import Foundation
import OSLog
import SwiftUI
import UIKit

@MainActor protocol PlayerSurfaceHosting: AnyObject {
    var surfaceView: UIView { get }
    var isRotationChromePrewarmed: Bool { get }
    func attach(to parent: UIViewController)
    func setPlayerViewModel(_ playerViewModel: PlayerStateViewModel)
    func setVideoGravity(_ gravity: AVLayerVideoGravity)
    func setVideoAspectRatio(_ aspectRatio: CGFloat)
    func setLandscape(_ landscape: Bool)
    func setPortraitFullscreen(_ active: Bool)
    func setBareSurfaceTransitionActive(_ active: Bool, retainsChromeTree: Bool)
    func requestPlaybackControlsHideForRotation()
    func prewarmRotationChrome()
    func cancelRotationChromePrewarm()
    func refreshLayoutImmediately()
    func tearDown()
}

extension PlayerSurfaceHosting {
    var isRotationChromePrewarmed: Bool { false }
    func requestPlaybackControlsHideForRotation() {}
    func tearDown() {}
}

struct PlayerSurfaceLayout {
    var frame: CGRect
    var videoAspectRatio: CGFloat
    var videoGravity: AVLayerVideoGravity
    var usesLandscapeChrome, usesPortraitFullscreen, isTransitioning: Bool
}

struct PlayerSurfaceSnapshot: Equatable {
    var isPlaying = false
    var canSeek = false
    var duration: TimeInterval?
    var isPreparing = true
    var isBuffering = false
    var isUserSeeking = false
    var loadingProgress = 0.08
    var errorMessage: String?
    var hasPresentedPlayback = false
    var isCurrentPlaybackSurfaceReady = false
    var isPictureInPictureSupported = false
    var isPictureInPictureActive = false
    var isExternalPlaybackActive = false
    var isPlaybackEnded = false
    var clockDuration: TimeInterval?
    var usesNativePlaybackControls = false
    var showsExplicitPlaybackStartControl = false
    var recentSponsorBlockSkipNotice: SponsorBlockSkipNotice? = nil
    @MainActor init(viewModel: PlayerStateViewModel? = nil) {
        guard let viewModel else { return }
        isPlaying = viewModel.isPlaying
        canSeek = viewModel.canSeek
        duration = viewModel.duration
        isPreparing = viewModel.isPreparing
        isBuffering = viewModel.isBuffering
        isUserSeeking = viewModel.isUserSeeking
        loadingProgress = viewModel.loadingProgress
        errorMessage = viewModel.errorMessage
        hasPresentedPlayback = viewModel.hasPresentedPlayback
        isCurrentPlaybackSurfaceReady = viewModel.isCurrentPlaybackSurfaceReadyForDisplay
        isPictureInPictureSupported = viewModel.isPictureInPictureSupported
        isPictureInPictureActive = viewModel.isPictureInPictureActive
        isExternalPlaybackActive = viewModel.isExternalPlaybackActive
        isPlaybackEnded = viewModel.playbackPhase == .ended
        clockDuration = viewModel.playbackClock.duration
        usesNativePlaybackControls = viewModel.usesNativePlaybackControls
        showsExplicitPlaybackStartControl = viewModel.showsExplicitPlaybackStartControl
        recentSponsorBlockSkipNotice = viewModel.recentSponsorBlockSkipNotice
    }
}

@MainActor final class PlayerSurfaceStateModel: ObservableObject {
    @Published private(set) var snapshot: PlayerSurfaceSnapshot
    private weak var viewModel: PlayerStateViewModel?
    private var cancellables = Set<AnyCancellable>()
    private var snapshotRefreshTask: Task<Void, Never>?
    private var snapshotRefreshGeneration = 0
    init(viewModel: PlayerStateViewModel? = nil) { snapshot = PlayerSurfaceSnapshot(viewModel: viewModel) }
    var isPlaying: Bool { snapshot.isPlaying }
    var canSeek: Bool { snapshot.canSeek }
    var duration: TimeInterval? { snapshot.duration }
    var isPreparing: Bool { snapshot.isPreparing }
    var isBuffering: Bool { snapshot.isBuffering }
    var isUserSeeking: Bool { snapshot.isUserSeeking }
    var loadingProgress: Double { snapshot.loadingProgress }
    var errorMessage: String? { snapshot.errorMessage }
    var hasPresentedPlayback: Bool { snapshot.hasPresentedPlayback }
    var isCurrentPlaybackSurfaceReady: Bool { snapshot.isCurrentPlaybackSurfaceReady }
    var isPictureInPictureSupported: Bool { snapshot.isPictureInPictureSupported }
    var isPictureInPictureActive: Bool { snapshot.isPictureInPictureActive }
    var usesNativePlaybackControls: Bool { snapshot.usesNativePlaybackControls }
    var showsExplicitPlaybackStartControl: Bool { snapshot.showsExplicitPlaybackStartControl }
    var recentSponsorBlockSkipNotice: SponsorBlockSkipNotice? { snapshot.recentSponsorBlockSkipNotice }
    func bind(viewModel: PlayerStateViewModel) {
        guard self.viewModel !== viewModel else {
            refreshSnapshot(from: viewModel)
            return }
        snapshotRefreshTask?.cancel()
        snapshotRefreshTask = nil
        snapshotRefreshGeneration += 1
        cancellables.removeAll()
        self.viewModel = viewModel
        refreshSnapshot(from: viewModel)
        func observe<P: Publisher>(_ pub: P) where P.Output: Equatable, P.Failure == Never {
            pub.removeDuplicates().sink { [weak self] _ in self?.scheduleSnapshotRefresh() }.store(in: &cancellables)
        }
        observe(viewModel.isPlayingPublisher)
        observe(viewModel.isSeekablePublisher)
        observe(viewModel.durationPublisher)
        observe(viewModel.isAwaitingInitialManualPlaybackPublisher)
        observe(viewModel.isAwaitingRelatedVideoReturnPlaybackPublisher)
        observe(viewModel.isPreparingPublisher)
        observe(viewModel.isBufferingPublisher)
        observe(viewModel.isUserSeekingPublisher)
        observe(viewModel.errorMessagePublisher)
        observe(viewModel.hasPresentedPlaybackPublisher)
        observe(viewModel.isCurrentPlaybackSurfaceReadyForDisplayPublisher)
        observe(viewModel.isPictureInPictureActivePublisher)
        observe(viewModel.isPictureInPictureEnabledPublisher)
        observe(viewModel.isExternalPlaybackActivePublishedPublisher)
        observe(viewModel.playbackClock.$duration)
        viewModel.playbackPhasePublisher.map { $0 == .ended }.removeDuplicates()
            .sink { [weak self] _ in self?.scheduleSnapshotRefresh() }.store(in: &cancellables)
        observe(viewModel.recentSponsorBlockSkipNoticePublisher)
        viewModel.loadingProgressPublisher.removeDuplicates { abs($0 - $1) < 0.01 }
            .sink { [weak self] _ in self?.scheduleSnapshotRefresh() }.store(in: &cancellables)
    }
    private func scheduleSnapshotRefresh() {
        guard snapshotRefreshTask == nil else { return }
        snapshotRefreshGeneration += 1
        let generation = snapshotRefreshGeneration
        snapshotRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 16_000_000)
            guard let self, !Task.isCancelled, self.snapshotRefreshGeneration == generation else { return }
            self.snapshotRefreshTask = nil
            if let viewModel = self.viewModel { self.refreshSnapshot(from: viewModel) }
        }
    }
    private func refreshSnapshot(from viewModel: PlayerStateViewModel) {
        let nextSnapshot = PlayerSurfaceSnapshot(viewModel: viewModel)
        if snapshot != nextSnapshot { snapshot = nextSnapshot }
    }
    deinit { snapshotRefreshTask?.cancel() }
}

@MainActor final class PlayerPlaybackControlsVisibilityModel: ObservableObject {
    enum Mode: Equatable { case automatic, pinned, tapToReveal }
    private var mode: Mode = .automatic
    nonisolated static let showAnimation: Animation = .easeOut(duration: 0.14)
    nonisolated static let hideAnimation: Animation = .easeOut(duration: 0.14)
    private static let hideRemovalDelayNanoseconds: UInt64 = 180_000_000
    /// Defers a state change that removes the tapped control until the current touch finishes,
    /// avoiding detached gesture recognizers stuck in `.possible`.
    static func afterTouch(_ change: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async(execute: change)
    }
    @Published var isVisible = true
    @Published private(set) var opacity = 1.0
    @Published private(set) var acceptsHitTesting = true
    private var isAutoHideSuspended = false
    /// Tracks an explicit user tap-to-hide while in `.pinned` mode so passive callbacks don't immediately re-reveal.
    private var isUserHiddenInPinnedMode = false
    /// The portrait player's expanded title: the controls stay while it is being read.
    private var isReadingHoldActive = false
    private var isSeekUndoHoldActive = false
    private var autoHideTask, hideCompletionTask: Task<Void, Never>?
    /// The portrait feed reuses the same player surface when entering and leaving fullscreen.
    /// Set all three groups together, including their hit targets, and cancel work from the previous mode.
    func setMode(_ next: Mode) {
        guard mode != next else { return }
        mode = next
        isUserHiddenInPinnedMode = false
        if next == .pinned {
            cancelAutoHide()
            show(scheduleAutoHide: false, animated: false, showsPlaybackControls: true)
        } else {
            hide(animated: false)
        }
    }
    func syncSecondaryControlsPresentation(_ isPresented: Bool, showsPlaybackControls: Bool, isLayoutTransitioning: Bool
    ) {
        isAutoHideSuspended = isPresented
        if isPresented {
            cancelAutoHide()
            show(scheduleAutoHide: false, showsPlaybackControls: showsPlaybackControls)
        } else {
            scheduleAutoHide(showsPlaybackControls: showsPlaybackControls, isLayoutTransitioning: isLayoutTransitioning)
        }
    }
    /// Holds the controls while an expanded title is read; releasing it restarts the usual timer.
    func setReadingHold(_ isHeld: Bool, showsPlaybackControls: Bool) {
        guard isReadingHoldActive != isHeld else { return }
        isReadingHoldActive = isHeld
        if isHeld {
            cancelAutoHide()
        } else {
            scheduleAutoHide(showsPlaybackControls: showsPlaybackControls, isLayoutTransitioning: false)
        }
    }
    var isReadingHeld: Bool { isReadingHoldActive }
    func setSeekUndoHold(_ held: Bool, showsPlaybackControls: Bool, isLayoutTransitioning: Bool) {
        guard isSeekUndoHoldActive != held else { return }
        isSeekUndoHoldActive = held
        if held { cancelAutoHide() }
        else { scheduleAutoHide(showsPlaybackControls: showsPlaybackControls, isLayoutTransitioning: isLayoutTransitioning) }
    }
    /// A committed, user-initiated seek may reveal the same undo prompt even
    /// when the preceding drag began with the controls hidden.
    func showForSeekUndo(showsPlaybackControls: Bool, isLayoutTransitioning: Bool) {
        guard showsPlaybackControls, !isLayoutTransitioning else { return }
        // A mounted undo view owns the hold and releases it on expiry.
        // Keep ordinary auto-hide as a fallback if presentation is suppressed.
        show(scheduleAutoHide: true, showsPlaybackControls: showsPlaybackControls, fromTap: true)
    }
    func showAndSchedule(showsPlaybackControls: Bool, isLayoutTransitioning: Bool) {
        show(scheduleAutoHide: true, animated: !isLayoutTransitioning, showsPlaybackControls: showsPlaybackControls,
            isLayoutTransitioning: isLayoutTransitioning)
    }
    func markInteraction(keepsVisible: Bool = false, showsPlaybackControls: Bool, isLayoutTransitioning: Bool) {
        show(scheduleAutoHide: !keepsVisible, animated: !isLayoutTransitioning,
            showsPlaybackControls: showsPlaybackControls, isLayoutTransitioning: isLayoutTransitioning)
        if keepsVisible { cancelAutoHide() }
    }
    func hideForRotation() { hide(animated: false) }
    func toggle(showsPlaybackControls: Bool, isLayoutTransitioning: Bool) {
        guard showsPlaybackControls else { return }
        if isVisible, opacity > 0.5 {
            if mode == .pinned { isUserHiddenInPinnedMode = true }
            hide(animated: true, force: true)
        } else {
            isUserHiddenInPinnedMode = false
            show(scheduleAutoHide: mode != .pinned, animated: !isLayoutTransitioning,
                showsPlaybackControls: showsPlaybackControls, isLayoutTransitioning: isLayoutTransitioning,
                fromTap: true)
        }
    }
    func hide(animated: Bool, force: Bool = false) {
        guard force || mode != .pinned else { return }
        cancelAutoHide()
        hideCompletionTask?.cancel()
        hideCompletionTask = nil
        if animated && !UIAccessibility.isReduceMotionEnabled {
            if !isVisible && opacity == 0 {
                if acceptsHitTesting {
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { self.acceptsHitTesting = false }
                }
                return
            }
            withAnimation(Self.hideAnimation) {
                self.isVisible = true
                self.acceptsHitTesting = false
                self.opacity = 0
            }
            hideCompletionTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: Self.hideRemovalDelayNanoseconds)
                guard let self, !Task.isCancelled else { return }
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    self.isVisible = false
                    self.acceptsHitTesting = false
                }
                self.hideCompletionTask = nil
            }
        } else {
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                self.opacity = 0
                self.isVisible = false
                self.acceptsHitTesting = false
            }
        }
    }
    func show(
        scheduleAutoHide: Bool, animated: Bool = true, showsPlaybackControls: Bool, isLayoutTransitioning: Bool = false,
        fromTap: Bool = false
    ) {
        // Other gestures and sheet callbacks may prolong a visible row, but must not reveal hidden controls.
        guard showsPlaybackControls, mode != .tapToReveal || fromTap || acceptsHitTesting,
            !(mode == .pinned && isUserHiddenInPinnedMode && !fromTap)
        else { return }
        if fromTap { isUserHiddenInPinnedMode = false }
        hideCompletionTask?.cancel()
        hideCompletionTask = nil
        if animated && !UIAccessibility.isReduceMotionEnabled {
            withAnimation(Self.showAnimation) {
                self.isVisible = true
                self.acceptsHitTesting = true
                self.opacity = 1
            }
        } else {
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                self.isVisible = true
                self.acceptsHitTesting = true
                self.opacity = 1
            }
        }
        if scheduleAutoHide {
            self.scheduleAutoHide(
                showsPlaybackControls: showsPlaybackControls, isLayoutTransitioning: isLayoutTransitioning)
        }
    }
    func scheduleAutoHide(showsPlaybackControls: Bool, isLayoutTransitioning: Bool) {
        guard mode != .pinned, showsPlaybackControls, isVisible, !isLayoutTransitioning, !isAutoHideSuspended,
            !isReadingHoldActive, !isSeekUndoHoldActive
        else { return }
        cancelAutoHide()
        if UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning { return }
        #if DEBUG
            let arguments = ProcessInfo.processInfo.arguments
            if (arguments.contains("--ui-test-video-detail-network")
                && arguments.contains("--ui-test-player-controls-persistent"))
                || arguments.contains("--subtitle-fixture")
            { return }
        #endif
        autoHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self, !Task.isCancelled, self.mode != .pinned, !self.isAutoHideSuspended,
                !self.isReadingHoldActive, !self.isSeekUndoHoldActive, !UIAccessibility.isVoiceOverRunning, !UIAccessibility.isSwitchControlRunning
            else { return }
            self.autoHideTask = nil
            self.hide(animated: true)
        }
    }
    func cancelAutoHide() {
        autoHideTask?.cancel()
        autoHideTask = nil
    }
    deinit {
        autoHideTask?.cancel()
        hideCompletionTask?.cancel()
    }
}

struct BiliPlayerPlaybackControlsVisibilityActions {
    let playbackControlsVisibility: PlayerPlaybackControlsVisibilityModel
    let configuration: BiliPlayerViewConfiguration
    func syncSecondaryControlsPresentation(_ isPresented: Bool) {
        playbackControlsVisibility.syncSecondaryControlsPresentation(
            isPresented, showsPlaybackControls: configuration.showsPlaybackControls,
            isLayoutTransitioning: configuration.isLayoutTransitioning)
    }
    func toggle() {
        playbackControlsVisibility.toggle(showsPlaybackControls: configuration.showsPlaybackControls,
            isLayoutTransitioning: configuration.isLayoutTransitioning)
    }
    func showAndSchedule() {
        playbackControlsVisibility.showAndSchedule(showsPlaybackControls: configuration.showsPlaybackControls,
            isLayoutTransitioning: configuration.isLayoutTransitioning)
    }
    func markInteraction(keepsVisible: Bool = false) {
        playbackControlsVisibility.markInteraction(
            keepsVisible: keepsVisible, showsPlaybackControls: configuration.showsPlaybackControls,
            isLayoutTransitioning: configuration.isLayoutTransitioning)
    }
    func show(scheduleAutoHide: Bool, animated: Bool = true) {
        playbackControlsVisibility.show(scheduleAutoHide: scheduleAutoHide, animated: animated,
            showsPlaybackControls: configuration.showsPlaybackControls,
            isLayoutTransitioning: configuration.isLayoutTransitioning)
    }
    func scheduleAutoHide() {
        playbackControlsVisibility.scheduleAutoHide(showsPlaybackControls: configuration.showsPlaybackControls,
            isLayoutTransitioning: configuration.isLayoutTransitioning)
    }
    func cancelAutoHide() { playbackControlsVisibility.cancelAutoHide() }
    func setSeekUndoHold(_ held: Bool) {
        playbackControlsVisibility.setSeekUndoHold(held, showsPlaybackControls: configuration.showsPlaybackControls,
            isLayoutTransitioning: configuration.isLayoutTransitioning)
    }
    func showForSeekUndo() {
        playbackControlsVisibility.showForSeekUndo(showsPlaybackControls: configuration.showsPlaybackControls,
            isLayoutTransitioning: configuration.isLayoutTransitioning)
    }
    func hideForRotation() { playbackControlsVisibility.hideForRotation() }
    func afterTouch(_ change: @escaping @MainActor () -> Void) {
        PlayerPlaybackControlsVisibilityModel.afterTouch(change)
    }
}

struct BiliPlayerSpeedBoostActions {
    let viewModel: PlayerStateViewModel
    let surfaceState: PlayerSurfaceStateModel
    let speedBoostModel: PlayerSpeedBoostModel
    let visibilityActions: BiliPlayerPlaybackControlsVisibilityActions
    @discardableResult func beginIfNeeded() -> Bool {
        speedBoostModel.beginIfNeeded(playerViewModel: viewModel, isSurfacePlaying: surfaceState.isPlaying) {
            visibilityActions.cancelAutoHide()
            visibilityActions.playbackControlsVisibility.hide(animated: false)
        }
    }
    func updateGestureOffset(horizontalOffset: CGFloat, verticalOffset: CGFloat) {
        speedBoostModel.updateGestureOffset(
            horizontalOffset: horizontalOffset, verticalOffset: verticalOffset, playerViewModel: viewModel)
    }
    func unlock() {
        speedBoostModel.unlock(playerViewModel: viewModel) {
            visibilityActions.show(scheduleAutoHide: true, animated: false)
        }
    }
    func end(reason: PlayerSpeedBoostEndReason) {
        speedBoostModel.end(reason: reason, playerViewModel: viewModel) {
            visibilityActions.show(scheduleAutoHide: true, animated: false)
        }
    }
}

struct PlayerPlaybackProgressContext {
    let dependencies: AppDependencies
    let libraryStore: LibraryStore
    let historyVideo: VideoItem?
    let historyCID: Int?
    let historyDuration, durationHint, playerDuration: TimeInterval?
    var referencePlayer: PlayerStateViewModel? = nil
}

@MainActor final class PlayerPlaybackProgressCoordinator: ObservableObject {
    private let logger = Logger(subsystem: "cc.bili", category: "PlaybackProgress")
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private let historyProgressLane = SharedPlaybackHistoryProgressLane()
    private var backgroundTaskEndTask: Task<Void, Never>?
    private var backgroundTaskGeneration = 0
    func saveProgress(_ time: TimeInterval, context: PlayerPlaybackProgressContext) {
        guard BiliSharedHistoryPolicy.isEligible(progress: time,
            threshold: context.libraryStore.playbackHistorySyncThresholdSeconds,
            incognito: context.libraryStore.incognitoModeEnabled) else { return }
        // Explicit offline and reference playback own progress independently
        // of UI history metadata. Do not turn the legacy writer back on.
        if let player=context.referencePlayer,let entryID=player.explicitOfflineProgressEntryID {
            historyProgressLane.cancel()
            guard player.hasPresentedPlayback else{return}
            OfflineVideoCacheStore.shared.saveExplicitLocalProgress(entryID:entryID,bvid:player.metricsID,
                videoURL:player.videoStreamURL,audioURL:player.audioStreamURL,time:time)
            return
        }
        guard let historyVideo=context.historyVideo else {
            if let player=context.referencePlayer,player.referencePlaybackContext != nil {
                historyProgressLane.cancel()
                _=player.saveReferenceHistoryProgress(time,
                    duration:context.historyDuration ?? context.durationHint ?? context.playerDuration)
            }
            return
        }
        let bvid = historyVideo.bvid.trimmingCharacters(in: .whitespacesAndNewlines)
        let aid = historyVideo.aid
        guard aid != nil || !bvid.isEmpty else {
            logger.error("progressReport skipped missing video identity time=\(Int(time), privacy: .public)")
            return }
        let duration = context.historyDuration ?? context.durationHint ?? context.playerDuration
        let cid = context.historyCID ?? historyVideo.cid
        let referenceHandled = context.referencePlayer?.saveReferenceHistoryProgress(time, duration: duration,
            bvid: bvid, cid: cid) == true
        if referenceHandled, context.referencePlayer?.referenceHistoryAncillaryProgressAllowed(bvid: bvid, cid: cid) != true {
            historyProgressLane.cancel()
            return
        }
        if !referenceHandled {
            context.libraryStore.recordPlaybackProgress(video: historyVideo, cid: cid, progress: time, duration: duration)
        }
        HomeRecommendFeedbackCenter.shared.recordPlayProgress(video: historyVideo, progress: time, duration: duration)
        let storedForDailyPicks = DailyPicksStoredVideo(video: historyVideo)
        let dailyPicksMID =
            context.dependencies.sessionStore.isLoggedIn
            ? (context.dependencies.sessionStore.user?.mid ?? context.dependencies.sessionStore.mainAccountMID)
            : nil
        Task.detached(priority: .utility) {
            DailyPicksDiskStore.shared.recordGlobalPlaybackProgress(
                video: storedForDailyPicks,
                progress: time,
                duration: duration,
                accountMID: dailyPicksMID)
        }
        if referenceHandled { historyProgressLane.cancel(); return }
        let api = context.dependencies.api
        let pgcSeasonID = historyVideo.pgcSeasonID
        let pgcEpisodeID = historyVideo.pgcEpisodeID
        let logger = self.logger
        guard let owner = api.playbackHistoryWriteOwner() else { historyProgressLane.cancel(); return }
        let report = SharedPlaybackHistoryReport(aid: aid, cid: cid, progress: time, duration: duration, bvid: bvid,
            pgcSeasonID: pgcSeasonID, pgcEpisodeID: pgcEpisodeID)
        // The existing playback-clock throttle already owns the periodic cadence.
        // This lane deduplicates the exact sample and owns the one latest task.
        historyProgressLane.submit(report, owner: owner,
            threshold: context.libraryStore.playbackHistorySyncThresholdSeconds, force: true) { report, owner in
            do {
                try await api.reportVideoHistory(report, owner: owner)
            } catch is CancellationError { return } catch {
                logger.error(
                    "progressReport failed aid=\(aid ?? 0, privacy: .public) time=\(Int(time), privacy: .public) error=\(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }
    func saveProgressInBackground(currentTime: TimeInterval, context: PlayerPlaybackProgressContext) {
        endBackgroundTaskIfNeeded()
        backgroundTaskGeneration += 1
        let generation = backgroundTaskGeneration
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "cc.bili.player.progress") {
            Task { @MainActor [weak self] in self?.endBackgroundTaskIfNeeded() }
        }
        saveProgress(currentTime, context: context)
        backgroundTaskEndTask?.cancel()
        backgroundTaskEndTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let self, !Task.isCancelled, self.backgroundTaskGeneration == generation else { return }
            self.endBackgroundTaskIfNeeded()
        }
    }
    func endBackgroundTaskIfNeeded() {
        backgroundTaskEndTask?.cancel()
        backgroundTaskEndTask = nil
        guard backgroundTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskID)
        backgroundTaskID = .invalid
    }
    deinit {
        backgroundTaskEndTask?.cancel()
        if backgroundTaskID != .invalid {
            let id = backgroundTaskID
            Task { @MainActor in UIApplication.shared.endBackgroundTask(id) }
        }
    }
}

@MainActor final class PlayerPlaybackProgressReporter: ObservableObject {
    private weak var clock: PlayerPlaybackClock?
    private var cancellable: AnyCancellable?
    private var report: ((TimeInterval) -> Void)?
    func start(clock: PlayerPlaybackClock, report: @escaping (TimeInterval) -> Void) {
        self.report = report
        guard self.clock !== clock else { return }
        cancellable?.cancel()
        self.clock = clock
        cancellable = clock.$currentTime.throttle(for: .seconds(BiliSharedHistoryPolicy.reportInterval), scheduler: RunLoop.main, latest: true).sink {
            [weak self] time in self?.report?(time)
        }
    }
    func stop() {
        cancellable?.cancel()
        cancellable = nil
        clock = nil
        report = nil
    }
}

struct BiliPlayerLifecycleActions {
    let onAppear: () -> Void
    let onPlayerChanged: () -> Void
    let onSeekPreviewContextChanged: () -> Void
    let onScenePhaseChanged: (ScenePhase, Bool) -> Void
    let onDisappear: () -> Void
    let onFullscreenActiveChanged: () -> Void
    let onPresentationChanged: () -> Void
    let onLayoutTransitionChanged: (Bool) -> Void
    let onSecondaryControlsPresentedChanged: (Bool) -> Void
    let onPictureInPictureEnabledChanged: (Bool) -> Void
}

private struct BiliPlayerLifecycleHostModifier: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    @State private var lastDeliveredScenePhase: ScenePhase?
    @State private var didEnterBackgroundSinceLastActive = false
    let isFullscreenActive: Bool
    let presentation: BiliPlayerPresentation
    let isLayoutTransitioning, isSecondaryControlsPresented, isPictureInPictureEnabled: Bool
    let actions: BiliPlayerLifecycleActions
    func body(content: Content) -> some View {
        content.onAppear {
            let phase = currentApplicationScenePhase
            lastDeliveredScenePhase = phase
            if phase == .background { didEnterBackgroundSinceLastActive = true }
            actions.onAppear()
            if phase != .active { actions.onScenePhaseChanged(phase, phase == .background) }
        }.onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            deliver(.inactive)
        }.onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            deliver(.background)
        }.onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            deliver(.active)
        }.onChange(of: scenePhase) { _, phase in
            if phase == .background, !BiliPlayerLifecycleHostPolicy.shouldDeliverBackgroundScenePhase(
                    applicationState: UIApplication.shared.applicationState,
                    hasForegroundKeyWindow: UIApplication.shared.playbackDetailForegroundKeyWindow != nil) {
                PlayerMetricsLog.diagnostic("appLifecycle ignoreSwiftUIScenePhaseBackground appActive=true")
                return }
            deliver(phase)
        }.onDisappear(perform: actions.onDisappear)
            .onChange(of: isFullscreenActive) { _, _ in actions.onFullscreenActiveChanged() }
            .onChange(of: presentation) { _, _ in actions.onPresentationChanged() }
            .onChange(of: isLayoutTransitioning) { _, isTransitioning in
                actions.onLayoutTransitionChanged(isTransitioning)
            }.onChange(of: isSecondaryControlsPresented) { _, isPresented in
                actions.onSecondaryControlsPresentedChanged(isPresented)
            }.onChange(of: isPictureInPictureEnabled) { _, isEnabled in
                actions.onPictureInPictureEnabledChanged(isEnabled)
            }
    }
    private func deliver(_ phase: ScenePhase) {
        guard lastDeliveredScenePhase != phase else { return }
        lastDeliveredScenePhase = phase
        switch phase {
        case .background:
            didEnterBackgroundSinceLastActive = true
            actions.onScenePhaseChanged(.background, true)
        case .active:
            let cameFromBackground = didEnterBackgroundSinceLastActive
            didEnterBackgroundSinceLastActive = false
            actions.onScenePhaseChanged(.active, cameFromBackground)
        case .inactive:
            actions.onScenePhaseChanged(.inactive, didEnterBackgroundSinceLastActive)
        @unknown default:
            actions.onScenePhaseChanged(phase, didEnterBackgroundSinceLastActive)
        }
    }
    private var currentApplicationScenePhase: ScenePhase {
        switch UIApplication.shared.applicationState {
        case .active: .active
        case .background: .background
        default: .inactive
        }
    }
}

@MainActor enum BiliPlayerLifecycleHostPolicy {
    static func shouldDeliverBackgroundScenePhase(applicationState: UIApplication.State, hasForegroundKeyWindow: Bool
    ) -> Bool {
        !(applicationState == .active && hasForegroundKeyWindow)
    }
    nonisolated static func shouldHoldRecoverySnapshot(for phase: ScenePhase) -> Bool {
        phase == .background
    }
    nonisolated static func requiresFullForegroundRecovery(
        didEnterBackgroundSinceLastActive: Bool,
        hasPendingAppBackgroundRecovery: Bool
    ) -> Bool {
        didEnterBackgroundSinceLastActive || hasPendingAppBackgroundRecovery
    }
}

extension View {
    func biliPlayerLifecycle(
        isFullscreenActive: Bool, presentation: BiliPlayerPresentation, isLayoutTransitioning: Bool,
        isSecondaryControlsPresented: Bool, isPictureInPictureEnabled: Bool, actions: BiliPlayerLifecycleActions
    ) -> some View {
        modifier(BiliPlayerLifecycleHostModifier(isFullscreenActive: isFullscreenActive, presentation: presentation,
                isLayoutTransitioning: isLayoutTransitioning,
                isSecondaryControlsPresented: isSecondaryControlsPresented,
                isPictureInPictureEnabled: isPictureInPictureEnabled, actions: actions))
    }
}

struct BiliPlayerViewRuntimeContext {
    let lifecycleActions: BiliPlayerLifecycleActions
    let renderContext: BiliPlayerViewRenderContext
}

struct BiliPlayerViewRuntimeContextBuilder {
    let dependencies: AppDependencies
    let libraryStore: LibraryStore
    let viewModel: PlayerStateViewModel
    let surfaceState: PlayerSurfaceStateModel
    let playbackControlsVisibility: PlayerPlaybackControlsVisibilityModel
    let rotationTransitionSnapshotModel, seekTransitionSnapshotModel: PlayerRotationTransitionSnapshotModel
    let appBackgroundRecoverySnapshotModel: PlayerRotationTransitionSnapshotModel
    let speedBoostModel: PlayerSpeedBoostModel
    let seekPreviewModel: PlayerSeekPreviewModel
    let playbackProgressCoordinator: PlayerPlaybackProgressCoordinator
    let progressReporter: PlayerPlaybackProgressReporter
    let historyVideo: VideoItem?
    let historyCID: Int?
    let historyDuration: TimeInterval?
    var previewVideo: VideoItem? = nil
    var previewCID: Int? = nil
    let configuration: BiliPlayerViewConfiguration
    let isPictureInPictureEnabled: Bool
    let videoGravity: AVLayerVideoGravity
    let holdCurrentFrameForSeek: () -> Void
    let prepareUserSeekWarmup: (Double, Bool) -> Void
    let resetPreparedScrubProgress: () -> Void
    var context: BiliPlayerViewRuntimeContext {
        BiliPlayerViewRuntimeContext(lifecycleActions: lifecycleActions, renderContext: renderContext)
    }
    private var effectivePreviewVideo: VideoItem? { previewVideo ?? historyVideo }
    private var effectivePreviewCID: Int? { previewCID ?? historyCID ?? effectivePreviewVideo?.cid }
    private var resolvedSeekPreviewContext: PlayerSeekPreviewContext? {
        PlayerSeekPreviewContext(bvid: effectivePreviewVideo?.bvid ?? "", cid: effectivePreviewCID)
    }
    private var progressContext: PlayerPlaybackProgressContext {
        PlayerPlaybackProgressContext(
            dependencies: dependencies, libraryStore: libraryStore, historyVideo: historyVideo, historyCID: historyCID,
            historyDuration: historyDuration, durationHint: configuration.durationHint,
            playerDuration: viewModel.duration, referencePlayer: viewModel)
    }
    private var visibilityActions: BiliPlayerPlaybackControlsVisibilityActions {
        BiliPlayerPlaybackControlsVisibilityActions(
            playbackControlsVisibility: playbackControlsVisibility, configuration: configuration)
    }
    private var speedBoostActions: BiliPlayerSpeedBoostActions {
        BiliPlayerSpeedBoostActions(viewModel: viewModel, surfaceState: surfaceState, speedBoostModel: speedBoostModel,
            visibilityActions: visibilityActions)
    }
    private var allowsPlaybackActivation: Bool { configuration.allowsPlaybackActivation?() ?? true }
    private var renderContext: BiliPlayerViewRenderContext {
        let fallbackCoverURL = (effectivePreviewVideo?.pic?.normalizedBiliURL()).flatMap { cover in
            let width = PlaybackEnvironment.current.shouldPreferConservativePlayback ? 480 : 720
            let height = Int((Double(width) * 9.0 / 16.0).rounded())
            return URL(string: cover.biliCoverThumbnailURL(width: width, height: height)) ?? URL(string: cover)
        }
        return BiliPlayerViewRenderContext(
            viewModel: viewModel, surfaceState: surfaceState, playbackControlsVisibility: playbackControlsVisibility,
            rotationTransitionSnapshotModel: rotationTransitionSnapshotModel,
            seekTransitionSnapshotModel: seekTransitionSnapshotModel,
            appBackgroundRecoverySnapshotModel: appBackgroundRecoverySnapshotModel,
            rotationFallbackCoverURL: fallbackCoverURL, speedBoostModel: speedBoostModel,
            seekPreviewModel: seekPreviewModel, seekPreviewAPI: effectivePreviewVideo == nil ? nil : dependencies.api,
            seekPreviewContext: resolvedSeekPreviewContext,
            configuration: configuration, isPictureInPictureEnabled: isPictureInPictureEnabled,
            holdCurrentFrameForSeek: holdCurrentFrameForSeek, prepareUserSeekWarmup: prepareUserSeekWarmup,
            resetPreparedScrubProgress: resetPreparedScrubProgress)
    }
    private var lifecycleActions: BiliPlayerLifecycleActions {
        BiliPlayerLifecycleActions(
            onAppear: handleAppear, onPlayerChanged: handlePlayerChange,
            onSeekPreviewContextChanged: { seekPreviewModel.cancelWarmup(); startProgressReporter() },
            onScenePhaseChanged: handleScenePhaseChange,
            onDisappear: handleDisappear, onFullscreenActiveChanged: handleFullscreenActiveChange,
            onPresentationChanged: handlePresentationChange, onLayoutTransitionChanged: handleLayoutTransitionChange,
            onSecondaryControlsPresentedChanged: handleSecondaryControlsPresentedChange,
            onPictureInPictureEnabledChanged: handlePictureInPictureEnabledChange)
    }
    private func startProgressReporter() {
        let ctx = progressContext
        let previewContext = resolvedSeekPreviewContext
        progressReporter.start(clock: viewModel.playbackClock) { time in
            playbackProgressCoordinator.saveProgress(time, context: ctx)
            guard let previewContext, allowsPlaybackActivation else { return }
            seekPreviewModel.warmIfEligible(api: dependencies.api, context: previewContext, player: viewModel)
        }
    }
    private func handleAppear() {
        guard !viewModel.isTerminated, allowsPlaybackActivation else { return }
        surfaceState.bind(viewModel: viewModel)
        visibilityActions.syncSecondaryControlsPresentation(configuration.isSecondaryControlsPresented)
        viewModel.setPictureInPictureEnabled(isPictureInPictureEnabled)
        viewModel.setVideoGravity(videoGravity)
        viewModel.applyDefaultPlaybackRateIfNeeded(BiliPlaybackRate(rawValue: libraryStore.defaultPlaybackRate) ?? .x10)
        if viewModel.wantsAutoplay { viewModel.play() }
        startProgressReporter()
        if configuration.isLayoutTransitioning {
            handleLayoutTransitionChange(true)
        } else { visibilityActions.scheduleAutoHide() }
    }
    private func handlePlayerChange() {
        if speedBoostModel.phase != .locked {
            speedBoostActions.end(reason: .playerChanged)
        }
        seekPreviewModel.cancelWarmup()
        seekPreviewModel.endScrub()
        seekTransitionSnapshotModel.release(immediate: true)
        rotationTransitionSnapshotModel.release(immediate: true)
        appBackgroundRecoverySnapshotModel.release(immediate: true)
        resetPreparedScrubProgress()
        surfaceState.bind(viewModel: viewModel)
        startProgressReporter()
        guard !viewModel.isTerminated else { return }
        viewModel.setPictureInPictureEnabled(isPictureInPictureEnabled)
        if !isPictureInPictureEnabled { viewModel.stopPictureInPictureIfNeeded() }
        viewModel.setVideoGravity(videoGravity)
    }
    private func handleScenePhaseChange(_ phase: ScenePhase, cameFromBackground: Bool) {
        guard !viewModel.isTerminated else {
            speedBoostActions.end(reason: .terminated)
            return
        }
        switch phase {
        case .active:
            guard allowsPlaybackActivation else { return }
            if BiliPlayerLifecycleHostPolicy.requiresFullForegroundRecovery(
                didEnterBackgroundSinceLastActive: cameFromBackground,
                hasPendingAppBackgroundRecovery: viewModel.hasPendingAppBackgroundRecovery
            ) {
                handleActivePlaybackRecovery()
            } else {
                appBackgroundRecoverySnapshotModel.release(immediate: true)
                viewModel.recoverPlaybackAfterTransientInactive()
            }
        case .inactive:
            seekPreviewModel.cancelWarmup()
            speedBoostActions.end(reason: .systemInterrupted)
        case .background:
            seekPreviewModel.cancelWarmup()
            speedBoostActions.end(reason: .background)
            let shouldSnapshotBeforeBackgroundSuspend =
                viewModel.shouldContinuePlaybackInBackgroundForLifecycle && !viewModel.isPictureInPictureActive
            if shouldSnapshotBeforeBackgroundSuspend {
                holdAppBackgroundRecoverySnapshotIfPossible()
            }
            if viewModel.pauseForAppBackground() {
                holdAppBackgroundRecoverySnapshotIfPossible()
            }
            Task { await VideoPreloadCenter.shared.cancelAll() }
            playbackProgressCoordinator.saveProgressInBackground(
                currentTime: viewModel.currentTime, context: progressContext)
        @unknown default: break
        }
    }
    private func handleDisappear() {
        seekPreviewModel.cancelWarmup()
        speedBoostActions.end(reason: viewModel.isTerminated ? .terminated : .disappear)
        appBackgroundRecoverySnapshotModel.release(immediate: true)
        progressReporter.stop()
        visibilityActions.cancelAutoHide()
        rotationTransitionSnapshotModel.release(immediate: true)
        playbackProgressCoordinator.endBackgroundTaskIfNeeded()
        guard !viewModel.isTerminated else { return }
        playbackProgressCoordinator.saveProgress(viewModel.currentTime, context: progressContext)
        if configuration.pausesOnDisappear && !configuration.isFullscreenActive { viewModel.suspendForNavigation() }
    }
    private func handleFullscreenActiveChange() {
        guard !viewModel.isTerminated, allowsPlaybackActivation else { return }
        if !configuration.isLayoutTransitioning { releaseRotationSnapshotAfterSurfaceSettle() }
        viewModel.setVideoGravity(videoGravity)
        playbackControlsVisibility.hideForRotation()
    }
    private func handlePresentationChange() {
        guard !viewModel.isTerminated, allowsPlaybackActivation else { return }
        viewModel.setVideoGravity(videoGravity)
        visibilityActions.scheduleAutoHide()
    }
    private func handleLayoutTransitionChange(_ isTransitioning: Bool) {
        guard !viewModel.isTerminated, allowsPlaybackActivation else { return }
        if isTransitioning {
            speedBoostActions.end(reason: .systemInterrupted)
            if configuration.showsRotationTransitionSnapshot {
                rotationTransitionSnapshotModel.hold(hasPresentedPlayback: viewModel.hasPresentedPlayback,
                    surfaceLayoutGeneration: viewModel.surfaceLayoutGeneration, makeSnapshot: { [viewModel] in
                        viewModel.makeCurrentVideoFrameTransitionSnapshot()
                            ?? viewModel.makePlaybackTransitionSnapshot()
                    })
            } else { rotationTransitionSnapshotModel.release(immediate: true) }
            viewModel.stabilizeSurfaceLayoutAfterGeometryChange()
            playbackControlsVisibility.hide(animated: false)
        } else {
            viewModel.stabilizeSurfaceLayoutAfterGeometryChange()
            visibilityActions.scheduleAutoHide()
            releaseRotationSnapshotAfterSurfaceSettle()
        }
    }
    private func handleSecondaryControlsPresentedChange(_ isPresented: Bool) {
        guard !viewModel.isTerminated, allowsPlaybackActivation else { return }
        visibilityActions.syncSecondaryControlsPresentation(isPresented)
    }
    private func handlePictureInPictureEnabledChange(_ isEnabled: Bool) {
        guard !viewModel.isTerminated else { return }
        viewModel.setPictureInPictureEnabled(isEnabled)
        if !isEnabled { viewModel.stopPictureInPictureIfNeeded() }
    }
    private func releaseRotationSnapshotAfterSurfaceSettle() {
        rotationTransitionSnapshotModel.releaseForStableSurfaceTransition(
            isReadyForReveal: { [viewModel] in viewModel.validateCurrentPlaybackSurfaceReadyForReveal() },
            makeRevealSnapshot: { [viewModel] in
                viewModel.makeCurrentVisibleSurfaceTransitionSnapshot()
                    ?? viewModel.makeCurrentVideoFrameTransitionSnapshot()
            })
    }
    private func holdAppBackgroundRecoverySnapshotIfPossible() {
        guard !viewModel.isTerminated, ActivePlaybackCoordinator.shared.isActive(viewModel),
            viewModel.hasPresentedPlayback else { return }
        appBackgroundRecoverySnapshotModel.hold(
            hasPresentedPlayback: true, surfaceLayoutGeneration: viewModel.surfaceLayoutGeneration,
            makeSnapshot: { [viewModel] in
                viewModel.makeCurrentVideoFrameTransitionSnapshot() ?? viewModel.makePlaybackTransitionSnapshot()
            })
    }
    private func handleActivePlaybackRecovery() {
        let shouldHandlePiP = isPictureInPictureEnabled
        let canActivatePlayback = allowsPlaybackActivation
        let recoveryModel = appBackgroundRecoverySnapshotModel
        viewModel.restoreVideoSurfaceForAppForegroundIfNeeded()
        if viewModel.isAwaitingAppBackgroundSurfaceRecovery { holdAppBackgroundRecoverySnapshotIfPossible() }
        Task { @MainActor [viewModel, recoveryModel] in
            guard !viewModel.isTerminated, canActivatePlayback else { return }
            if shouldHandlePiP {
                if await viewModel.restoreInlinePlaybackFromPictureInPictureIfNeeded() {
                    recoveryModel.releaseForStableSurfaceTransition(isReadyForReveal: {
                        !viewModel.isPictureInPictureActive
                    })
                    return }
                if viewModel.isPictureInPictureActive { return }
            }
            if viewModel.prepareStoppedPlaybackAfterAppBackgroundIfNeeded() {
                recoveryModel.releaseForAppBackgroundPlaybackRecovery(
                    isReadyForReveal: { viewModel.isStoppedAppBackgroundSurfaceRecoveryReadyForReveal() },
                    shouldKeepWaiting: {
                        !viewModel.isTerminated && viewModel.errorMessage == nil
                            && viewModel.isAwaitingAppBackgroundSurfaceRecovery
                            && ActivePlaybackCoordinator.shared.isActive(viewModel)
                    }, onReleased: { viewModel.finishAppBackgroundSurfaceRecoveryReveal() })
                return }
            guard viewModel.resumePlaybackAfterAppBackgroundIfNeeded() else {
                guard !viewModel.isAwaitingAppBackgroundSurfaceRecovery else { return }
                let keepsBackgroundAudio = viewModel.shouldContinuePlaybackInBackgroundForLifecycle
                let retainedPausedSurface = viewModel.hasRetainedPausedNativeBackgroundSurface
                viewModel.recoverPlaybackAfterAppResume()
                if viewModel.isAwaitingAppBackgroundSurfaceRecovery {
                    recoveryModel.releaseForAppBackgroundPlaybackRecovery(
                        isReadyForReveal: { viewModel.isAppBackgroundSurfaceRecoveryReadyForReveal() },
                        shouldKeepWaiting: {
                            !viewModel.isTerminated && viewModel.errorMessage == nil && viewModel.wantsAutoplay
                                && ActivePlaybackCoordinator.shared.isActive(viewModel)
                        }, onReleased: { viewModel.finishAppBackgroundSurfaceRecoveryReveal() })
                } else if keepsBackgroundAudio || retainedPausedSurface {
                    // Passive paused video uses the bounded surface transition.
                    // Do not wait for playback advance or force a seek/reload.
                    recoveryModel.releaseForStableSurfaceTransition(isReadyForReveal: {
                        viewModel.validateCurrentPlaybackSurfaceReadyForReveal()
                    })
                } else { recoveryModel.release(immediate: true) }
                return }
            recoveryModel.releaseForAppBackgroundPlaybackRecovery(
                isReadyForReveal: { viewModel.isAppBackgroundSurfaceRecoveryReadyForReveal() }, shouldKeepWaiting: {
                    !viewModel.isTerminated && viewModel.errorMessage == nil && viewModel.wantsAutoplay
                        && ActivePlaybackCoordinator.shared.isActive(viewModel)
                }, onReleased: { viewModel.finishAppBackgroundSurfaceRecoveryReveal() })
        }
    }
}
