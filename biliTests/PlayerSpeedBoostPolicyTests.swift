import AVFoundation
import Combine
import SwiftUI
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
    @MainActor func testRejectsWhenAlreadyAtThreeTimesSpeedAndAllowsTwoTimesSpeed() {
        XCTAssertNil(
            PlayerSpeedBoostPolicy.rejectionReason(
                isTerminated: false, isLiveStream: false, isPlaying: true, currentRate: .x20))
        XCTAssertEqual(PlayerSpeedBoostPolicy.defaultBoostRate(for: .x20), 3.0)
        XCTAssertEqual(
            PlayerSpeedBoostPolicy.rejectionReason(
                isTerminated: false, isLiveStream: false, isPlaying: true, currentRate: .x30), .alreadyAtMaximumRate)

        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "2x Baseline Boost Probe", referer: "https://www.bilibili.com")
        defer { player.stop() }
        player.setPlaybackRate(.x20)
        let model = PlayerSpeedBoostModel()
        XCTAssertTrue(model.beginIfNeeded(playerViewModel: player, isSurfacePlaying: true, hidePlaybackControls: {}))
        XCTAssertEqual(player.playbackRate, .x30)
        XCTAssertEqual(model.displayedRate, .x30)
        XCTAssertEqual(model.displayedRateTitle, "3x")
        model.end(reason: .gestureEnded, playerViewModel: player, showPlaybackControls: {})
        XCTAssertEqual(player.playbackRate, .x20)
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
        // Default 1.0x baseline unlocks [1.5, 2.0, 3.0] starting at center 2.0x
        XCTAssertEqual(PlayerSpeedBoostPolicy.availableBoostRates(for: .x075), [1.5, 2.0, 3.0])
        XCTAssertEqual(PlayerSpeedBoostPolicy.availableBoostRates(for: .x10), [1.5, 2.0, 3.0])
        XCTAssertEqual(PlayerSpeedBoostPolicy.availableBoostRates(for: .x125), [1.5, 2.0, 3.0])
        var current = 2.0
        // Center stays at 2.0x
        current = PlayerSpeedBoostPolicy.resolvedBoostRate(
            forHorizontalOffset: 0, baselineRate: .x10, currentRate: current)
        XCTAssertEqual(current, 2.0)
        // Sliding left past -36pt steps down to 1.5x
        current = PlayerSpeedBoostPolicy.resolvedBoostRate(
            forHorizontalOffset: -36, baselineRate: .x10, currentRate: current)
        XCTAssertEqual(current, 1.5)
        // Near -36pt boundary within hysteresis margin (-36 ..< -30) stays at 1.5x
        current = PlayerSpeedBoostPolicy.resolvedBoostRate(
            forHorizontalOffset: -32, baselineRate: .x10, currentRate: current)
        XCTAssertEqual(current, 1.5)
        // Sliding further left clamps at 1.5x
        current = PlayerSpeedBoostPolicy.resolvedBoostRate(
            forHorizontalOffset: -72, baselineRate: .x10, currentRate: current)
        XCTAssertEqual(current, 1.5)
        // Returning to center restores 2.0x
        current = PlayerSpeedBoostPolicy.resolvedBoostRate(
            forHorizontalOffset: 0, baselineRate: .x10, currentRate: current)
        XCTAssertEqual(current, 2.0)
        // Sliding right past +36pt steps up to 3.0x
        current = PlayerSpeedBoostPolicy.resolvedBoostRate(
            forHorizontalOffset: 36, baselineRate: .x10, currentRate: current)
        XCTAssertEqual(current, 3.0)
        // Near +36pt boundary within hysteresis margin (30 < deltaX <= 36) stays at 3.0x
        current = PlayerSpeedBoostPolicy.resolvedBoostRate(
            forHorizontalOffset: 32, baselineRate: .x10, currentRate: current)
        XCTAssertEqual(current, 3.0)
        // Sliding further right clamps at 3.0x
        current = PlayerSpeedBoostPolicy.resolvedBoostRate(
            forHorizontalOffset: 72, baselineRate: .x10, currentRate: current)
        XCTAssertEqual(current, 3.0)
        // Returning to center restores 2.0x
        current = PlayerSpeedBoostPolicy.resolvedBoostRate(
            forHorizontalOffset: 0, baselineRate: .x10, currentRate: current)
        XCTAssertEqual(current, 2.0)
        // Baseline 1.5x unlocks [2.0, 3.0] starting at 2.0x
        XCTAssertEqual(PlayerSpeedBoostPolicy.availableBoostRates(for: .x15), [2.0, 3.0])
        let from15Left = PlayerSpeedBoostPolicy.resolvedBoostRate(
            forHorizontalOffset: -80, baselineRate: .x15, currentRate: 2.0)
        XCTAssertEqual(from15Left, 2.0)
        let from15Right = PlayerSpeedBoostPolicy.resolvedBoostRate(
            forHorizontalOffset: 36, baselineRate: .x15, currentRate: 2.0)
        XCTAssertEqual(from15Right, 3.0)
        // Baseline 2.0x unlocks [3.0] starting at 3.0x and clamps on both sides
        XCTAssertEqual(PlayerSpeedBoostPolicy.availableBoostRates(for: .x20), [3.0])
        XCTAssertEqual(
            PlayerSpeedBoostPolicy.resolvedBoostRate(forHorizontalOffset: -80, baselineRate: .x20, currentRate: 3.0),
            3.0)
        XCTAssertEqual(
            PlayerSpeedBoostPolicy.resolvedBoostRate(forHorizontalOffset: 80, baselineRate: .x20, currentRate: 3.0),
            3.0)
    }
    @MainActor func testLockingThreeTimesSpeedAndRestoringLockedStateSnapshot() {
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "3x Lock Snapshot Probe", referer: "https://www.bilibili.com",
            engine: engine)
        defer { player.stop() }
        player.setPlaybackRate(.x10)
        engine.onPlaybackStateChange?(.playing)

        let model = PlayerSpeedBoostModel()
        XCTAssertNil(model.lockedStateSnapshot)
        XCTAssertTrue(model.beginIfNeeded(playerViewModel: player, isSurfacePlaying: true, hidePlaybackControls: {}))
        XCTAssertNil(model.lockedStateSnapshot)
        model.updateGestureOffset(horizontalOffset: 36, verticalOffset: -60, playerViewModel: player)
        XCTAssertEqual(player.playbackRate, .x30)
        XCTAssertEqual(model.displayedRate, .x30)
        XCTAssertEqual(model.displayedRateTitle, "3x")
        XCTAssertTrue(model.isLockTargetHighlighted)

        model.end(reason: .gestureEnded, playerViewModel: player, showPlaybackControls: {})
        XCTAssertEqual(model.phase, .locked)
        XCTAssertEqual(player.playbackRate, .x30)
        XCTAssertEqual(model.lockedStateSnapshot?.restoredRate, .x10)
        XCTAssertEqual(model.lockedStateSnapshot?.activeBoostRate, 3.0)

        let restoredEngine = PlayerLifecycleEngineSpy(isPlaying: true)
        let restoredPlayer = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "Restored 3x Probe", referer: "https://www.bilibili.com",
            engine: restoredEngine)
        defer { restoredPlayer.stop() }
        restoredPlayer.setPlaybackRate(.x30)
        let restoredModel = PlayerSpeedBoostModel()
        restoredModel.restoreLockedState(restoredRate: .x10, activeBoostRate: 3.0, playerViewModel: restoredPlayer)
        XCTAssertEqual(restoredModel.phase, .locked)
        XCTAssertEqual(restoredModel.displayedRate, .x30)
        XCTAssertEqual(restoredModel.displayedRateValue, 3.0)
        XCTAssertEqual(restoredModel.displayedRateTitle, "3x")
        XCTAssertFalse(restoredModel.isLockTargetHighlighted)
        XCTAssertEqual(restoredModel.lockedStateSnapshot?.restoredRate, .x10)
        XCTAssertEqual(restoredModel.lockedStateSnapshot?.activeBoostRate, 3.0)

        restoredModel.unlock(playerViewModel: restoredPlayer) {}
        XCTAssertEqual(restoredPlayer.playbackRate, .x10)
        XCTAssertNil(restoredModel.lockedStateSnapshot)
        XCTAssertEqual(restoredEngine.syncPlaybackRateMetadataRates.last, 1.0)

        model.unlock(playerViewModel: player) {}
        XCTAssertEqual(player.playbackRate, .x10)
        XCTAssertNil(model.lockedStateSnapshot)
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
    @MainActor func testLockedIndicatorPrimaryTextOmitsCancelHint() {
        let locked = PlayerSpeedBoostIndicator(phase: .locked, displayedRate: .x20, displayedRateTitle: "2x")
        XCTAssertEqual(locked.primaryText, "2x")
        let locked15 = PlayerSpeedBoostIndicator(phase: .locked, displayedRate: .x15, displayedRateTitle: "1.5x")
        XCTAssertEqual(locked15.primaryText, "1.5x")
        let boosting = PlayerSpeedBoostIndicator(phase: .boosting, displayedRate: .x20, displayedRateTitle: "2x")
        XCTAssertEqual(boosting.primaryText, "2x")
        let restoring = PlayerSpeedBoostIndicator(phase: .restoring, displayedRate: .x10, displayedRateTitle: "1x")
        XCTAssertEqual(restoring.primaryText, "1x")
    }
    @MainActor func testLockedSpeedBoostPersistsAcrossTransientInterruptionsAndClearsOnExplicitOrTerminalEvents() {
        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "Locked Persistence Probe", referer: "https://www.bilibili.com",
            engine: engine)
        defer { player.stop() }
        player.setPlaybackRate(.x10)
        engine.onPlaybackStateChange?(.playing)
        let model = player.speedBoostModel
        XCTAssertTrue(model.beginIfNeeded(playerViewModel: player, isSurfacePlaying: true, hidePlaybackControls: {}))
        model.updateGestureOffset(horizontalOffset: 0, verticalOffset: -60, playerViewModel: player)
        model.end(reason: .gestureEnded, playerViewModel: player, showPlaybackControls: {})
        XCTAssertEqual(model.phase, .locked)
        XCTAssertEqual(player.playbackRate, .x20)
        XCTAssertEqual(engine.syncPlaybackRateMetadataRates.last, 2.0)
        let pipInvalidationsAfterLock = engine.invalidatePictureInPicturePlaybackStateCallCount
        XCTAssertGreaterThan(pipInvalidationsAfterLock, 0)

        // All transient interruptions (seek, rotation/layout, background, disappear) preserve locked speed.
        for reason in [
            PlayerSpeedBoostEndReason.supersededBySeek,
            .systemInterrupted,
            .background,
            .disappear,
            .gestureEnded,
        ] {
            model.end(reason: reason, playerViewModel: player, showPlaybackControls: {})
            XCTAssertEqual(model.phase, .locked, "Locked boost must survive \(reason.rawValue)")
            XCTAssertEqual(player.playbackRate, .x20, "Locked rate must survive \(reason.rawValue)")
        }

        // Unlocking restores baseline and syncs restored rate metadata.
        model.unlock(playerViewModel: player) {}
        XCTAssertEqual(model.phase, .restoring)
        XCTAssertEqual(player.playbackRate, .x10)
        XCTAssertEqual(engine.syncPlaybackRateMetadataRates.last, 1.0)
        XCTAssertGreaterThan(engine.invalidatePictureInPicturePlaybackStateCallCount, pipInvalidationsAfterLock)

        // Explicit rate change clears locked boost without reverting to baseline.
        XCTAssertTrue(model.beginIfNeeded(playerViewModel: player, isSurfacePlaying: true, hidePlaybackControls: {}))
        model.updateGestureOffset(horizontalOffset: 0, verticalOffset: -60, playerViewModel: player)
        model.end(reason: .gestureEnded, playerViewModel: player, showPlaybackControls: {})
        XCTAssertEqual(model.phase, .locked)
        XCTAssertEqual(player.playbackRate, .x20)
        player.setPlaybackRate(.x15)
        XCTAssertEqual(model.phase, .idle)
        XCTAssertEqual(player.playbackRate, .x15)

        // Explicit selection of the same locked rate also clears the locked pill.
        XCTAssertTrue(model.beginIfNeeded(playerViewModel: player, isSurfacePlaying: true, hidePlaybackControls: {}))
        model.updateGestureOffset(horizontalOffset: 0, verticalOffset: -60, playerViewModel: player)
        model.end(reason: .gestureEnded, playerViewModel: player, showPlaybackControls: {})
        XCTAssertEqual(model.phase, .locked)
        player.setPlaybackRate(.x20)
        XCTAssertEqual(model.phase, .idle)
        XCTAssertEqual(player.playbackRate, .x20)

        // Active (unlocked) boosting still cancels on transient interruptions and restores baseline.
        player.setPlaybackRate(.x10)
        for reason in [
            PlayerSpeedBoostEndReason.systemInterrupted,
            .background,
            .disappear,
            .supersededBySeek,
        ] {
            XCTAssertTrue(model.beginIfNeeded(playerViewModel: player, isSurfacePlaying: true, hidePlaybackControls: {}))
            XCTAssertEqual(model.phase, .boosting)
            XCTAssertEqual(player.playbackRate, .x20)
            model.end(reason: reason, playerViewModel: player, showPlaybackControls: {})
            XCTAssertEqual(model.phase, .restoring, "Active boosting must cancel on \(reason.rawValue)")
            XCTAssertEqual(player.playbackRate, .x10, "Active boosting must restore baseline on \(reason.rawValue)")
        }

        // Stopping the player ends a locked speed boost via .terminated.
        XCTAssertTrue(model.beginIfNeeded(playerViewModel: player, isSurfacePlaying: true, hidePlaybackControls: {}))
        model.updateGestureOffset(horizontalOffset: 0, verticalOffset: -60, playerViewModel: player)
        model.end(reason: .gestureEnded, playerViewModel: player, showPlaybackControls: {})
        XCTAssertEqual(model.phase, .locked)
        player.stop()
        XCTAssertNotEqual(model.phase, .locked)
        XCTAssertNotEqual(model.phase, .boosting)
    }
    @MainActor func testApplyDefaultPlaybackRateRunsOnceAndFullscreenLifecyclePreservesLockedSpeed() {
        let suiteName = "cc.bili.tests.SpeedBoostLifecycle.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let libraryStore = LibraryStore(userDefaults: defaults)
        libraryStore.setDefaultPlaybackRate(1.25)
        let dependencies = AppDependencies()

        let engine = PlayerLifecycleEngineSpy(isPlaying: true)
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "Fullscreen Locked Speed Probe", referer: "https://www.bilibili.com",
            engine: engine)
        defer { player.stop() }
        engine.onPlaybackStateChange?(.playing)

        let surfaceState = PlayerSurfaceStateModel(viewModel: player)
        let visibility = PlayerPlaybackControlsVisibilityModel()
        let rotationSnap = PlayerRotationTransitionSnapshotModel()
        let seekSnap = PlayerRotationTransitionSnapshotModel()
        let bgSnap = PlayerRotationTransitionSnapshotModel()
        let seekPreview = PlayerSeekPreviewModel()
        let progressCoordinator = PlayerPlaybackProgressCoordinator()
        let progressReporter = PlayerPlaybackProgressReporter()

        func makeLifecycle(isFullscreen: Bool, isTransitioning: Bool) -> BiliPlayerLifecycleActions {
            let config = BiliPlayerViewConfiguration(
                presentation: isFullscreen ? .fullScreen : .embedded,
                showsNavigationChrome: false, showsPlaybackControls: true, showsStartupLoadingIndicator: false,
                pausesOnDisappear: false, surfaceOverlay: nil, controlsAccessory: nil,
                topLeadingControlsAccessory: nil, controlsBottomLift: 0, isDanmakuEnabled: false,
                onToggleDanmaku: nil, onShowDanmakuSettings: nil, isSecondaryControlsPresented: false,
                durationHint: 120, embeddedAspectRatio: 16 / 9, ignoresContainerSafeArea: true,
                keepsPlayerSurfaceStable: true,
                fullscreenMode: isFullscreen ? .landscape(.landscapeLeft) : nil,
                isLayoutTransitioning: isTransitioning, usesLiveSurfaceDuringLayoutTransition: true,
                disablesSurfaceImplicitLayoutAnimations: true, showsRotationTransitionSnapshot: false,
                onPrepareForUserSeek: nil, onRequestFullscreen: nil, onExitFullscreen: nil,
                allowsPlaybackActivation: { true })
            return BiliPlayerViewRuntimeContextBuilder(
                dependencies: dependencies, libraryStore: libraryStore, viewModel: player,
                surfaceState: surfaceState, playbackControlsVisibility: visibility,
                rotationTransitionSnapshotModel: rotationSnap, seekTransitionSnapshotModel: seekSnap,
                appBackgroundRecoverySnapshotModel: bgSnap, speedBoostModel: player.speedBoostModel,
                seekPreviewModel: seekPreview, playbackProgressCoordinator: progressCoordinator,
                progressReporter: progressReporter, historyVideo: nil, historyCID: nil, historyDuration: nil,
                configuration: config, isPictureInPictureEnabled: true, videoGravity: .resizeAspect,
                holdCurrentFrameForSeek: {}, prepareUserSeekWarmup: { _, _ in }, resetPreparedScrubProgress: {}
            ).context.lifecycleActions
        }

        // First appear applies the user's configured default playback rate once.
        let inlineLifecycle = makeLifecycle(isFullscreen: false, isTransitioning: false)
        inlineLifecycle.onAppear()
        XCTAssertEqual(player.playbackRate, .x125)

        // Lock 2.0x speed boost on the player's shared speedBoostModel.
        XCTAssertTrue(
            player.speedBoostModel.beginIfNeeded(playerViewModel: player, isSurfacePlaying: true, hidePlaybackControls: {}))
        player.speedBoostModel.updateGestureOffset(horizontalOffset: 0, verticalOffset: -60, playerViewModel: player)
        player.speedBoostModel.end(reason: .gestureEnded, playerViewModel: player, showPlaybackControls: {})
        XCTAssertEqual(player.speedBoostModel.phase, .locked)
        XCTAssertEqual(player.playbackRate, .x20)

        // Enter fullscreen (layout transition + disappear/re-appear + fullscreen/presentation change + player rebind).
        let enteringFS = makeLifecycle(isFullscreen: true, isTransitioning: true)
        enteringFS.onLayoutTransitionChanged(true)
        enteringFS.onDisappear()
        let activeFS = makeLifecycle(isFullscreen: true, isTransitioning: false)
        activeFS.onAppear()
        activeFS.onFullscreenActiveChanged()
        activeFS.onPresentationChanged()
        activeFS.onLayoutTransitionChanged(false)
        activeFS.onPlayerChanged()
        XCTAssertEqual(player.speedBoostModel.phase, .locked)
        XCTAssertEqual(player.playbackRate, .x20)
        XCTAssertTrue(player.speedBoostModel.isIndicatorVisible)

        // Exit fullscreen back to inline + transient scene inactive/background.
        let exitingFS = makeLifecycle(isFullscreen: false, isTransitioning: true)
        exitingFS.onLayoutTransitionChanged(true)
        exitingFS.onDisappear()
        inlineLifecycle.onAppear()
        inlineLifecycle.onFullscreenActiveChanged()
        inlineLifecycle.onPresentationChanged()
        inlineLifecycle.onLayoutTransitionChanged(false)
        inlineLifecycle.onScenePhaseChanged(.inactive, false)
        inlineLifecycle.onScenePhaseChanged(.background, false)
        inlineLifecycle.onScenePhaseChanged(.active, true)
        XCTAssertEqual(player.speedBoostModel.phase, .locked)
        XCTAssertEqual(player.playbackRate, .x20)

        // Unlocking after fullscreen round-trip restores the 1.25x baseline.
        player.speedBoostModel.unlock(playerViewModel: player) {}
        XCTAssertEqual(player.playbackRate, .x125)

        // Also verify applyDefaultPlaybackRateIfNeeded skips if speedBoostModel is already locked before first appear.
        let freshPlayer = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "Fresh Locked Probe", referer: "https://www.bilibili.com",
            engine: PlayerLifecycleEngineSpy(isPlaying: true))
        defer { freshPlayer.stop() }
        XCTAssertTrue(
            freshPlayer.speedBoostModel.beginIfNeeded(
                playerViewModel: freshPlayer, isSurfacePlaying: true, hidePlaybackControls: {}))
        freshPlayer.speedBoostModel.updateGestureOffset(horizontalOffset: 0, verticalOffset: -60, playerViewModel: freshPlayer)
        freshPlayer.speedBoostModel.end(reason: .gestureEnded, playerViewModel: freshPlayer, showPlaybackControls: {})
        freshPlayer.applyDefaultPlaybackRateIfNeeded(.x125)
        XCTAssertEqual(freshPlayer.speedBoostModel.phase, .locked)
        XCTAssertEqual(freshPlayer.playbackRate, .x20)
    }
    @MainActor func testTemporaryPlaybackRatePreservesPitchAlgorithmAndLiftsTinyBufferMonotonically() {
        let engine = AVPlayerHLSBridgeEngine()
        defer { engine.stop() }
        let item = AVPlayerItem(url: URL(string: "https://example.com/speed-boost-probe.m3u8")!)
        let source = PlayerStreamSource(
            metricsID: "speed-boost-buffer-probe",
            videoURL: URL(string: "https://example.com/video.m4s"),
            audioURL: URL(string: "https://example.com/audio.m4s"),
            videoStream: nil, audioStream: nil, alternateVideoRenditions: [],
            referer: "https://www.bilibili.com", httpHeaders: [:], title: "Buffer Lift Probe",
            durationHint: 120, isLiveStream: false, isLiveHLS: false, liveHLSFormat: nil,
            resumeTime: 0, dynamicRange: .sdr, cdnPreference: .automatic)
        // Already-large buffer (6.0s) must never be shrunk by temporary rate switches.
        engine.debugInstallCurrentItemForRateTest(
            item, preferredForwardBufferDuration: 6.0, audioTimePitchAlgorithm: .timeDomain, source: source)
        engine.setTemporaryPlaybackRate(1.5)
        XCTAssertEqual(engine.debugDefaultRate, 1.5, accuracy: 0.001)
        XCTAssertEqual(item.audioTimePitchAlgorithm, .timeDomain)
        XCTAssertEqual(item.preferredForwardBufferDuration, 6.0, accuracy: 0.001)
        engine.setTemporaryPlaybackRate(2.0)
        XCTAssertEqual(engine.debugDefaultRate, 2.0, accuracy: 0.001)
        XCTAssertEqual(item.audioTimePitchAlgorithm, .timeDomain)
        XCTAssertEqual(item.preferredForwardBufferDuration, 6.0, accuracy: 0.001)
        // Sliding above 2.0x switches to .varispeed, and returning <= 2.0x restores .timeDomain.
        engine.setTemporaryPlaybackRate(3.0)
        XCTAssertEqual(engine.debugDefaultRate, 3.0, accuracy: 0.001)
        XCTAssertEqual(item.audioTimePitchAlgorithm, .varispeed)
        XCTAssertEqual(item.preferredForwardBufferDuration, 6.0, accuracy: 0.001)
        engine.setTemporaryPlaybackRate(2.0)
        XCTAssertEqual(engine.debugDefaultRate, 2.0, accuracy: 0.001)
        XCTAssertEqual(item.audioTimePitchAlgorithm, .timeDomain)
        XCTAssertEqual(item.preferredForwardBufferDuration, 6.0, accuracy: 0.001)
        engine.setTemporaryPlaybackRate(1.0)
        XCTAssertEqual(engine.debugDefaultRate, 1.0, accuracy: 0.001)
        XCTAssertEqual(item.audioTimePitchAlgorithm, .timeDomain)
        XCTAssertEqual(item.preferredForwardBufferDuration, 6.0, accuracy: 0.001)

        // Tiny separated-track buffer (0.6s) must lift to highRateForwardBufferDuration at 2.0x.
        item.preferredForwardBufferDuration = 0.6
        engine.setTemporaryPlaybackRate(2.0)
        XCTAssertGreaterThanOrEqual(
            item.preferredForwardBufferDuration, PlaybackEnvironment.current.highRateForwardBufferDuration - 0.001)
        XCTAssertEqual(item.audioTimePitchAlgorithm, .timeDomain)

        // Keep-up KVO must not call beginPlayback when player is already playing at the target rate.
        XCTAssertFalse(
            AVPlayerHLSBridgeEngine.shouldTriggerBeginPlaybackOnKeepUp(
                timeControlStatus: .playing, actualRate: 2.0, targetRate: 2.0))
        XCTAssertTrue(
            AVPlayerHLSBridgeEngine.shouldTriggerBeginPlaybackOnKeepUp(
                timeControlStatus: .playing, actualRate: 1.0, targetRate: 2.0))
        XCTAssertTrue(
            AVPlayerHLSBridgeEngine.shouldTriggerBeginPlaybackOnKeepUp(
                timeControlStatus: .waitingToPlayAtSpecifiedRate, actualRate: 0.0, targetRate: 2.0))
        XCTAssertTrue(
            AVPlayerHLSBridgeEngine.shouldTriggerBeginPlaybackOnKeepUp(
                timeControlStatus: .paused, actualRate: 0.0, targetRate: 1.0))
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
            onVerticalAdjustmentEnded: { _ in }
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
    @MainActor func testReleaseRestoresDirectlyToBaselineInSingleStep() {
        XCTAssertEqual(PlayerSpeedBoostPolicy.releaseDecelerationSteps(from: 2.0, to: 1.0), [1.0])
        XCTAssertEqual(PlayerSpeedBoostPolicy.releaseDecelerationSteps(from: 1.25, to: 1.0), [1.0])

        let engine = AVPlayerHLSBridgeEngine()
        defer { engine.stop() }
        let player = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "Direct Release Probe", referer: "https://www.bilibili.com",
            engine: engine)
        defer { player.stop() }
        player.setPlaybackRate(.x10)
        engine.onPlaybackStateChange?(.playing)
        let model = player.speedBoostModel
        XCTAssertTrue(model.beginIfNeeded(playerViewModel: player, isSurfacePlaying: true, hidePlaybackControls: {}))
        XCTAssertEqual(engine.debugDefaultRate, 2.0, accuracy: 0.001)
        model.end(reason: .gestureEnded, playerViewModel: player, showPlaybackControls: {})
        // Both logical rate and engine defaultRate restore directly in one clean step (no 3-step ramp).
        XCTAssertEqual(player.playbackRate, .x10)
        XCTAssertEqual(engine.debugDefaultRate, 1.0, accuracy: 0.001)
    }
    @MainActor func testDefaultPlayerRenderingEngineRouting() {
        let liveEngine = DefaultPlayerRenderingEngine.make(
            preference: .mpv, isLiveStream: true, playbackContentMode: .video, prefersAirPlay: false)
        defer { liveEngine.stop() }
        XCTAssertTrue(liveEngine is AVPlayerHLSBridgeEngine)
        XCTAssertTrue(liveEngine.prefersLocalHLSWarmup)

        let audioOnlyEngine = DefaultPlayerRenderingEngine.make(
            preference: .mpv, isLiveStream: false, playbackContentMode: .audioOnly, prefersAirPlay: false)
        defer { audioOnlyEngine.stop() }
        XCTAssertTrue(audioOnlyEngine is AVPlayerHLSBridgeEngine)

        let airPlayEngine = DefaultPlayerRenderingEngine.make(
            preference: .mpv, isLiveStream: false, playbackContentMode: .video, prefersAirPlay: true)
        defer { airPlayEngine.stop() }
        XCTAssertTrue(airPlayEngine is AVPlayerHLSBridgeEngine)

        let vodAVPlayerEngine = DefaultPlayerRenderingEngine.make(
            preference: .avPlayer, isLiveStream: false, playbackContentMode: .video, prefersAirPlay: false)
        defer { vodAVPlayerEngine.stop() }
        XCTAssertTrue(vodAVPlayerEngine is AVPlayerHLSBridgeEngine)

        let vodMPVEngine = DefaultPlayerRenderingEngine.make(
            preference: .mpv, isLiveStream: false, playbackContentMode: .video, prefersAirPlay: false)
        defer { vodMPVEngine.stop() }
        #if canImport(Libmpv)
            XCTAssertTrue(vodMPVEngine is MPVPlayerRenderingEngine)
            XCTAssertFalse(vodMPVEngine.prefersLocalHLSWarmup)
        #else
            XCTAssertTrue(vodMPVEngine is AVPlayerHLSBridgeEngine)
        #endif
    }
    @MainActor func testExitPictureInPictureIneligibleWhenEngineDoesNotSupportPictureInPicture() {
        let avEngine = AVPlayerHLSBridgeEngine()
        let avPlayer = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "AVPlayer PiP Eligible Probe", referer: "https://www.bilibili.com",
            engine: avEngine)
        defer { avPlayer.stop() }
        avEngine.onPlaybackStateChange?(.playing)
        XCTAssertTrue(avEngine.canHandOffToSystemPictureInPicture)
        XCTAssertTrue(avPlayer.isEligibleForExitPictureInPicture)

        #if canImport(Libmpv)
            let mpvEngine = MPVPlayerRenderingEngine()
            let mpvPlayer = PlayerStateViewModel(
                videoURL: nil, audioURL: nil, title: "MPV PiP Ineligible Probe", referer: "https://www.bilibili.com",
                engine: mpvEngine)
            defer { mpvPlayer.stop() }
            mpvEngine.onPlaybackStateChange?(.playing)
            XCTAssertFalse(mpvEngine.canHandOffToSystemPictureInPicture)
            XCTAssertFalse(mpvPlayer.isEligibleForExitPictureInPicture)
        #endif
    }
}
