import XCTest

@testable import bili

@MainActor final class PlaybackDisplayWakeTests: XCTestCase {
    func testOnlyAnEstablishedForegroundLocalVideoKeepsDisplayAwake() {
        XCTAssertTrue(keepsAwake())
        XCTAssertFalse(keepsAwake(wantsPlayback: false))
        XCTAssertFalse(keepsAwake(hasPresentedVideo: false))
        XCTAssertFalse(keepsAwake(isLocalVideo: false)) // Listen-only or external playback
        XCTAssertFalse(keepsAwake(isInPictureInPicture: true))
        XCTAssertFalse(keepsAwake(isForegroundSurface: false)) // Background, inactive scene, or detached surface
    }

    func testPauseEndFailureAndPrewarmReleaseTheDisplay() {
        let inactivePhases: [PlayerPlaybackPhase] = [
            .idle, .preparing, .ready, .waitingForFirstFrame, .paused, .ended, .failed(nil),
        ]
        for phase in inactivePhases {
            XCTAssertFalse(keepsAwake(phase: phase), "\(phase)")
        }
    }

    func testResumingVideoKeepsTheDisplayAwakeThroughShortPlaybackInterruptions() {
        for phase in [PlayerPlaybackPhase.buffering, .seeking, .recovering] {
            XCTAssertTrue(keepsAwake(phase: phase), "\(phase)")
            XCTAssertFalse(keepsAwake(phase: phase, wantsPlayback: false), "\(phase)")
        }
    }

    func testSetsTheAppTimerOnlyWhenTheEffectiveRequestChanges() {
        var changes: [Bool] = []
        let coordinator = PlaybackDisplayWakeCoordinator(
            isIdleTimerDisabled: { changes.last ?? false }, setIdleTimerDisabled: { changes.append($0) })
        coordinator.updatePlayback(keepsAwake: false)
        coordinator.updatePlayback(keepsAwake: true)
        coordinator.updatePlayback(keepsAwake: true)
        coordinator.updatePlayback(keepsAwake: false)
        coordinator.updatePlayback(keepsAwake: false)
        XCTAssertEqual(changes, [true, false])
    }

    func testOneDiagnosticCannotCancelAnotherOrRestoreAStalePlaybackRequest() {
        var changes: [Bool] = []
        let coordinator = PlaybackDisplayWakeCoordinator(
            isIdleTimerDisabled: { changes.last ?? false }, setIdleTimerDisabled: { changes.append($0) })
        coordinator.updatePlayback(keepsAwake: true)
        var first: PlaybackDisplayWakeCoordinator.DiagnosticLease? = coordinator.acquireDiagnosticWake()
        var second: PlaybackDisplayWakeCoordinator.DiagnosticLease? = coordinator.acquireDiagnosticWake()
        XCTAssertNotNil(first)
        XCTAssertNotNil(second)

        first = nil
        XCTAssertEqual(changes, [true])
        coordinator.updatePlayback(keepsAwake: false)
        XCTAssertEqual(changes, [true])
        second = nil
        XCTAssertEqual(changes, [true, false])
    }

    func testFinishingDiagnosticsDoesNotReleaseTheActiveVideoRequest() {
        var changes: [Bool] = []
        let coordinator = PlaybackDisplayWakeCoordinator(
            isIdleTimerDisabled: { changes.last ?? false }, setIdleTimerDisabled: { changes.append($0) })
        var diagnostic: PlaybackDisplayWakeCoordinator.DiagnosticLease? = coordinator.acquireDiagnosticWake()
        XCTAssertNotNil(diagnostic)
        coordinator.updatePlayback(keepsAwake: true)
        diagnostic = nil
        XCTAssertEqual(changes, [true])
        coordinator.updatePlayback(keepsAwake: false)
        XCTAssertEqual(changes, [true, false])
    }

    func testLeavesAnExternallyDisabledTimerUnchangedThenAcquiresWhenAvailable() {
        var systemTimerDisabled = true
        var changes: [Bool] = []
        let coordinator = PlaybackDisplayWakeCoordinator(
            isIdleTimerDisabled: { systemTimerDisabled },
            setIdleTimerDisabled: {
                changes.append($0)
                systemTimerDisabled = $0
            })
        var diagnostic: PlaybackDisplayWakeCoordinator.DiagnosticLease? = coordinator.acquireDiagnosticWake()
        XCTAssertNotNil(diagnostic)
        coordinator.updatePlayback(keepsAwake: true)
        diagnostic = nil
        coordinator.updatePlayback(keepsAwake: false)
        XCTAssertTrue(systemTimerDisabled)
        XCTAssertTrue(changes.isEmpty)

        systemTimerDisabled = false
        coordinator.updatePlayback(keepsAwake: true)
        coordinator.updatePlayback(keepsAwake: false)
        XCTAssertEqual(changes, [true, false])
        XCTAssertFalse(systemTimerDisabled)
    }

    private func keepsAwake(
        phase: PlayerPlaybackPhase = .playing, wantsPlayback: Bool = true, hasPresentedVideo: Bool = true,
        isLocalVideo: Bool = true, isInPictureInPicture: Bool = false, isForegroundSurface: Bool = true
    ) -> Bool {
        PlaybackDisplayWakePolicy.shouldKeepAwake(
            phase: phase, wantsPlayback: wantsPlayback, hasPresentedVideo: hasPresentedVideo,
            isLocalVideo: isLocalVideo, isInPictureInPicture: isInPictureInPicture, isForegroundSurface: isForegroundSurface)
    }
}
