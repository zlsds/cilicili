import CoreGraphics
import UIKit
import XCTest

@testable import bili

final class PlayerDoubleTapGesturePolicyTests: XCTestCase {
    func testAcceptsEntireVideoSurfaceForPlaybackToggle() {
        XCTAssertTrue(PlayerDoubleTapGesturePolicy.shouldTogglePlayback(locationX: 0, width: 400))
        XCTAssertTrue(PlayerDoubleTapGesturePolicy.shouldTogglePlayback(locationX: 100, width: 400))
        XCTAssertTrue(PlayerDoubleTapGesturePolicy.shouldTogglePlayback(locationX: 399, width: 400))
        XCTAssertTrue(PlayerDoubleTapGesturePolicy.shouldTogglePlayback(locationX: 400, width: 400))
    }
    func testIgnoresTapOutsideVideoSurface() {
        XCTAssertFalse(PlayerDoubleTapGesturePolicy.shouldTogglePlayback(locationX: -1, width: 400))
        XCTAssertFalse(PlayerDoubleTapGesturePolicy.shouldTogglePlayback(locationX: 401, width: 400))
    }
    func testIgnoresTapWithoutUsableWidth() {
        XCTAssertFalse(PlayerDoubleTapGesturePolicy.shouldTogglePlayback(locationX: 10, width: 0))
    }
    @MainActor func testTwoFingerDoubleTapConfiguresAndRespectsHandlerAndScreenLock() {
        var toggleCount = 0
        let clock = PlayerPlaybackClock()
        let hostView = UIView(frame: CGRect(x: 0, y: 0, width: 400, height: 225))
        func makeOverlay(isScreenLocked: Bool, onTwoFingerDoubleTap: (() -> Void)?) -> BiliPlayerUIKitSurfaceGestureOverlay {
            BiliPlayerUIKitSurfaceGestureOverlay(
                clock: clock, durationHint: 120, canSeek: true, allowsDoubleTapPlaybackToggle: true,
                onSingleTap: {}, onDoubleTap: {}, onTwoFingerDoubleTap: onTwoFingerDoubleTap,
                onBeginSpeedBoost: { false }, onUpdateSpeedBoost: { _, _ in }, onEndSpeedBoost: { _ in },
                onHorizontalSeekStart: { _ in }, onHorizontalSeekChanged: { _, _ in },
                onHorizontalSeekEnded: { _ in }, onHorizontalSeekCancelled: {},
                onHorizontalSeekCancelPendingChanged: { _ in }, threeZoneVerticalGestureEnabled: true,
                pinchFullscreenGestureEnabled: true, isFullscreenActive: false, isScreenLocked: isScreenLocked,
                onLockedSingleTap: nil, onRequestFullscreen: nil, onExitFullscreen: nil,
                systemValueProvider: { _ in nil }, onVerticalAdjustmentBegan: { _, _ in },
                onVerticalAdjustmentChanged: { _, _ in }, onVerticalAdjustmentEnded: { _ in })
        }

        let enabledOverlay = makeOverlay(isScreenLocked: false) { toggleCount += 1 }
        let coordinator = enabledOverlay.makeCoordinator()
        coordinator.install(on: hostView)

        let recognizer = coordinator.debugTwoFingerDoubleTapGesture
        XCTAssertEqual(recognizer.numberOfTouchesRequired, 2)
        XCTAssertEqual(recognizer.numberOfTapsRequired, 2)
        XCTAssertTrue(recognizer.isEnabled)
        XCTAssertTrue(coordinator.gestureRecognizerShouldBegin(recognizer))

        coordinator.debugTriggerTwoFingerDoubleTap()
        XCTAssertEqual(toggleCount, 1)

        let lockedOverlay = makeOverlay(isScreenLocked: true) { toggleCount += 1 }
        coordinator.update(parent: lockedOverlay, on: hostView)
        XCTAssertFalse(recognizer.isEnabled)
        XCTAssertFalse(coordinator.gestureRecognizerShouldBegin(recognizer))
        coordinator.debugTriggerTwoFingerDoubleTap()
        XCTAssertEqual(toggleCount, 1)

        let disabledOverlay = makeOverlay(isScreenLocked: false, onTwoFingerDoubleTap: nil)
        coordinator.update(parent: disabledOverlay, on: hostView)
        XCTAssertFalse(recognizer.isEnabled)
        XCTAssertFalse(coordinator.gestureRecognizerShouldBegin(recognizer))
    }
}
