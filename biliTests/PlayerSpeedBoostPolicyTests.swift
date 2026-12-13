import AVFoundation
import Combine
import UIKit
import XCTest

@testable import bili

final class PlayerSpeedBoostPolicyTests: XCTestCase {
    func testRejectsTerminatedPlayback() {
        XCTAssertEqual(
            PlayerSpeedBoostPolicy.rejectionReason(
                isTerminated: true, isLiveStream: false, isPlaying: true, currentRate: .x10), .terminated)
    }
    func testRejectsLivePlayback() {
        XCTAssertEqual(
            PlayerSpeedBoostPolicy.rejectionReason(
                isTerminated: false, isLiveStream: true, isPlaying: true, currentRate: .x10), .live)
    }
    func testRejectsPausedPlayback() {
        XCTAssertEqual(
            PlayerSpeedBoostPolicy.rejectionReason(
                isTerminated: false, isLiveStream: false, isPlaying: false, currentRate: .x10), .paused)
    }
    func testRejectsWhenAlreadyAtTwoTimesSpeed() {
        XCTAssertEqual(
            PlayerSpeedBoostPolicy.rejectionReason(
                isTerminated: false, isLiveStream: false, isPlaying: true, currentRate: .x20), .alreadyAtMaximumRate)
    }
    func testAllowsPlayingVideoOnARegularRate() {
        XCTAssertNil(
            PlayerSpeedBoostPolicy.rejectionReason(
                isTerminated: false, isLiveStream: false, isPlaying: true, currentRate: .x15))
    }
    @MainActor func testPlayerReplacementRestoresThePlayerThatStartedSpeedBoost() {
        let playerA = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "Player A", referer: "https://www.bilibili.com")
        let playerB = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "Player B", referer: "https://www.bilibili.com")
        defer {
            playerA.stop()
            playerB.stop()
        }
        playerA.setPlaybackRate(.x15)
        playerB.setPlaybackRate(.x075)
        let model = PlayerSpeedBoostModel()
        XCTAssertTrue(model.beginIfNeeded(playerViewModel: playerA, isSurfacePlaying: true, hidePlaybackControls: {}))
        XCTAssertEqual(playerA.playbackRate, .x20)
        var didShowControls = false
        model.end(reason: .playerChanged, playerViewModel: playerB, showPlaybackControls: { didShowControls = true })
        XCTAssertEqual(playerA.playbackRate, .x15)
        XCTAssertEqual(playerB.playbackRate, .x075)
        XCTAssertFalse(didShowControls)
    }
    func testEdgeGuardRejectsScreenEdgesAndAllowsInterior() {
        XCTAssertFalse(PlayerSpeedBoostPolicy.allowsGestureStart(at: 8, containerWidth: 390))
        XCTAssertFalse(PlayerSpeedBoostPolicy.allowsGestureStart(at: 382, containerWidth: 390))
        XCTAssertTrue(PlayerSpeedBoostPolicy.allowsGestureStart(at: 195, containerWidth: 390))
    }
    func testHorizontalSlideResolvesMultiTierSpeedsWithHysteresis() {
        // Default 1.0x baseline unlocks [1.25, 1.5, 2.0] starting at 2.0x
        var current = 2.0
        // Sliding right from 2.0x clamps at 2.0x
        current = PlayerSpeedBoostPolicy.resolvedBoostRate(
            forHorizontalOffset: 60, baselineRate: .x10, currentRate: current)
        XCTAssertEqual(current, 2.0)
        // Sliding left past -36pt steps down to 1.5x
        current = PlayerSpeedBoostPolicy.resolvedBoostRate(
            forHorizontalOffset: -36, baselineRate: .x10, currentRate: current)
        XCTAssertEqual(current, 1.5)
        // Near -36pt boundary within hysteresis margin (-36 ..< -30) stays at 1.5x
        current = PlayerSpeedBoostPolicy.resolvedBoostRate(
            forHorizontalOffset: -32, baselineRate: .x10, currentRate: current)
        XCTAssertEqual(current, 1.5)
        // Sliding further left past -72pt steps down to 1.25x
        current = PlayerSpeedBoostPolicy.resolvedBoostRate(
            forHorizontalOffset: -72, baselineRate: .x10, currentRate: current)
        XCTAssertEqual(current, 1.25)
        // Near -72pt boundary within hysteresis margin (-72 ..< -66) stays at 1.25x
        current = PlayerSpeedBoostPolicy.resolvedBoostRate(
            forHorizontalOffset: -68, baselineRate: .x10, currentRate: current)
        XCTAssertEqual(current, 1.25)
        // Returning to center restores 2.0x
        current = PlayerSpeedBoostPolicy.resolvedBoostRate(
            forHorizontalOffset: 0, baselineRate: .x10, currentRate: current)
        XCTAssertEqual(current, 2.0)
        // Baseline 1.5x starts at 2.0x and clamps at 2.0x
        let from15 = PlayerSpeedBoostPolicy.resolvedBoostRate(
            forHorizontalOffset: -80, baselineRate: .x15, currentRate: 2.0)
        XCTAssertEqual(from15, 2.0)
    }
    @MainActor func testSlideUpToLockPreservesBoostAndUnlockRestoresOriginalRate() {
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "Speed Lock Probe", referer: "https://www.bilibili.com")
        defer { player.stop() }
        player.setPlaybackRate(.x10)
        let model = PlayerSpeedBoostModel()
        XCTAssertTrue(model.beginIfNeeded(playerViewModel: player, isSurfacePlaying: true, hidePlaybackControls: {}))
        XCTAssertEqual(model.phase, .boosting)
        XCTAssertEqual(model.displayedRateValue, 2.0)
        XCTAssertEqual(model.displayedRateTitle, "2x")
        // Slide up past lock threshold (-52pt) while staying at 2x
        model.updateGestureOffset(horizontalOffset: 0, verticalOffset: -60, playerViewModel: player)
        XCTAssertEqual(model.displayedRateValue, 2.0)
        XCTAssertEqual(model.displayedRateTitle, "2x")
        XCTAssertTrue(model.isLockTargetHighlighted)
        // Release finger -> enters .locked without restoring 1.0x yet
        model.end(reason: .gestureEnded, playerViewModel: player, showPlaybackControls: {})
        XCTAssertEqual(model.phase, .locked)
        XCTAssertTrue(model.isIndicatorVisible)
        // Seeking while locked preserves locked state
        model.end(reason: .supersededBySeek, playerViewModel: player, showPlaybackControls: {})
        XCTAssertEqual(model.phase, .locked)
        // Tapping locked pill restores exact baseline (1.0x) without waking playback controls
        var didShowControls = false
        model.unlock(playerViewModel: player) { didShowControls = true }
        XCTAssertEqual(model.phase, .restoring)
        XCTAssertEqual(player.playbackRate, .x10)
        XCTAssertFalse(didShowControls)
        // Normal long-press release also keeps playback controls hidden
        XCTAssertTrue(model.beginIfNeeded(playerViewModel: player, isSurfacePlaying: true, hidePlaybackControls: {}))
        model.end(reason: .gestureEnded, playerViewModel: player) { didShowControls = true }
        XCTAssertEqual(player.playbackRate, .x10)
        XCTAssertFalse(didShowControls)
    }
    @MainActor func testSlideDownLocksSpeedBoostWithSymmetricHysteresis() {
        XCTAssertFalse(PlayerSpeedBoostPolicy.isLockTargetHighlighted(forVerticalOffset: 32, currentlyHighlighted: false))
        XCTAssertTrue(PlayerSpeedBoostPolicy.isLockTargetHighlighted(forVerticalOffset: 40, currentlyHighlighted: false))
        XCTAssertTrue(PlayerSpeedBoostPolicy.isLockTargetHighlighted(forVerticalOffset: 32, currentlyHighlighted: true))
        XCTAssertFalse(PlayerSpeedBoostPolicy.isLockTargetHighlighted(forVerticalOffset: 24, currentlyHighlighted: true))
        XCTAssertTrue(PlayerSpeedBoostPolicy.isLockTargetHighlighted(forVerticalOffset: -40, currentlyHighlighted: false))
        XCTAssertTrue(PlayerSpeedBoostPolicy.isLockTargetHighlighted(forVerticalOffset: -32, currentlyHighlighted: true))
        XCTAssertFalse(PlayerSpeedBoostPolicy.isLockTargetHighlighted(forVerticalOffset: -24, currentlyHighlighted: true))

        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "Slide Down Lock Probe", referer: "https://www.bilibili.com")
        defer { player.stop() }
        player.setPlaybackRate(.x10)
        let model = PlayerSpeedBoostModel()
        XCTAssertTrue(model.beginIfNeeded(playerViewModel: player, isSurfacePlaying: true, hidePlaybackControls: {}))
        model.updateGestureOffset(horizontalOffset: 0, verticalOffset: 60, playerViewModel: player)
        XCTAssertTrue(model.isLockTargetHighlighted)
        model.end(reason: .gestureEnded, playerViewModel: player, showPlaybackControls: {})
        XCTAssertEqual(model.phase, .locked)
        XCTAssertEqual(player.playbackRate, .x20)
        model.unlock(playerViewModel: player) {}
        XCTAssertEqual(player.playbackRate, .x10)
    }
    @MainActor func testSpeedBoostActionsKeepControlsHiddenAcrossBeginLockAndUnlock() {
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "Speed Boost Visibility Probe", referer: "https://www.bilibili.com",
            engine: engine)
        defer { player.stop() }
        player.setPlaybackRate(.x10)
        engine.onPlaybackStateChange?(.playing)
        let surfaceState = PlayerSurfaceStateModel(viewModel: player)
        let speedBoostModel = PlayerSpeedBoostModel()
        XCTAssertEqual(speedBoostModel.displayedRate, .x20)
        XCTAssertEqual(speedBoostModel.displayedRateValue, 2.0)
        let visibilityModel = PlayerPlaybackControlsVisibilityModel()
        visibilityModel.hide(animated: false)
        let configuration = BiliPlayerViewOptions(showsPlaybackControls: true).configuration()
        let actions = BiliPlayerSpeedBoostActions(
            viewModel: player, surfaceState: surfaceState, speedBoostModel: speedBoostModel,
            visibilityActions: BiliPlayerPlaybackControlsVisibilityActions(
                playbackControlsVisibility: visibilityModel, configuration: configuration))
        XCTAssertTrue(actions.beginIfNeeded())
        XCTAssertEqual(player.playbackRate, .x20)
        XCTAssertFalse(visibilityModel.isVisible)
        actions.updateGestureOffset(horizontalOffset: -60, verticalOffset: -60)
        XCTAssertEqual(player.playbackRate, .x15)
        actions.end(reason: .gestureEnded)
        XCTAssertEqual(speedBoostModel.phase, .locked)
        XCTAssertFalse(visibilityModel.isVisible)
        actions.unlock()
        XCTAssertEqual(player.playbackRate, .x10)
        XCTAssertFalse(visibilityModel.isVisible)
        XCTAssertEqual(visibilityModel.opacity, 0)
        XCTAssertFalse(visibilityModel.acceptsHitTesting)
        // When controls were visible before long-press, beginning hides them
        // and releasing does not re-open them.
        visibilityModel.show(scheduleAutoHide: false, animated: false, showsPlaybackControls: true)
        XCTAssertTrue(visibilityModel.isVisible)
        XCTAssertTrue(actions.beginIfNeeded())
        XCTAssertFalse(visibilityModel.isVisible)
        actions.end(reason: .gestureEnded)
        XCTAssertEqual(player.playbackRate, .x10)
        XCTAssertFalse(visibilityModel.isVisible)
    }
    @MainActor func testAudioTimePitchAlgorithmStaysTimeDomainAcrossSmoothRates() {
        XCTAssertEqual(AVPlayerHLSBridgeEngine.preferredAudioTimePitchAlgorithm(forRate: 0.75), .timeDomain)
        XCTAssertEqual(AVPlayerHLSBridgeEngine.preferredAudioTimePitchAlgorithm(forRate: 1.0), .timeDomain)
        XCTAssertEqual(AVPlayerHLSBridgeEngine.preferredAudioTimePitchAlgorithm(forRate: 1.25), .timeDomain)
        XCTAssertEqual(AVPlayerHLSBridgeEngine.preferredAudioTimePitchAlgorithm(forRate: 1.5), .timeDomain)
        XCTAssertEqual(AVPlayerHLSBridgeEngine.preferredAudioTimePitchAlgorithm(forRate: 2.0), .timeDomain)
        XCTAssertEqual(AVPlayerHLSBridgeEngine.preferredAudioTimePitchAlgorithm(forRate: 2.5), .varispeed)
    }
    @MainActor func testTemporaryPlaybackRatePreservesPitchAlgorithmAndForwardBufferDuration() {
        let engine = AVPlayerHLSBridgeEngine()
        defer { engine.stop() }
        let item = AVPlayerItem(url: URL(string: "https://example.com/speed-boost-probe.m3u8")!)
        engine.debugInstallCurrentItemForRateTest(
            item, preferredForwardBufferDuration: 6.0, audioTimePitchAlgorithm: .timeDomain)
        engine.setTemporaryPlaybackRate(1.5)
        XCTAssertEqual(engine.debugDefaultRate, 1.5, accuracy: 0.001)
        XCTAssertEqual(item.audioTimePitchAlgorithm, .timeDomain)
        XCTAssertEqual(item.preferredForwardBufferDuration, 6.0, accuracy: 0.001)
        engine.setTemporaryPlaybackRate(2.0)
        XCTAssertEqual(engine.debugDefaultRate, 2.0, accuracy: 0.001)
        XCTAssertEqual(item.audioTimePitchAlgorithm, .timeDomain)
        XCTAssertEqual(item.preferredForwardBufferDuration, 6.0, accuracy: 0.001)
        engine.setTemporaryPlaybackRate(1.0)
        XCTAssertEqual(engine.debugDefaultRate, 1.0, accuracy: 0.001)
        XCTAssertEqual(item.audioTimePitchAlgorithm, .timeDomain)
        XCTAssertEqual(item.preferredForwardBufferDuration, 6.0, accuracy: 0.001)
    }
    @MainActor func testRePressingDuringRestoringPhaseCancelsIdleTransitionAndReboostsImmediately() async throws {
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "Restoring Reboost Probe", referer: "https://www.bilibili.com")
        defer { player.stop() }
        player.setPlaybackRate(.x10)
        let model = PlayerSpeedBoostModel()
        XCTAssertTrue(model.beginIfNeeded(playerViewModel: player, isSurfacePlaying: true, hidePlaybackControls: {}))
        XCTAssertEqual(model.phase, .boosting)
        XCTAssertEqual(player.playbackRate, .x20)
        model.end(reason: .gestureEnded, playerViewModel: player, showPlaybackControls: {})
        XCTAssertEqual(model.phase, .restoring)
        XCTAssertEqual(player.playbackRate, .x10)
        // Immediately press again while still in .restoring: must re-enter .boosting without waiting for idle.
        XCTAssertTrue(model.beginIfNeeded(playerViewModel: player, isSurfacePlaying: true, hidePlaybackControls: {}))
        XCTAssertEqual(model.phase, .boosting)
        XCTAssertEqual(player.playbackRate, .x20)
        try await Task.sleep(for: .milliseconds(160))
        XCTAssertEqual(model.phase, .boosting, "Cancelled restore task must not reset an active re-boost to idle")
        XCTAssertEqual(player.playbackRate, .x20)
        model.end(reason: .gestureEnded, playerViewModel: player, showPlaybackControls: {})
        XCTAssertEqual(player.playbackRate, .x10)
    }
    @MainActor func testSurfaceGestureOverlayLongPressUsesSnappyThresholdAndToleratesMicroDrift() {
        var seekStartCount = 0
        let clock = PlayerPlaybackClock()
        let overlay = BiliPlayerUIKitSurfaceGestureOverlay(
            clock: clock, durationHint: 120, canSeek: true, allowsDoubleTapPlaybackToggle: true,
            onSingleTap: {}, onDoubleTap: {}, onBeginSpeedBoost: { true },
            onUpdateSpeedBoost: { _, _ in }, onEndSpeedBoost: { _ in },
            onHorizontalSeekStart: { _ in seekStartCount += 1 }, onHorizontalSeekChanged: { _, _ in },
            onHorizontalSeekEnded: { _ in }, onHorizontalSeekCancelled: {},
            onHorizontalSeekCancelPendingChanged: { _ in },
            threeZoneVerticalGestureEnabled: false, pinchFullscreenGestureEnabled: false,
            isFullscreenActive: false, onRequestFullscreen: nil, onExitFullscreen: nil,
            systemValueProvider: { _ in 0.5 },
            onVerticalAdjustmentBegan: { _, _ in }, onVerticalAdjustmentChanged: { _, _ in },
            onVerticalAdjustmentEnded: {}
        )
        let coordinator = overlay.makeCoordinator()
        let view = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 220))
        coordinator.install(on: view)
        XCTAssertEqual(
            coordinator.debugLongPressGesture.minimumPressDuration,
            PlayerSpeedBoostPolicy.minimumPressDuration, accuracy: 0.001)
        XCTAssertEqual(coordinator.debugLongPressGesture.minimumPressDuration, 0.20, accuracy: 0.001)
        XCTAssertEqual(
            coordinator.debugLongPressGesture.allowableMovement,
            PlayerSpeedBoostPolicy.allowableMovement, accuracy: 0.001)
        XCTAssertEqual(coordinator.debugLongPressGesture.allowableMovement, 32, accuracy: 0.001)
        // Small 9pt thumb roll during press-down must not prematurely hijack pan into seeking.
        coordinator.debugRecordPanTouchBegan(at: CGPoint(x: 195, y: 110))
        coordinator.debugSimulatePan(state: .began, location: CGPoint(x: 195, y: 110), translation: .zero, in: view)
        coordinator.debugSimulatePan(
            state: .changed, location: CGPoint(x: 204, y: 110), translation: CGPoint(x: 9, y: 0), in: view)
        XCTAssertEqual(seekStartCount, 0)
        // Intentional horizontal drag past 12pt still enters seek cleanly.
        coordinator.debugSimulatePan(
            state: .changed, location: CGPoint(x: 215, y: 110), translation: CGPoint(x: 20, y: 0), in: view)
        XCTAssertEqual(seekStartCount, 1)
        coordinator.debugSimulatePan(
            state: .ended, location: CGPoint(x: 215, y: 110), translation: CGPoint(x: 20, y: 0), in: view)
    }
    @MainActor func testTemporarySpeedBoostDoesNotTriggerPlayerSurfaceSnapshotRebuild() async throws {
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "Surface Snapshot Rate Isolation",
            referer: "https://www.bilibili.com", engine: engine)
        defer { player.stop() }
        player.setPlaybackRate(.x10)
        engine.onPlaybackStateChange?(.playing)
        let surfaceState = PlayerSurfaceStateModel(viewModel: player)
        surfaceState.bind(viewModel: player)
        var snapshotChangeCount = 0
        let cancellable = surfaceState.objectWillChange.sink { _ in snapshotChangeCount += 1 }
        defer { cancellable.cancel() }
        let model = PlayerSpeedBoostModel()
        XCTAssertTrue(model.beginIfNeeded(playerViewModel: player, isSurfacePlaying: true, hidePlaybackControls: {}))
        model.updateGestureOffset(horizontalOffset: -40, verticalOffset: 0, playerViewModel: player)
        model.end(reason: .gestureEnded, playerViewModel: player, showPlaybackControls: {})
        try await Task.sleep(for: .milliseconds(35))
        XCTAssertEqual(snapshotChangeCount, 0)
    }
    @MainActor func testReleaseDecelerationStepsSmoothlyFromTwoTimesToOneTimes() async throws {
        let steps = PlayerSpeedBoostPolicy.releaseDecelerationSteps(from: 2.0, to: 1.0)
        XCTAssertEqual(steps.count, 3)
        XCTAssertEqual(steps[0], 1.58, accuracy: 0.001)
        XCTAssertEqual(steps[1], 1.24, accuracy: 0.001)
        XCTAssertEqual(steps[2], 1.0, accuracy: 0.001)
        XCTAssertEqual(PlayerSpeedBoostPolicy.releaseDecelerationSteps(from: 1.25, to: 1.0), [1.0])

        let engine = AVPlayerHLSBridgeEngine()
        defer { engine.stop() }
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "Smooth Release Probe", referer: "https://www.bilibili.com",
            engine: engine)
        defer { player.stop() }
        player.setPlaybackRate(.x10)
        engine.onPlaybackStateChange?(.playing)
        let model = PlayerSpeedBoostModel()
        XCTAssertTrue(model.beginIfNeeded(playerViewModel: player, isSurfacePlaying: true, hidePlaybackControls: {}))
        XCTAssertEqual(engine.debugDefaultRate, 2.0, accuracy: 0.001)
        model.end(reason: .gestureEnded, playerViewModel: player, showPlaybackControls: {})
        // Logical rate restores immediately while engine begins ease-out deceleration.
        XCTAssertEqual(player.playbackRate, .x10)
        XCTAssertEqual(engine.debugDefaultRate, 1.58, accuracy: 0.001)
        try await Task.sleep(for: .milliseconds(55))
        XCTAssertEqual(engine.debugDefaultRate, 1.24, accuracy: 0.001)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(engine.debugDefaultRate, 1.0, accuracy: 0.001)

        // Interruption mid-deceleration immediately snaps engine to baseline.
        XCTAssertTrue(model.beginIfNeeded(playerViewModel: player, isSurfacePlaying: true, hidePlaybackControls: {}))
        model.end(reason: .gestureEnded, playerViewModel: player, showPlaybackControls: {})
        XCTAssertEqual(engine.debugDefaultRate, 1.58, accuracy: 0.001)
        model.end(reason: .background, playerViewModel: player, showPlaybackControls: {})
        XCTAssertEqual(engine.debugDefaultRate, 1.0, accuracy: 0.001)
    }
}
