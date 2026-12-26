import AppKit
import QuartzCore
import XCTest
@testable import CiliciliMac

final class SpeedBoostAndFullscreenLayerTests: XCTestCase {
    private func makeContext(
        activationID: UUID = UUID(),
        mediaID: String? = "bv1",
        cid: Int? = 1,
        isReady: Bool = true,
        windowIsKey: Bool = true,
        videoSurfaceEligible: Bool = true,
        canSeek: Bool = true,
        canPinchFullscreen: Bool = true,
        isPlayerFullscreen: Bool = false,
        position: Double = 20,
        duration: Double = 100,
        surfaceWidth: CGFloat = 400,
        isPlaying: Bool = true,
        isLiveStream: Bool = false,
        isTerminated: Bool = false,
        currentRate: Double = 1.0
    ) -> MacPlayerGestureContext {
        MacPlayerGestureContext(
            activationID: activationID,
            scope: .init(mediaID: mediaID, cid: cid, isReady: isReady),
            windowIsKey: windowIsKey,
            videoSurfaceEligible: videoSurfaceEligible,
            canSeek: canSeek,
            canPinchFullscreen: canPinchFullscreen,
            isPlayerFullscreen: isPlayerFullscreen,
            position: position,
            duration: duration,
            surfaceWidth: surfaceWidth,
            isPlaying: isPlaying,
            isLiveStream: isLiveStream,
            isTerminated: isTerminated,
            currentRate: currentRate
        )
    }

    func testSharedSpeedBoostPolicyMatchesMobileContract() {
        XCTAssertEqual(PlayerSpeedBoostPolicy.minimumPressDuration, 0.20, accuracy: 0.001)
        XCTAssertEqual(PlayerSpeedBoostPolicy.allowableMovement, 32, accuracy: 0.001)
        XCTAssertEqual(
            PlayerSpeedBoostPolicy.rejectionReason(
                isTerminated: true, isLiveStream: false, isPlaying: true, currentRate: 1.0),
            .terminated)
        XCTAssertEqual(
            PlayerSpeedBoostPolicy.rejectionReason(
                isTerminated: false, isLiveStream: true, isPlaying: true, currentRate: 1.0),
            .live)
        XCTAssertEqual(
            PlayerSpeedBoostPolicy.rejectionReason(
                isTerminated: false, isLiveStream: false, isPlaying: false, currentRate: 1.0),
            .paused)
        XCTAssertEqual(
            PlayerSpeedBoostPolicy.rejectionReason(
                isTerminated: false, isLiveStream: false, isPlaying: true, currentRate: 3.0),
            .alreadyAtMaximumRate)
        XCTAssertNil(
            PlayerSpeedBoostPolicy.rejectionReason(
                isTerminated: false, isLiveStream: false, isPlaying: true, currentRate: 2.0))
        XCTAssertEqual(PlayerSpeedBoostPolicy.defaultBoostRate(forBaseline: 0.5), 2.0)
        XCTAssertEqual(PlayerSpeedBoostPolicy.defaultBoostRate(forBaseline: 1.0), 2.0)
        XCTAssertEqual(PlayerSpeedBoostPolicy.defaultBoostRate(forBaseline: 1.5), 2.0)
        XCTAssertEqual(PlayerSpeedBoostPolicy.defaultBoostRate(forBaseline: 2.0), 3.0)
        XCTAssertFalse(PlayerSpeedBoostPolicy.allowsGestureStart(at: 8, containerWidth: 390))
        XCTAssertFalse(PlayerSpeedBoostPolicy.allowsGestureStart(at: 382, containerWidth: 390))
        XCTAssertTrue(PlayerSpeedBoostPolicy.allowsGestureStart(at: 195, containerWidth: 390))
        XCTAssertEqual(
            PlayerSpeedBoostPolicy.resolvedBoostRate(forHorizontalOffset: -36, baselineRate: 1.0, currentRate: 2.0),
            1.5)
        XCTAssertEqual(
            PlayerSpeedBoostPolicy.resolvedBoostRate(forHorizontalOffset: -32, baselineRate: 1.0, currentRate: 1.5),
            1.5)
        XCTAssertEqual(
            PlayerSpeedBoostPolicy.resolvedBoostRate(forHorizontalOffset: 36, baselineRate: 1.0, currentRate: 2.0),
            3.0)
        XCTAssertEqual(
            PlayerSpeedBoostPolicy.resolvedBoostRate(forHorizontalOffset: 32, baselineRate: 1.0, currentRate: 3.0),
            3.0)
        XCTAssertTrue(PlayerSpeedBoostPolicy.isLockTargetHighlighted(forVerticalOffset: -40, currentlyHighlighted: false))
        XCTAssertTrue(PlayerSpeedBoostPolicy.isLockTargetHighlighted(forVerticalOffset: 40, currentlyHighlighted: false))
        XCTAssertTrue(PlayerSpeedBoostPolicy.isLockTargetHighlighted(forVerticalOffset: -32, currentlyHighlighted: true))
        XCTAssertFalse(PlayerSpeedBoostPolicy.isLockTargetHighlighted(forVerticalOffset: -24, currentlyHighlighted: true))
    }

    func testLongPressBoostAndReleaseRestoresExactBaselineRate() {
        var adapter = MacPlayerGestureAdapter()
        let activation = UUID()
        let context = makeContext(activationID: activation, currentRate: 1.25)

        let began = adapter.press(phase: .began, location: CGPoint(x: 200, y: 120), context: context)
        XCTAssertTrue(began.consumed)
        XCTAssertEqual(began.speedBoostEvents, [.began(rate: 2.0, baselineRate: 1.25)])
        XCTAssertEqual(adapter.speedBoostPhase, .boosting)

        let steppedUp = adapter.press(phase: .changed, location: CGPoint(x: 240, y: 120), context: context)
        XCTAssertTrue(steppedUp.consumed)
        XCTAssertEqual(steppedUp.speedBoostEvents, [.tierChanged(rate: 3.0)])

        let ended = adapter.press(phase: .ended, location: CGPoint(x: 240, y: 120), context: context)
        XCTAssertTrue(ended.consumed)
        XCTAssertEqual(ended.speedBoostEvents, [.restored(rate: 1.25, didCommitLockedMetadata: false)])
        XCTAssertEqual(adapter.speedBoostPhase, .restoring)

        // Re-press while still in .restoring immediately boosts again from baseline 2.0x -> 3.0x.
        let ctx2x = makeContext(activationID: activation, currentRate: 2.0)
        let reboost = adapter.press(phase: .began, location: CGPoint(x: 200, y: 120), context: ctx2x)
        XCTAssertEqual(reboost.speedBoostEvents, [.began(rate: 3.0, baselineRate: 2.0)])
        let reEnd = adapter.press(phase: .ended, location: CGPoint(x: 200, y: 120), context: ctx2x)
        XCTAssertEqual(reEnd.speedBoostEvents, [.restored(rate: 2.0, didCommitLockedMetadata: false)])
    }

    func testLongPressEdgeGuardAndPausedOrLiveRejection() {
        var adapter = MacPlayerGestureAdapter()
        let edge = adapter.press(phase: .began, location: CGPoint(x: 5, y: 120), context: makeContext())
        XCTAssertFalse(edge.consumed)
        XCTAssertTrue(edge.speedBoostEvents.isEmpty)

        let paused = adapter.press(phase: .began, location: CGPoint(x: 200, y: 120), context: makeContext(isPlaying: false))
        XCTAssertFalse(paused.consumed)
        XCTAssertEqual(paused.speedBoostEvents, [.rejected(.paused)])

        let live = adapter.press(phase: .began, location: CGPoint(x: 200, y: 120), context: makeContext(isLiveStream: true))
        XCTAssertFalse(live.consumed)
        XCTAssertEqual(live.speedBoostEvents, [.rejected(.live)])

        let maxRate = adapter.press(phase: .began, location: CGPoint(x: 200, y: 120), context: makeContext(currentRate: 3.0))
        XCTAssertFalse(maxRate.consumed)
        XCTAssertEqual(maxRate.speedBoostEvents, [.rejected(.alreadyAtMaximumRate)])
    }

    func testMutualExclusionWithScrubAndPinch() {
        var adapter = MacPlayerGestureAdapter()
        let activation = UUID()
        let context = makeContext(activationID: activation)

        // Active scrub blocks long-press.
        _ = adapter.scroll(.init(phase: .began, precise: true, deltaX: 0, deltaY: 0, invertedFromDevice: true, timestamp: 1), context: context)
        let scrub = adapter.scroll(.init(phase: .changed, precise: true, deltaX: -20, deltaY: 0, invertedFromDevice: true, timestamp: 1.1), context: context)
        XCTAssertNotNil(scrub.previewSeconds)
        let blockedPress = adapter.press(phase: .began, location: CGPoint(x: 200, y: 120), context: context)
        XCTAssertFalse(blockedPress.consumed)
        XCTAssertTrue(blockedPress.speedBoostEvents.isEmpty)
        _ = adapter.scroll(.init(phase: .ended, precise: true, deltaX: 0, deltaY: 0, invertedFromDevice: true, timestamp: 1.2), context: context)

        // Active pinch blocks long-press.
        _ = adapter.magnify(phase: .began, scale: 1.0, context: context)
        let pinchBlockedPress = adapter.press(phase: .began, location: CGPoint(x: 200, y: 120), context: context)
        XCTAssertFalse(pinchBlockedPress.consumed)
        XCTAssertEqual(adapter.speedBoostPhase, .idle)
        _ = adapter.magnify(phase: .ended, scale: 1.0, context: context)

        // Active long-press swallows scroll (no seek preview) and magnify (no fullscreen).
        let pressBegan = adapter.press(phase: .began, location: CGPoint(x: 200, y: 120), context: context)
        XCTAssertTrue(pressBegan.consumed)
        let scrollDuringBoost = adapter.scroll(.init(phase: .began, precise: true, deltaX: -40, deltaY: 0, invertedFromDevice: true, timestamp: 2), context: context)
        XCTAssertTrue(scrollDuringBoost.consumed)
        XCTAssertNil(scrollDuringBoost.previewSeconds)
        XCTAssertNil(scrollDuringBoost.committedSeconds)
        let magnifyDuringBoost = adapter.magnify(phase: .changed, scale: 1.5, context: context)
        XCTAssertTrue(magnifyDuringBoost.consumed)
        XCTAssertNil(magnifyDuringBoost.fullscreenDirection)
        _ = adapter.press(phase: .ended, location: CGPoint(x: 200, y: 120), context: context)
    }

    func testLockStateSurvivesInterruptionsAndSeekPinchButClearsOnPlayerChangeOrExplicitRate() {
        var adapter = MacPlayerGestureAdapter()
        let activation1 = UUID()
        let ctx1 = makeContext(activationID: activation1, mediaID: "bv1", cid: 1, currentRate: 1.0)

        _ = adapter.press(phase: .began, location: CGPoint(x: 200, y: 120), context: ctx1)
        let slideBoth = adapter.press(phase: .changed, location: CGPoint(x: 240, y: 70), context: ctx1)
        XCTAssertEqual(slideBoth.speedBoostEvents, [.lockHighlightChanged(true), .tierChanged(rate: 3.0)])
        let locked = adapter.press(phase: .ended, location: CGPoint(x: 240, y: 70), context: ctx1)
        XCTAssertEqual(locked.speedBoostEvents, [.locked(rate: 3.0, baselineRate: 1.0)])
        XCTAssertEqual(adapter.speedBoostPhase, .locked)

        // Focus loss, overlay block, background, disappear all preserve .locked.
        let unfocused = adapter.reset(reason: .systemInterrupted)
        XCTAssertTrue(unfocused.speedBoostEvents.isEmpty)
        XCTAssertEqual(adapter.speedBoostPhase, .locked)
        let background = adapter.reset(reason: .background)
        XCTAssertTrue(background.speedBoostEvents.isEmpty)
        XCTAssertEqual(adapter.speedBoostPhase, .locked)
        let disappear = adapter.reset(reason: .disappear)
        XCTAssertTrue(disappear.speedBoostEvents.isEmpty)
        XCTAssertEqual(adapter.speedBoostPhase, .locked)

        // Returning to the same playback keeps .locked and allows scrub + pinch.
        _ = adapter.scroll(.init(phase: .began, precise: true, deltaX: 0, deltaY: 0, invertedFromDevice: true, timestamp: 1), context: ctx1)
        let seekWhileLocked = adapter.scroll(.init(phase: .changed, precise: true, deltaX: -24, deltaY: 0, invertedFromDevice: true, timestamp: 1.1), context: ctx1)
        XCTAssertNotNil(seekWhileLocked.previewSeconds)
        XCTAssertEqual(adapter.speedBoostPhase, .locked)
        _ = adapter.scroll(.init(phase: .ended, precise: true, deltaX: 0, deltaY: 0, invertedFromDevice: true, timestamp: 1.2), context: ctx1)

        _ = adapter.magnify(phase: .began, scale: 1.0, context: ctx1)
        let pinchWhileLocked = adapter.magnify(phase: .changed, scale: 1.35, context: ctx1)
        XCTAssertEqual(pinchWhileLocked.fullscreenDirection, .enterFullscreen)
        XCTAssertEqual(adapter.speedBoostPhase, .locked)
        _ = adapter.magnify(phase: .ended, scale: 1.35, context: ctx1)

        // Unlock restores original baseline (1.0x) with didCommitLockedMetadata = true.
        let unlocked = adapter.unlockSpeedBoost()
        XCTAssertEqual(unlocked.speedBoostEvents, [.restored(rate: 1.0, didCommitLockedMetadata: true)])
        XCTAssertEqual(adapter.speedBoostPhase, .restoring)

        // Switching video ends a locked boost and restores baseline.
        _ = adapter.press(phase: .began, location: CGPoint(x: 200, y: 120), context: ctx1)
        _ = adapter.press(phase: .changed, location: CGPoint(x: 200, y: 70), context: ctx1)
        _ = adapter.press(phase: .ended, location: CGPoint(x: 200, y: 70), context: ctx1)
        XCTAssertEqual(adapter.speedBoostPhase, .locked)
        let ctx2 = makeContext(activationID: UUID(), mediaID: "bv2", cid: 2, currentRate: 1.0)
        let switched = adapter.scroll(.init(phase: .began, precise: true, deltaX: 0, deltaY: 0, invertedFromDevice: true, timestamp: 3), context: ctx2)
        XCTAssertEqual(switched.speedBoostEvents, [.restored(rate: 1.0, didCommitLockedMetadata: true)])

        // Explicit rate change clears locked state without emitting a restore.
        _ = adapter.press(phase: .began, location: CGPoint(x: 200, y: 120), context: ctx2)
        _ = adapter.press(phase: .changed, location: CGPoint(x: 200, y: 70), context: ctx2)
        _ = adapter.press(phase: .ended, location: CGPoint(x: 200, y: 70), context: ctx2)
        let cleared = adapter.clearSpeedBoostForExplicitRateChange()
        XCTAssertEqual(cleared.speedBoostEvents, [.clearedForExplicitRateChange])
        XCTAssertEqual(adapter.speedBoostPhase, .idle)

        // Termination clears locked state without emitting a rate command.
        _ = adapter.press(phase: .began, location: CGPoint(x: 200, y: 120), context: ctx2)
        _ = adapter.press(phase: .changed, location: CGPoint(x: 200, y: 70), context: ctx2)
        _ = adapter.press(phase: .ended, location: CGPoint(x: 200, y: 70), context: ctx2)
        let terminated = adapter.reset(reason: .terminated)
        XCTAssertTrue(terminated.speedBoostEvents.isEmpty)
        XCTAssertEqual(adapter.speedBoostPhase, .restoring)
    }

    func testActiveBoostCancelsOnFocusLossAndRestoresBaseline() {
        var adapter = MacPlayerGestureAdapter()
        let ctx = makeContext(currentRate: 1.5)
        _ = adapter.press(phase: .began, location: CGPoint(x: 200, y: 120), context: ctx)
        XCTAssertEqual(adapter.speedBoostPhase, .boosting)

        let focusLost = adapter.press(
            phase: .changed,
            location: CGPoint(x: 220, y: 120),
            context: makeContext(activationID: ctx.activationID, windowIsKey: false, currentRate: 1.5))
        XCTAssertEqual(focusLost.speedBoostEvents, [.restored(rate: 1.5, didCommitLockedMetadata: false)])
        XCTAssertEqual(adapter.speedBoostPhase, .restoring)
    }

    @MainActor func testMetalLayerHardeningAndHostViewReuseAcrossFullscreenGeometry() {
        let host = MacMPVMetalHostView(frame: NSRect(x: 0, y: 0, width: 720, height: 405))
        let layer = host.metalLayer
        XCTAssertEqual(layer.contentsGravity, .resizeAspect)
        layer.contentsGravity = .resize
        XCTAssertEqual(layer.contentsGravity, .resizeAspect, "MoltenVK .resize request must map to .resizeAspect")
        layer.contentsGravity = .resizeAspectFill
        XCTAssertEqual(layer.contentsGravity, .resizeAspectFill)
        layer.contentsGravity = .resizeAspect

        layer.drawableSize = CGSize(width: 1280, height: 720)
        XCTAssertEqual(layer.drawableSize, CGSize(width: 1280, height: 720))
        layer.drawableSize = CGSize(width: 1, height: 720)
        XCTAssertEqual(layer.drawableSize, CGSize(width: 1280, height: 720))
        layer.drawableSize = CGSize(width: CGFloat.nan, height: 720)
        XCTAssertEqual(layer.drawableSize, CGSize(width: 1280, height: 720))

        for key in ["bounds", "position", "contents", "contentsScale", "backgroundColor"] {
            XCTAssertTrue(layer.action(forKey: key) is NSNull, "Expected implicit animation disabled for \(key)")
        }

        XCTAssertEqual(host.layerContentsRedrawPolicy, .duringViewResize)
        XCTAssertEqual(host.layerContentsPlacement, .scaleProportionallyToFit)

        let press = host.gestureRecognizers.compactMap { $0 as? NSPressGestureRecognizer }.first
        XCTAssertNotNil(press)
        XCTAssertEqual(press?.minimumPressDuration ?? -1, PlayerSpeedBoostPolicy.minimumPressDuration, accuracy: 0.001)
        XCTAssertEqual(press?.allowableMovement ?? -1, PlayerSpeedBoostPolicy.allowableMovement, accuracy: 0.001)
        XCTAssertNotNil(host.gestureRecognizers.compactMap { $0 as? NSMagnificationGestureRecognizer }.first)

        let windowed = MacPlayerDetailGeometry.resolve(size: CGSize(width: 1120, height: 730), fullscreen: false, tab: .overview)
        let fullscreen = MacPlayerDetailGeometry.resolve(size: CGSize(width: 1120, height: 730), fullscreen: true, tab: .overview)
        host.frame = windowed.player
        let beforeLayer = host.metalLayer
        host.frame = fullscreen.player
        XCTAssertTrue(host.metalLayer === beforeLayer, "Fullscreen transition must reuse the exact CAMetalLayer")
        host.frame = windowed.player
        XCTAssertTrue(host.metalLayer === beforeLayer, "Exiting fullscreen must reuse the exact CAMetalLayer")
    }
}
