import AVKit
import MediaPlayer
import UIKit
import XCTest

@testable import bili

@MainActor final class PlayerVolumeHUDSuppressionTests: XCTestCase {
    func testWindowVolumeCoordinatorMountsUnclippedAtBackAndSurvivesFullscreenOverlayFadeAndReparenting() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let coordinator = PlayerWindowVolumeHostCoordinator()
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 852, height: 393)
        let rootVC = UIViewController()
        rootVC.view.backgroundColor = .black
        window.rootViewController = rootVC
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKey()
        }

        let inlineHome = UIView(frame: window.bounds)
        let overlayContainer = UIView(frame: window.bounds)
        let anchor = PlayerSystemControlsAnchorView(coordinator: coordinator)
        let controller = PlayerSystemControlsController()
        controller.bind(to: anchor)
        overlayContainer.addSubview(anchor)
        inlineHome.addSubview(overlayContainer)
        rootVC.view.addSubview(inlineHome)

        let host = try XCTUnwrap(coordinator.activeHostView(in: window))
        XCTAssertTrue(window.subviews.first === host)
        XCTAssertEqual(host.frame, PlayerSystemControlsHostView.hiddenVolumeViewFrame)
        XCTAssertFalse(host.clipsToBounds)
        XCTAssertTrue(host.isHidden)
        XCTAssertTrue(host.volumeView.isHidden)
        XCTAssertFalse(coordinator.isVolumeSuppressionActive(in: window))
        XCTAssertEqual(host.alpha, 1.0, accuracy: 0.001)
        XCTAssertTrue(host.volumeView.window === window)
        XCTAssertFalse(host.volumeView.clipsToBounds)
        XCTAssertEqual(host.volumeView.alpha, 1.0, accuracy: 0.001)

        // Activate suppression as during an on-screen volume gesture.
        coordinator.setVolumeSuppressionActive(true, in: window)
        XCTAssertFalse(host.isHidden)
        XCTAssertFalse(host.volumeView.isHidden)
        XCTAssertTrue(coordinator.isVolumeSuppressionActive(in: window))

        // Simulate landscape fullscreen stage reparenting + transition chrome fade to alpha 0 and back to 1.
        let stageView = UIView(frame: window.bounds)
        rootVC.view.addSubview(stageView)
        overlayContainer.alpha = 0
        overlayContainer.removeFromSuperview()
        stageView.addSubview(overlayContainer)
        overlayContainer.alpha = 1

        XCTAssertTrue(window.subviews.first === host)
        XCTAssertEqual(host.alpha, 1.0, accuracy: 0.001)
        XCTAssertFalse(host.isHidden)
        XCTAssertFalse(host.clipsToBounds)
        XCTAssertTrue(host.volumeView.window === window)

        let extraWindowSubview = UIView(frame: CGRect(x: 0, y: 0, width: 10, height: 10))
        window.insertSubview(extraWindowSubview, at: 0)
        XCTAssertFalse(window.subviews.first === host)

        let ensured = coordinator.ensureMountedAndLaidOut(in: window)
        XCTAssertTrue(ensured === host)
        XCTAssertTrue(window.subviews.first === host)
        XCTAssertFalse(host.isHidden)
        XCTAssertEqual(controller.displayBrightness ?? 0, Float(scene.screen.brightness), accuracy: 0.01)

        let ownerA = UUID()
        let ownerB = UUID()
        coordinator.setVolumeSuppressionActive(true, ownerID: ownerA, in: window)
        coordinator.setVolumeSuppressionActive(true, ownerID: ownerB, in: window)
        coordinator.setVolumeSuppressionActive(false, in: window)
        XCTAssertTrue(coordinator.isVolumeSuppressionActive(in: window))
        coordinator.setVolumeSuppressionActive(false, ownerID: ownerA, in: window)
        XCTAssertTrue(coordinator.isVolumeSuppressionActive(in: window))
        coordinator.setVolumeSuppressionActive(false, ownerID: ownerB, in: window)
        XCTAssertTrue(host.isHidden)
        XCTAssertTrue(host.volumeView.isHidden)
        XCTAssertFalse(coordinator.isVolumeSuppressionActive(in: window))

        anchor.detachFromCoordinator()
        XCTAssertNil(coordinator.activeHostView(in: window))
        XCTAssertNil(host.superview)
    }

    func testGestureActualReadbackOneRetryAndStaleAnchorFence() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previousWindow?.makeKey() }
        let coordinator = PlayerWindowVolumeHostCoordinator()
        let anchor = PlayerSystemControlsAnchorView(coordinator: coordinator)
        window.rootViewController?.view.addSubview(anchor)
        var actual: Float = 0.25
        var writes: [(Float, Bool, ObjectIdentifier)] = []
        let controller = PlayerSystemControlsController(readSystemVolume: { actual },
            dispatchVolume: { view, target, retry in
                writes.append((target, retry, ObjectIdentifier(view))); return true
            }, windowIsEligible: { _ in true })
        controller.bind(to: anchor)
        defer { controller.endVolumeAdjustment(cooldown: 0); anchor.detachFromCoordinator() }
        controller.beginVolumeAdjustment()
        XCTAssertTrue(controller.setOutputVolume(0.65, requiresActiveGesture: true))
        XCTAssertEqual(controller.outputVolume, 0.25, accuracy: 0.001, "HUD must not use requested thumb")
        XCTAssertTrue(controller.setOutputVolume(0.80, requiresActiveGesture: true))
        controller.debugObservePendingVolumeWrite()
        XCTAssertEqual(writes.count, 3)
        XCTAssertEqual(writes.last?.0 ?? 0, 0.80, accuracy: 0.001, "Retry latest user intent only")
        XCTAssertTrue(writes.last?.1 == true)
        XCTAssertNotEqual(writes[1].2, writes[2].2, "Renew stale MPVolumeView only on failed actual readback")
        // Delayed KVO/readback is simulated by changing the fake system value.
        actual = 0.8125
        controller.debugObservePendingVolumeWrite()
        XCTAssertEqual(controller.outputVolume, actual, accuracy: 0.001)
        XCTAssertFalse(controller.volumeRequestUnconfirmed)
        XCTAssertEqual(writes.count, 3)
        // A later failure during the same gesture cannot dispatch another retry.
        XCTAssertTrue(controller.setOutputVolume(0.40, requiresActiveGesture: true))
        controller.debugObservePendingVolumeWrite()
        XCTAssertTrue(controller.volumeRequestUnconfirmed)
        XCTAssertEqual(writes.count, 4)
        controller.endVolumeAdjustment(cooldown: 0)

        controller.beginVolumeAdjustment()
        XCTAssertTrue(controller.setOutputVolume(0.50, requiresActiveGesture: true))
        anchor.detachFromCoordinator()
        controller.debugObservePendingVolumeWrite()
        XCTAssertFalse(controller.setOutputVolume(0.9, requiresActiveGesture: true))
        XCTAssertFalse(controller.setOutputVolume(0.9))
        XCTAssertEqual(writes.count, 5, "Detached current anchor cannot write system volume or retry")
    }

    func testGestureRouteChangeBeforeNotificationCancelsNewWriteAndPendingRetry() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previousWindow?.makeKey() }
        let coordinator = PlayerWindowVolumeHostCoordinator()
        let anchor = PlayerSystemControlsAnchorView(coordinator: coordinator)
        window.rootViewController?.view.addSubview(anchor)
        var route = ["speaker-fixture"]
        var writes: [Float] = []
        let controller = PlayerSystemControlsController(readSystemVolume: { 0.25 },
            dispatchVolume: { _, target, _ in writes.append(target); return true },
            windowIsEligible: { _ in true }, readRouteIdentity: { route })
        controller.bind(to: anchor)
        defer { controller.endVolumeAdjustment(cooldown: 0); anchor.detachFromCoordinator() }

        controller.beginVolumeAdjustment()
        XCTAssertTrue(controller.setOutputVolume(0.5, requiresActiveGesture: true))
        route = ["headphone-fixture"] // No route notification delivered.
        XCTAssertFalse(controller.setOutputVolume(0.8, requiresActiveGesture: true))
        controller.debugObservePendingVolumeWrite()
        XCTAssertEqual(writes, [0.5], "Old gesture cannot write the newly selected headset")
        XCTAssertFalse(controller.setOutputVolume(0.9, requiresActiveGesture: true))

        controller.beginVolumeAdjustment()
        XCTAssertTrue(controller.setOutputVolume(0.7, requiresActiveGesture: true))
        controller.endVolumeAdjustment()
        route = ["speaker-fixture"] // Changed during bounded release readback.
        controller.debugObservePendingVolumeWrite()
        XCTAssertEqual(writes, [0.5, 0.7], "Original request cannot be retried on a different output")
    }

    func testVolumeReadbackDistinguishesQuantizationAndPartialResponse() {
        let evidence = PlayerSystemVolumeWriteEvidence(before: 0.25, requested: 0.8)
        XCTAssertEqual(evidence.result(observed: 0.8125), .reached)
        XCTAssertEqual(evidence.result(observed: 0.25), .unchanged)
        XCTAssertEqual(evidence.result(observed: 0.5), .changed)
    }

    func testWindowVolumeCoordinatorRefCountsMultipleAnchorsAndCleansUpOnLastDetach() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let coordinator = PlayerWindowVolumeHostCoordinator()
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let rootVC = UIViewController()
        window.rootViewController = rootVC
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKey()
        }

        let anchor1 = PlayerSystemControlsAnchorView(coordinator: coordinator)
        let anchor2 = PlayerSystemControlsAnchorView(coordinator: coordinator)
        rootVC.view.addSubview(anchor1)
        rootVC.view.addSubview(anchor2)

        let mountedHosts = window.subviews.compactMap { $0 as? PlayerSystemControlsHostView }
        XCTAssertEqual(mountedHosts.count, 1)

        anchor1.removeFromSuperview()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertNotNil(coordinator.activeHostView(in: window))

        anchor2.removeFromSuperview()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertNil(coordinator.activeHostView(in: window))
        XCTAssertEqual(window.subviews.compactMap { $0 as? PlayerSystemControlsHostView }.count, 0)
    }

    func testWindowVolumeCoordinatorTransfersCleanlyAcrossWindows() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let coordinator = PlayerWindowVolumeHostCoordinator()
        let windowA = UIWindow(windowScene: scene)
        let windowB = UIWindow(windowScene: scene)
        windowA.rootViewController = UIViewController()
        windowB.rootViewController = UIViewController()
        windowA.makeKeyAndVisible()
        windowB.makeKeyAndVisible()
        defer {
            windowA.isHidden = true
            windowA.rootViewController = nil
            windowB.isHidden = true
            windowB.rootViewController = nil
            previousWindow?.makeKey()
        }

        let anchor = PlayerSystemControlsAnchorView(coordinator: coordinator)
        windowA.rootViewController?.view.addSubview(anchor)
        XCTAssertNotNil(coordinator.activeHostView(in: windowA))
        XCTAssertNil(coordinator.activeHostView(in: windowB))

        anchor.removeFromSuperview()
        windowB.rootViewController?.view.addSubview(anchor)
        XCTAssertNil(coordinator.activeHostView(in: windowA))
        let hostB = try XCTUnwrap(coordinator.activeHostView(in: windowB))
        XCTAssertTrue(windowB.subviews.first === hostB)

        anchor.detachFromCoordinator()
        XCTAssertNil(coordinator.activeHostView(in: windowB))
    }

    func testNativePlayerSurfaceGestureControllerDetachesWindowVolumeHostCleanly() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 852, height: 393)
        let rootVC = UIViewController()
        let playerVC = AVPlayerViewController()
        rootVC.addChild(playerVC)
        rootVC.view.addSubview(playerVC.view)
        playerVC.view.frame = rootVC.view.bounds
        playerVC.didMove(toParent: rootVC)
        window.rootViewController = rootVC
        window.makeKeyAndVisible()
        playerVC.view.layoutIfNeeded()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKey()
        }

        let controller = NativePlayerSurfaceGestureController()
        let viewModel = PlayerStateViewModel(
            videoURL: nil,
            audioURL: nil,
            title: "音量宿主测试",
            referer: "https://www.bilibili.com"
        )
        controller.attach(to: playerVC, viewModel: viewModel)

        let host = try XCTUnwrap(PlayerWindowVolumeHostCoordinator.shared.activeHostView(in: window))
        XCTAssertTrue(window.subviews.first === host)
        XCTAssertFalse(host.clipsToBounds)

        controller.detach()
        XCTAssertNil(PlayerWindowVolumeHostCoordinator.shared.activeHostView(in: window))
    }
}
