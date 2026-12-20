import AVFoundation
import AVKit
import QuartzCore
import SwiftUI
import UIKit
import XCTest

@testable import bili

@MainActor final class VideoDetailSurfaceHostTests: XCTestCase {
    // A deterministic local-media probe. This measures layout work, not the
    // duration of a system rotation animation or visible black-frame duration.
    func testProductionSurfaceAcrossTwentyGeometryCycles() async throws {
        let mediaURL = try await makeLocalVideo()
        defer { try? FileManager.default.removeItem(at: mediaURL) }
        let engine = AVPlayerHLSBridgeEngine()
        let player = PlayerStateViewModel(
            videoURL: mediaURL, audioURL: nil, title: "Surface probe", referer: "https://www.bilibili.com",
            engine: engine)
        try await engine.prepare(
            source: PlayerStreamSource(
                metricsID: UUID().uuidString, videoURL: mediaURL, audioURL: nil, videoStream: nil, audioStream: nil,
                alternateVideoRenditions: [], referer: "https://www.bilibili.com", httpHeaders: [:],
                title: "Surface probe", durationHint: 20, isLiveStream: false, isLiveHLS: false, liveHLSFormat: nil,
                resumeTime: 0, dynamicRange: .sdr, cdnPreference: .automatic))
        var attaches = 0
        var detaches = 0
        player.onVideoDetailPlaybackDiagnosticSurfaceEvent = { event in
            switch event {
            case .attached: attaches += 1
            case .detached: detaches += 1
            }
        }
        let host = DirectUIKitPlayerSurfaceHostView(
            viewModel: player, isPictureInPictureEnabled: false, prefersNativePlaybackSurface: false)
        let parent = UIViewController()
        parent.loadViewIfNeeded()
        let previousWindow = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
            .first { $0.isKeyWindow }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = parent
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKey()
        }
        parent.view.addSubview(host)
        host.frame = CGRect(x: 0, y: 0, width: 402, height: 226)
        host.refreshLayoutImmediately()
        try await Task.sleep(for: .milliseconds(100))
        let surface = try XCTUnwrap(findSurface(in: host))
        let surfaceID = ObjectIdentifier(surface)
        let playerID = try XCTUnwrap(player.debugAVPlayerIdentity)
        let itemID = try XCTUnwrap(player.debugAVPlayerItemIdentity)
        let initialAttaches = attaches
        let initialDetaches = detaches
        var immediateCorrect = 0
        var passiveImmediateCorrect = 0
        var elapsed = 0.0
        for cycle in 0..<20 {
            if cycle == 0 { engine.play() }
            if cycle == 7 { _ = engine.seek(toTime: 5) }
            if cycle == 10 { engine.pause() }
            for size in [CGSize(width: 874, height: 402), CGSize(width: 402, height: 226)] {
                let start = CACurrentMediaTime()
                host.frame.size = size
                host.layoutIfNeeded()
                if layerMatchesSurface(surface, size: size) { passiveImmediateCorrect += 1 }
                host.refreshLayoutImmediately()
                elapsed += (CACurrentMediaTime() - start) * 1_000
                if layerMatchesSurface(surface, size: size) { immediateCorrect += 1 }
                // Bound the wait so any delayed layout regression is reported.
                let layoutDeadline = ContinuousClock.now + .milliseconds(500)
                while !layerMatchesSurface(surface, size: size), ContinuousClock.now < layoutDeadline {
                    try await Task.sleep(for: .milliseconds(5))
                }
                XCTAssertTrue(
                    layerMatchesSurface(surface, size: size),
                    "expected=\(size) surface=\(surface.bounds) drawable=\(surface.drawableView.bounds) layers=\(surface.drawableView.layer.sublayers ?? [])"
                )
                XCTAssertEqual(ObjectIdentifier(try XCTUnwrap(findSurface(in: host))), surfaceID)
                XCTAssertEqual(player.debugAVPlayerIdentity, playerID)
                XCTAssertEqual(player.debugAVPlayerItemIdentity, itemID)
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        XCTAssertEqual(passiveImmediateCorrect, 40)
        XCTAssertEqual(attaches, initialAttaches)
        XCTAssertEqual(detaches, initialDetaches)
        XCTAssertEqual(parent.children.count, 0)
        let result =
            "SurfaceHostProbe geometryUpdates=40 immediateCorrect=\(immediateCorrect) passiveImmediateCorrect=\(passiveImmediateCorrect) synchronousLayoutTotalMs=\(elapsed) children=\(parent.children.count) rotationAttach=\(attaches - initialAttaches) rotationDetach=\(detaches - initialDetaches) itemStable=true decodedFrames=unavailable"
        print(result)
        let attachment = XCTAttachment(string: result)
        attachment.name = "Production surface probe"
        attachment.lifetime = .keepAlways
        add(attachment)
        host.tearDown()
        host.tearDown()
        XCTAssertNil(findSurface(in: host))
        XCTAssertTrue(parent.children.isEmpty)
        player.stop()
    }
    func testPortraitSwipeKeepsTheNextVideoBoundAfterOldPlayerCleanup() async throws {
        let url = try await makeLocalVideo()
        defer { try? FileManager.default.removeItem(at: url) }
        let oldEngine = AVPlayerHLSBridgeEngine()
        let old = PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "A", referer: "https://www.bilibili.com", engine: oldEngine)
        let nextEngine = AVPlayerHLSBridgeEngine()
        let next = PlayerStateViewModel(
            videoURL: url, audioURL: nil, title: "B", referer: "https://www.bilibili.com", engine: nextEngine)
        let host = DirectUIKitPlayerSurfaceHostView(
            viewModel: old, isPictureInPictureEnabled: false, prefersNativePlaybackSurface: true)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let parent = UIViewController()
        window.rootViewController = parent
        window.makeKeyAndVisible()
        parent.view.addSubview(host)
        host.frame = parent.view.bounds
        host.layoutIfNeeded()
        defer {
            host.tearDown()
            old.stop()
            next.stop()
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKey()
        }
        let controller = host.nativePlayerViewController
        let previous = try XCTUnwrap(controller.player)
        // A portrait switch stops the old model before the new stream finishes loading.
        old.stop()
        XCTAssertNil(controller.player)
        try await nextEngine.prepare(
            source: PlayerStreamSource(
                metricsID: UUID().uuidString, videoURL: url, audioURL: nil, videoStream: nil, audioStream: nil,
                alternateVideoRenditions: [], referer: "https://www.bilibili.com", httpHeaders: [:],
                title: "B", durationHint: 20, isLiveStream: false, isLiveHLS: false, liveHLSFormat: nil,
                resumeTime: 0, dynamicRange: .sdr, cdnPreference: .automatic))
        host.setPlayerViewModel(next)
        XCTAssertTrue(controller === host.nativePlayerViewController)
        let replacement = try XCTUnwrap(controller.player)
        let item = try XCTUnwrap(replacement.currentItem)
        XCTAssertFalse(previous === replacement)
        // Deterministically replay the main-actor stop queued by PlayerStateViewModel.deinit.
        await Task { @MainActor in oldEngine.stop() }.value
        XCTAssertTrue(controller.player === replacement)
        XCTAssertTrue(controller.player?.currentItem === item)
        let surface = try XCTUnwrap(findSurface(in: host))
        XCTAssertTrue(surface.isBound(to: next))
        let deadline = ContinuousClock.now + .seconds(15)
        while !controller.isReadyForDisplay && controller.player === replacement && item.status != .failed
            && ContinuousClock.now < deadline
        {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(controller.view.window === window)
        XCTAssertTrue(controller.player === replacement)
        XCTAssertTrue(controller.isReadyForDisplay, "AVKit should have a frame ready from the new local video")
        next.stop()
        XCTAssertNil(controller.player)
    }

    func testNativeSurfaceIgnoresStaleDetachStopAndMigration() throws {
        let controller = AVPlayerViewController()
        let active = AVPlayerHLSBridgeEngine()
        defer { active.stop() }
        enum Cleanup: CaseIterable { case detach, stop, move }
        for phase in Cleanup.allCases {
            let old = AVPlayerHLSBridgeEngine()
            old.attachNativePlaybackController(controller)
            active.attachNativePlaybackController(controller)
            let expected = try XCTUnwrap(controller.player)
            switch phase {
            case .detach: old.detachNativePlaybackController(controller)
            case .stop: old.stop()
            case .move: old.attachNativePlaybackController(AVPlayerViewController())
            }
            XCTAssertTrue(controller.player === expected, "Stale cleanup phase \(phase)")
            old.stop()
            XCTAssertTrue(controller.player === expected)
        }
        active.detachNativePlaybackController(controller)
        XCTAssertNil(controller.player)
    }

    func testDirectSurfaceRebindAndIdempotentTeardown() throws {
        let first = makePlayer()
        let second = makePlayer()
        let host = DirectUIKitPlayerSurfaceHostView(viewModel: first, isPictureInPictureEnabled: false)
        let original = try XCTUnwrap(findSurface(in: host))
        host.setPlayerViewModel(first)
        XCTAssertTrue(original.isBound(to: first))
        host.setPlayerViewModel(second)
        XCTAssertTrue(original.isBound(to: second))
        XCTAssertTrue(findSurface(in: host) === original)
        host.tearDown()
        host.tearDown()
        host.setPlayerViewModel(first)
        XCTAssertNil(findSurface(in: host))
        first.stop()
        second.stop()
    }
    func testSynchronousBoundsRefreshCancelsPendingDeferredRefresh() async throws {
        let player = makePlayer()
        let host = DirectUIKitPlayerSurfaceHostView(viewModel: player, isPictureInPictureEnabled: false)
        defer {
            host.tearDown()
            player.stop()
        }
        host.frame = CGRect(x: 0, y: 0, width: 402, height: 226)
        host.setNeedsLayout()
        host.layoutIfNeeded()
        let surface = try XCTUnwrap(findSurface(in: host))
        let refreshCountAfterSynchronousLayout = surface.debugBoundSurfaceLayoutRefreshCount
        XCTAssertGreaterThan(refreshCountAfterSynchronousLayout, 0)
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(
            surface.debugBoundSurfaceLayoutRefreshCount, refreshCountAfterSynchronousLayout,
            "A synchronous bounds refresh should satisfy and cancel the pending deferred refresh.")
    }
    func testShellKeepsOverlayIdentityAndReleasesProductionHost() async throws {
        let dependencies = AppDependencies()
        let store = dependencies.libraryStore
        let video = try JSONDecoder.bili.decode(
            VideoItem.self, from: Data(#"{"bvid":"BVSurfaceProbe","title":"Surface probe","cid":1}"#.utf8))
        let detail = VideoDetailViewModel(
            seedVideo: video, api: dependencies.api, libraryStore: store, sessionStore: dependencies.sessionStore,
            sponsorBlockService: dependencies.sponsorBlockService)
        let runtime = VideoDetailRuntimeSettingsStore()
        runtime.bind(store)
        let player = makePlayer()
        let parent = UIViewController()
        parent.loadViewIfNeeded()
        weak var releasedHost: VideoDetailShellSurfaceHost?
        do {
            let host = VideoDetailShellSurfaceHost(
                playerViewModel: player, detailViewModel: detail, dependencies: dependencies, runtimeSettings: runtime,
                rotationCoordinator: PlaybackRotationCoordinator(), onShowMoreControls: { _ in },
                onDismissMoreControls: {}, onRequestFullscreen: {}, onExitFullscreen: {}, onToggleDanmaku: {},
                onShowDanmakuSettings: {})
            releasedHost = host
            parent.view.addSubview(host)
            host.attach(to: parent)
            XCTAssertEqual(parent.children.count, 1)
            let overlay = try XCTUnwrap(parent.children.last)
            for size in [
                CGSize(width: 402, height: 226), CGSize(width: 874, height: 402), CGSize(width: 402, height: 54),
            ] {
                host.frame.size = size
                host.refreshLayoutImmediately()
                XCTAssertTrue(parent.children.contains { $0 === overlay })
                XCTAssertEqual(overlay.view.frame, host.bounds)
            }
            host.tearDown()
            host.tearDown()
            host.removeFromSuperview()
            XCTAssertTrue(parent.children.isEmpty)
        }
        await Task.yield()
        XCTAssertNil(releasedHost)
        player.stop()
    }
    func testQualityTransitionFrameCoversRebindAndTracksGeometry() async throws {
        let dependencies = AppDependencies()
        let store = dependencies.libraryStore
        let detail = try makeDetail(dependencies: dependencies)
        let runtime = VideoDetailRuntimeSettingsStore()
        runtime.bind(store)
        let first = makePlayer()
        let second = makePlayer()
        first.setPlaybackIntent(false)
        second.setPlaybackIntent(false)
        let host = makeShellHost(player: first, detail: detail, dependencies: dependencies, runtime: runtime)
        let parent = UIViewController()
        parent.loadViewIfNeeded()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = parent
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKey()
        }
        parent.view.addSubview(host)
        host.attach(to: parent)
        defer {
            host.tearDown()
            host.removeFromSuperview()
            first.stop()
            second.stop()
        }
        host.frame.size = CGSize(width: 402, height: 226)
        host.refreshLayoutImmediately()
        let surfaceDeadline = ContinuousClock.now + .seconds(2)
        while findSurface(in: host)?.isBound(to: first) != true, ContinuousClock.now < surfaceDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let surface = try XCTUnwrap(findSurface(in: host))
        XCTAssertTrue(surface.isBound(to: first))
        let imageView = try XCTUnwrap(host.subviews.compactMap { $0 as? UIImageView }.first)
        XCTAssertTrue(imageView.isHidden)
        let snapshot = makeTransitionSnapshot(color: .red)
        detail.playerIdentityRenderStore.update(
            .init(playerViewModel: second, transitionSnapshot: snapshot, transitionPlayerOpacity: 1))
        // A synchronous publication must cover the old drawable BEFORE rebind.
        XCTAssertFalse(imageView.isHidden)
        XCTAssertTrue(imageView.image === snapshot.image)
        XCTAssertTrue(surface.isBound(to: first))
        XCTAssertTrue(host.subviews[1] === imageView)
        XCTAssertFalse(imageView.isUserInteractionEnabled)
        XCTAssertTrue(imageView.accessibilityElementsHidden)
        host.setPlayerViewModel(second)
        for size in [CGSize(width: 874, height: 402), CGSize(width: 402, height: 54)] {
            host.frame.size = size
            host.refreshLayoutImmediately()
            XCTAssertEqual(imageView.frame, host.bounds)
            XCTAssertFalse(imageView.isHidden)
            XCTAssertTrue(imageView.image === snapshot.image)
        }
        host.setVideoGravity(.resizeAspectFill)
        XCTAssertEqual(imageView.contentMode, .scaleAspectFill)
        host.setVideoGravity(.resizeAspect)
        XCTAssertEqual(imageView.contentMode, .scaleAspectFit)
        let nextSnapshot = makeTransitionSnapshot(color: .blue)
        detail.playerIdentityRenderStore.update(
            .init(playerViewModel: second, transitionSnapshot: nextSnapshot, transitionPlayerOpacity: 1))
        XCTAssertTrue(imageView.image === nextSnapshot.image)
        detail.playerIdentityRenderStore.update(.init(playerViewModel: second))
        XCTAssertTrue(imageView.isHidden)
        XCTAssertNil(imageView.image)
        // An unavailable image must never introduce an opaque black mask.
        detail.playerIdentityRenderStore.update(.init(playerViewModel: second, transitionPlayerOpacity: 1))
        XCTAssertTrue(imageView.isHidden)
        host.tearDown()
        detail.playerIdentityRenderStore.update(
            .init(playerViewModel: second, transitionSnapshot: nextSnapshot, transitionPlayerOpacity: 1))
        XCTAssertNil(imageView.image)
        XCTAssertNil(imageView.superview)
        detail.playerIdentityRenderStore.update(.init())
    }
    func testQualityTransitionReleaseIgnoresStaleFirstFrameDuringRapidReplacement() async throws {
        let dependencies = AppDependencies()
        let detail = try makeDetail(dependencies: dependencies)
        let runtime = VideoDetailRuntimeSettingsStore()
        runtime.bind(dependencies.libraryStore)
        let first = makePlayer()
        let second = makePlayer()
        let third = makePlayer()
        for player in [first, second, third] {
            player.setPlaybackIntent(false)
            detail.configureStablePlayerStartupCallbacks(player)
        }
        let host = makeShellHost(player: first, detail: detail, dependencies: dependencies, runtime: runtime)
        defer {
            host.tearDown()
            detail.clearPlaybackTransitionPlayer()
            first.stop()
            second.stop()
            third.stop()
        }
        let imageView = try XCTUnwrap(host.subviews.compactMap { $0 as? UIImageView }.first)
        // Inject the captured-frame stage without mutating the player's private
        // decoder readiness. This test covers release callbacks and cancellation.
        detail.playbackTransitionPlayerViewModel = first
        detail.playbackTransitionSnapshot = makeTransitionSnapshot(color: .red)
        detail.playbackTransitionOpacity = 1
        detail.stablePlayerViewModel = second
        detail.syncPlayerIdentityRenderStore()
        detail.releasePlaybackTransitionPlayer(after: VideoDetailViewModel.playbackTransitionMaximumRetainNanoseconds)
        host.setPlayerViewModel(second)
        first.onFirstFramePresented?()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(imageView.isHidden, "The outgoing player's callback must not release the new transition.")
        second.onFirstFramePresented?()
        // Replace again while that first-frame release is still pending.
        detail.clearPlaybackTransitionPlayer()
        detail.playbackTransitionPlayerViewModel = second
        let blueSnapshot = makeTransitionSnapshot(color: .blue)
        detail.playbackTransitionSnapshot = blueSnapshot
        detail.playbackTransitionOpacity = 1
        detail.stablePlayerViewModel = third
        detail.syncPlayerIdentityRenderStore()
        detail.releasePlaybackTransitionPlayer(after: VideoDetailViewModel.playbackTransitionMaximumRetainNanoseconds)
        host.setPlayerViewModel(third)
        second.onFirstFramePresented?()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(imageView.isHidden)
        XCTAssertTrue(imageView.image === blueSnapshot.image)
        third.onFirstFramePresented?()
        let releaseDeadline = ContinuousClock.now + .seconds(2)
        while detail.playbackTransitionPlayerViewModel != nil, ContinuousClock.now < releaseDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(detail.playbackTransitionPlayerViewModel)
        XCTAssertTrue(imageView.isHidden)
        XCTAssertNil(imageView.image)
        XCTAssertTrue(second.isTerminated)
        XCTAssertFalse(third.isTerminated)
    }
    func testPlayerLayerFrameResyncsAfterStaleCoordinatorWrite() async throws {
        let player = makePlayer()
        let surface = VideoSurfaceContainerView()
        surface.configureBoundsRefresh(for: player)
        surface.setPlayerViewModel(player, prefersNativePlaybackControls: false)
        player.attachSurface(surface, prefersNativePlaybackControls: false)
        defer {
            surface.detachPlayerSurface()
            player.stop()
        }
        surface.frame = CGRect(x: 0, y: 0, width: 402, height: 226)
        surface.setNeedsLayout()
        surface.layoutIfNeeded()
        let layer = try XCTUnwrap(surface.drawableView.layer.sublayers?.compactMap { $0 as? AVPlayerLayer }.first)
        XCTAssertEqual(layer.frame.size, CGSize(width: 402, height: 226))
        surface.frame.size = CGSize(width: 874, height: 402)
        surface.setNeedsLayout()
        surface.layoutIfNeeded()
        let resizeDeadline = ContinuousClock.now + .seconds(2)
        while layer.frame.size != surface.drawableView.bounds.size, ContinuousClock.now < resizeDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(layer.frame.size, CGSize(width: 874, height: 402))
        // Let any pending deferred refresh drain before injecting the stale frame.
        try await Task.sleep(for: .milliseconds(30))
        // Simulate a coordinator write that landed on the pre-rotation geometry:
        // bounds are already final, so no bounds-change callback will fire again.
        layer.frame = CGRect(x: 0, y: 0, width: 402, height: 226)
        surface.setNeedsLayout()
        surface.layoutIfNeeded()
        XCTAssertEqual(
            layer.frame, CGRect(origin: .zero, size: surface.drawableView.bounds.size),
            "Every surface layout pass must resync stale AVPlayerLayer frames without waiting for a coordinator callback."
        )
    }
    func testShellHostReconcilesSwappedFullscreenBoundsOnlyAfterTransition() async throws {
        let dependencies = AppDependencies()
        let detail = try makeDetail(dependencies: dependencies)
        let runtime = VideoDetailRuntimeSettingsStore()
        runtime.bind(dependencies.libraryStore)
        let player = makePlayer()
        let coordinator = PlaybackRotationCoordinator()
        let host = makeShellHost(
            player: player, detail: detail, dependencies: dependencies, runtime: runtime,
            rotationCoordinator: coordinator)
        let parent = UIViewController()
        parent.loadViewIfNeeded()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = parent
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKey()
        }
        parent.view.addSubview(host)
        host.attach(to: parent)
        defer {
            host.tearDown()
            host.removeFromSuperview()
            player.stop()
        }
        let windowSize = window.bounds.size
        XCTAssertNotEqual(windowSize.width, windowSize.height, "Probe needs a non-square window.")
        let staleSize = CGSize(width: windowSize.height, height: windowSize.width)
        // SwiftUI proposal lagged behind the rotation: host keeps the swapped size.
        host.frame = CGRect(origin: .zero, size: staleSize)
        coordinator.beginSystemTransition(toLandscape: true)
        host.setNeedsLayout()
        host.layoutIfNeeded()
        XCTAssertEqual(
            host.bounds.size, staleSize, "Reconciliation must not interrupt an in-flight rotation transition.")
        _ = coordinator.finishSystemTransition(toLandscape: true, currentOrientation: .landscapeRight)
        let reconcileDeadline = ContinuousClock.now + .seconds(2)
        while host.bounds.size != windowSize, ContinuousClock.now < reconcileDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(
            host.frame, CGRect(origin: .zero, size: windowSize),
            "After the transition ends the host must reconcile to the real window bounds.")
        // A stale proposal re-applied after the transition is corrected by the
        // next layout pass alone, without another transition event.
        host.frame.size = staleSize
        host.setNeedsLayout()
        host.layoutIfNeeded()
        XCTAssertEqual(host.bounds.size, windowSize)
        // Inline player sizes never satisfy the swapped-size criterion.
        let inlineSize = CGSize(width: windowSize.width, height: 226)
        host.frame.size = inlineSize
        host.setNeedsLayout()
        host.layoutIfNeeded()
        XCTAssertEqual(
            host.bounds.size, inlineSize, "Inline layout must not be rewritten by the fullscreen reconciliation.")
        host.frame.size = windowSize
        host.setNeedsLayout()
        host.layoutIfNeeded()
        XCTAssertEqual(host.bounds.size, windowSize)
    }
    func testPortraitFullscreenConstrainsControlsAndDanmakuToCenteredNineSixteenArea() async throws {
        let dependencies = AppDependencies()
        let detail = try makeDetail(dependencies: dependencies)
        let runtime = VideoDetailRuntimeSettingsStore()
        runtime.bind(dependencies.libraryStore)
        let player = makePlayer()
        let coordinator = PlaybackRotationCoordinator()
        coordinator.activate(isLandscape: false)
        let host = makeShellHost(
            player: player, detail: detail, dependencies: dependencies, runtime: runtime,
            rotationCoordinator: coordinator)
        let parent = UIViewController()
        parent.loadViewIfNeeded()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let portraitSize = CGSize(width: 440, height: 956)
        window.frame = CGRect(origin: .zero, size: portraitSize)
        window.rootViewController = parent
        window.makeKeyAndVisible()
        window.frame = CGRect(origin: .zero, size: portraitSize)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKey()
        }
        parent.view.frame = window.bounds
        parent.view.addSubview(host)
        host.attach(to: parent)
        defer {
            host.tearDown()
            host.removeFromSuperview()
            player.stop()
        }
        host.frame = window.bounds
        host.setVideoAspectRatio(9.0 / 16.0)
        coordinator.setPortraitFullscreen(true)
        host.setNeedsLayout()
        host.layoutIfNeeded()
        let nineSixteenHeight = portraitSize.width * 16.0 / 9.0
        let nineSixteenMinY = (portraitSize.height - nineSixteenHeight) / 2
        let nineSixteenMaxY = portraitSize.height - nineSixteenMinY
        let deadline = ContinuousClock.now + .seconds(3)
        var moreButtonFrameInWindow, danmakuContentFrameInWindow: CGRect?
        while ContinuousClock.now < deadline {
            host.setNeedsLayout()
            host.layoutIfNeeded()
            if let moreButton = findView(withIdentifier: "ui.player.more", in: host) {
                let converted = moreButton.convert(moreButton.bounds, to: window)
                if converted.height > 1, converted.minY >= nineSixteenMinY, converted.maxY <= nineSixteenMaxY {
                    moreButtonFrameInWindow = converted
                }
            }
            if let danmakuHost = findDanmakuHost(in: host) {
                if let syncView = danmakuHost.subviews.first as? DanmakuSynchronizedLayerView,
                    let contentFrame = syncView.debugContentFrame, contentFrame.height > 1
                {
                    let converted = syncView.convert(contentFrame, to: window)
                    if converted.minY >= nineSixteenMinY + 7.5, converted.maxY <= nineSixteenMaxY - 83.5 {
                        danmakuContentFrameInWindow = converted
                    }
                }
            }
            if moreButtonFrameInWindow != nil, danmakuContentFrameInWindow != nil { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        let buttonFrame = try XCTUnwrap(
            moreButtonFrameInWindow,
            "Portrait fullscreen bottom controls must sit inside the centered 9:16 region instead of the bottom letterbox bar."
        )
        XCTAssertGreaterThanOrEqual(buttonFrame.minY, nineSixteenMinY)
        XCTAssertLessThanOrEqual(buttonFrame.maxY, nineSixteenMaxY)
        let danmakuFrame = try XCTUnwrap(
            danmakuContentFrameInWindow, "Portrait fullscreen danmaku canvas must stay inside the centered 9:16 region."
        )
        XCTAssertGreaterThanOrEqual(danmakuFrame.minY, nineSixteenMinY + 7.5)
        XCTAssertLessThanOrEqual(danmakuFrame.maxY, nineSixteenMaxY - 83.5)
    }
    func testShellHostReconcilesShiftedAndInlineResidueBoundsInLandscapeFullscreen() async throws {
        let dependencies = AppDependencies()
        let detail = try makeDetail(dependencies: dependencies)
        let runtime = VideoDetailRuntimeSettingsStore()
        runtime.bind(dependencies.libraryStore)
        let player = makePlayer()
        let coordinator = PlaybackRotationCoordinator()
        let host = makeShellHost(
            player: player, detail: detail, dependencies: dependencies, runtime: runtime,
            rotationCoordinator: coordinator)
        let parent = UIViewController()
        parent.loadViewIfNeeded()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let landscapeSize = CGSize(width: 874, height: 402)
        window.frame = CGRect(origin: .zero, size: landscapeSize)
        window.rootViewController = parent
        window.makeKeyAndVisible()
        window.frame = CGRect(origin: .zero, size: landscapeSize)
        XCTAssertEqual(window.bounds.size, landscapeSize)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKey()
        }
        parent.view.frame = window.bounds
        parent.view.addSubview(host)
        host.attach(to: parent)
        defer {
            host.tearDown()
            host.removeFromSuperview()
            player.stop()
        }
        coordinator.beginSystemTransition(toLandscape: true)
        _ = coordinator.finishSystemTransition(toLandscape: true, currentOrientation: .landscapeRight)
        // 1) Inline portrait residue caused by pre-rotation chrome/safe-area update.
        host.frame = CGRect(x: 0, y: 59, width: 402, height: 226)
        host.setNeedsLayout()
        host.layoutIfNeeded()
        XCTAssertEqual(host.frame, CGRect(origin: .zero, size: landscapeSize))
        // 2) Safe-area cropped or origin-drifted frame after rotation completes.
        host.frame = CGRect(x: 0, y: 44, width: 874, height: 358)
        host.setNeedsLayout()
        host.layoutIfNeeded()
        XCTAssertEqual(host.frame, CGRect(origin: .zero, size: landscapeSize))
        // 3) Stale CoreAnimation animation left on host layer.
        let staleAnim = CABasicAnimation(keyPath: "position")
        staleAnim.duration = 0.35
        host.layer.add(staleAnim, forKey: "position")
        host.frame = CGRect(x: -100, y: 200, width: 402, height: 874)
        host.setNeedsLayout()
        host.layoutIfNeeded()
        XCTAssertEqual(host.frame, CGRect(origin: .zero, size: landscapeSize))
        XCTAssertTrue(host.layer.animationKeys()?.isEmpty ?? true)
    }
    func testSurfaceContainerStripsLayerAnimationsWhenResyncingPlayerLayerFrame() async throws {
        let player = makePlayer()
        let surface = VideoSurfaceContainerView()
        surface.disablesImplicitLayoutAnimations = true
        surface.configureBoundsRefresh(for: player, synchronously: true)
        surface.setPlayerViewModel(player, prefersNativePlaybackControls: false)
        player.attachSurface(surface, prefersNativePlaybackControls: false)
        defer {
            surface.detachPlayerSurface()
            player.stop()
        }
        let targetSize = CGSize(width: 874, height: 402)
        surface.frame = CGRect(origin: .zero, size: targetSize)
        surface.setNeedsLayout()
        surface.layoutIfNeeded()
        let layer = try XCTUnwrap(surface.drawableView.layer.sublayers?.compactMap { $0 as? AVPlayerLayer }.first)
        let staleAnimation = CABasicAnimation(keyPath: "position")
        staleAnimation.duration = 0.5
        layer.add(staleAnimation, forKey: "position")
        layer.frame = CGRect(x: 0, y: 120, width: 402, height: 226)
        surface.setNeedsLayout()
        surface.layoutIfNeeded()
        XCTAssertEqual(layer.frame, CGRect(origin: .zero, size: targetSize))
        XCTAssertTrue(layer.animationKeys()?.isEmpty ?? true)
    }
    func testPausedHeaderFadeCoverTracksSlidingPlayerBoundsAndResolvesLightPageColorScheme() throws {
        let dependencies = AppDependencies()
        let runtime = VideoDetailRuntimeSettingsStore()
        let detail = try makeDetail(dependencies: dependencies)
        let player = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/fade-probe.mp4")!, audioURL: nil, title: "Fade probe",
            referer: "https://www.bilibili.com")
        let host = makeShellHost(player: player, detail: detail, dependencies: dependencies, runtime: runtime)
        host.frame = CGRect(x: 0, y: 0, width: 440, height: 248)
        // Simulate `.environment(\.colorScheme, .dark)` applied around `VideoDetailShellSurfaceRepresentable`.
        host.overrideUserInterfaceStyle = .dark
        host.setPageColorScheme(.light)
        host.layoutIfNeeded()
        let expectedLightBg = UIColor(VideoDetailTheme.background).resolvedColor(
            with: UITraitCollection(userInterfaceStyle: .light))
        let expectedDarkBg = UIColor(VideoDetailTheme.background).resolvedColor(
            with: UITraitCollection(userInterfaceStyle: .dark))
        XCTAssertEqual(host.pausedHeaderFadeCoverForTesting.backgroundColor, expectedLightBg)
        host.setPageColorScheme(.dark)
        XCTAssertEqual(host.pausedHeaderFadeCoverForTesting.backgroundColor, expectedDarkBg)
        host.setPageColorScheme(.light)
        XCTAssertEqual(host.pausedHeaderFadeCoverForTesting.backgroundColor, expectedLightBg)
        let config = VideoDetailContentSheetConfiguration(
            restingTopY: 248, minimumTopY: 54, standardPlayerHeight: 248, topSafeArea: 62, isPausedCoverMode: true,
            isCompactStacked: true)
        // Ratio 0.90 (slide = 174.6pt): fade cover moves 1:1 with sliding player and never extends over content below.
        let offset90 = config.maxTravel * 0.90
        host.applyPausedHeaderState(outerOffset: offset90, configuration: config)
        XCTAssertFalse(host.pausedHeaderClipContainerForTesting.isHidden)
        XCTAssertFalse(host.pausedHeaderFadeCoverForTesting.isHidden)
        XCTAssertGreaterThan(host.pausedHeaderFadeCoverForTesting.alpha, 0.5)
        XCTAssertLessThan(host.pausedHeaderFadeCoverForTesting.alpha, 0.99)
        XCTAssertEqual(
            host.pausedHeaderFadeCoverForTesting.frame.maxY, host.pausedHeaderContentContainerForTesting.frame.maxY,
            accuracy: 0.5,
            "fade cover must track playerContentContainerView so it never dims or flashes content rows below the sliding video"
        )
        XCTAssertEqual(host.pausedHeaderFadeCoverForTesting.frame.maxY, 248 - offset90, accuracy: 0.5)
        // Ratio 0.98: fade cover reaches exact opaque page background before top bar handoff.
        let offset98 = config.maxTravel * 0.98
        host.applyPausedHeaderState(outerOffset: offset98, configuration: config)
        XCTAssertFalse(host.pausedHeaderClipContainerForTesting.isHidden)
        XCTAssertFalse(host.pausedHeaderFadeCoverForTesting.isHidden)
        XCTAssertEqual(host.pausedHeaderFadeCoverForTesting.alpha, 1, accuracy: 0.001)
        XCTAssertEqual(
            host.pausedHeaderFadeCoverForTesting.frame.maxY, host.pausedHeaderContentContainerForTesting.frame.maxY,
            accuracy: 0.5)
        // Ratio 1.00 (live scroll): clip container hides cleanly while fade cover stays primed at alpha 1 for pull-down.
        host.applyPausedHeaderState(outerOffset: config.maxTravel, configuration: config)
        XCTAssertTrue(host.pausedHeaderClipContainerForTesting.isHidden)
        XCTAssertFalse(host.pausedHeaderFadeCoverForTesting.isHidden)
        XCTAssertEqual(host.pausedHeaderFadeCoverForTesting.alpha, 1, accuracy: 0.001)
        // Animated collapse step must not snap clip container hidden on animation frame 0.
        host.applyPausedHeaderState(outerOffset: offset90, configuration: config)
        host.animatePausedHeaderStep(outerOffset: config.maxTravel, configuration: config)
        XCTAssertFalse(host.pausedHeaderClipContainerForTesting.isHidden)
        XCTAssertEqual(host.pausedHeaderFadeCoverForTesting.alpha, 1, accuracy: 0.001)
    }
    func testInPlaceFullscreenClearsInlineDanmakuCanvasSizeAndFillsStageBounds() throws {
        let dependencies = AppDependencies()
        let detail = try makeDetail(dependencies: dependencies)
        let player = makePlayer()
        defer { player.stop() }
        let runtime = VideoDetailRuntimeSettingsStore()
        let rotationCoordinator = PlaybackRotationCoordinator()
        let host = makeShellHost(
            player: player, detail: detail, dependencies: dependencies, runtime: runtime,
            rotationCoordinator: rotationCoordinator)
        let inlineSize = CGSize(width: 730, height: 410)
        let fullscreenSize = CGSize(width: 1210, height: 834)
        host.frame = CGRect(origin: .zero, size: inlineSize)
        host.setDanmakuCanvasSize(inlineSize)
        host.layoutIfNeeded()

        let danmakuHost = try XCTUnwrap(findDanmakuHost(in: host))
        let renderer = try XCTUnwrap(danmakuHost.subviews.first as? DanmakuSynchronizedLayerView)
        XCTAssertEqual(renderer.frame.size, inlineSize)

        let stage = UIView(frame: CGRect(origin: .zero, size: fullscreenSize))
        let loaned = try XCTUnwrap(host.loanContentContainerForFullscreenStage())
        rotationCoordinator.setInPlaceFullscreen(true)
        stage.addSubview(loaned)
        loaned.frame = stage.bounds
        stage.layoutIfNeeded()
        XCTAssertEqual(danmakuHost.bounds.size, fullscreenSize)
        XCTAssertEqual(renderer.frame.size, fullscreenSize)

        // Late inline canvas-size updates while loaned must stay ignored in fullscreen.
        host.setDanmakuCanvasSize(CGSize(width: 720, height: 405))
        stage.layoutIfNeeded()
        XCTAssertEqual(renderer.frame.size, fullscreenSize)

        rotationCoordinator.setInPlaceFullscreen(false)
        host.reclaimContentContainerFromFullscreenStage()
        host.layoutIfNeeded()
        XCTAssertEqual(renderer.frame.size, CGSize(width: 720, height: 405))
    }
    func testReclaimFullscreenCancelsStalePictureGeometryBeforeAnyOtherLayoutPass() throws {
        let dependencies = AppDependencies()
        let detail = try makeDetail(dependencies: dependencies)
        let player = makePlayer()
        let host = makeShellHost(
            player: player, detail: detail, dependencies: dependencies, runtime: VideoDetailRuntimeSettingsStore())
        defer {
            host.tearDown()
            player.stop()
        }
        let parent = UIView(frame: CGRect(x: 0, y: 0, width: 1210, height: 956))
        parent.addSubview(host)
        for (inline, fullscreen) in [
            (CGSize(width: 440, height: 248), CGSize(width: 956, height: 440)),
            (CGSize(width: 440, height: 248), CGSize(width: 440, height: 956)),
            (CGSize(width: 730, height: 410), CGSize(width: 1210, height: 834)),
        ] {
            host.frame = CGRect(origin: CGPoint(x: 12, y: 62), size: inline)
            host.setNeedsLayout()
            host.layoutIfNeeded()
            let clip = host.pausedHeaderClipContainerForTesting
            let stage = UIView(frame: CGRect(origin: .zero, size: fullscreen))
            parent.addSubview(stage)
            let content = try XCTUnwrap(host.loanContentContainerForFullscreenStage())
            stage.addSubview(content)
            content.frame = stage.bounds
            content.setNeedsLayout()
            content.layoutIfNeeded()
            let surface = try XCTUnwrap(findSurface(in: content))
            let wrapper = try XCTUnwrap(surface.superview)
            XCTAssertEqual(wrapper.bounds.size, fullscreen)
            XCTAssertEqual(surface.bounds.size, fullscreen)
            XCTAssertTrue(surface.isBound(to: player))
            for view in [clip, wrapper, surface] {
                let oldBounds = CABasicAnimation(keyPath: "bounds")
                oldBounds.fromValue = NSValue(cgRect: stage.bounds)
                oldBounds.duration = 10
                view.layer.add(oldBounds, forKey: "stagedBounds")
            }

            host.reclaimContentContainerFromFullscreenStage()
            // No transaction flush, run-loop delay, or caller layout pass.
            XCTAssertTrue(content.superview === clip)
            XCTAssertEqual(clip.bounds.size, inline)
            XCTAssertEqual(content.bounds.size, inline)
            XCTAssertEqual(wrapper.bounds.size, inline)
            XCTAssertEqual(surface.bounds.size, inline)
            XCTAssertEqual(surface.drawableView.bounds.size, inline)
            XCTAssertEqual(wrapper.convert(wrapper.bounds, to: parent), host.frame)
            XCTAssertTrue(surface.isBound(to: player))
            XCTAssertTrue(stage.subviews.isEmpty)
            for view in [clip, wrapper, surface] {
                XCTAssertNil(view.layer.animation(forKey: "stagedBounds"))
            }
            // Steady Auto Layout leaves the assigned geometry intact.
            parent.setNeedsLayout()
            parent.layoutIfNeeded()
            XCTAssertEqual(wrapper.convert(wrapper.bounds, to: parent), host.frame)
            XCTAssertEqual(surface.drawableView.bounds.size, inline)
            stage.removeFromSuperview()
        }
    }
    private func makeDetail(dependencies: AppDependencies) throws -> VideoDetailViewModel {
        let video = try JSONDecoder.bili.decode(
            VideoItem.self,
            from: Data(#"{"bvid":"BVQualityTransitionProbe","title":"Quality transition probe","cid":1}"#.utf8))
        return VideoDetailViewModel(
            seedVideo: video, api: dependencies.api, libraryStore: dependencies.libraryStore,
            sessionStore: dependencies.sessionStore, sponsorBlockService: dependencies.sponsorBlockService)
    }
    private func makeShellHost(
        player: PlayerStateViewModel, detail: VideoDetailViewModel, dependencies: AppDependencies,
        runtime: VideoDetailRuntimeSettingsStore,
        rotationCoordinator: PlaybackRotationCoordinator = PlaybackRotationCoordinator()
    ) -> VideoDetailShellSurfaceHost {
        VideoDetailShellSurfaceHost(
            playerViewModel: player, detailViewModel: detail, dependencies: dependencies, runtimeSettings: runtime,
            rotationCoordinator: rotationCoordinator, onShowMoreControls: { _ in }, onDismissMoreControls: {},
            onRequestFullscreen: {}, onExitFullscreen: {}, onToggleDanmaku: {}, onShowDanmakuSettings: {})
    }
    private func makeTransitionSnapshot(color: UIColor) -> PlaybackTransitionSnapshot {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 18)).image { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 32, height: 18))
        }
        return PlaybackTransitionSnapshot(image: image)
    }
    private func makeLocalVideo() async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 180])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
                kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 180,
            ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for index in 0...20 {
            let deadline = ContinuousClock.now + .seconds(5)
            while !input.isReadyForMoreMediaData {
                guard ContinuousClock.now < deadline else {
                    throw NSError(
                        domain: "SurfaceProbeVideoWriter", code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for video writer"])
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            var buffer: CVPixelBuffer?
            XCTAssertEqual(
                CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(adaptor.pixelBufferPool), &buffer),
                kCVReturnSuccess)
            let pixelBuffer = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixelBuffer)).assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
            for y in 0..<180 {
                for x in 0..<320 {
                    let offset = y * stride + x * 4
                    bytes[offset] = 255
                    bytes[offset + 1] = x < 160 ? 240 : 20
                    bytes[offset + 2] = x < 160 ? 20 : 240
                    bytes[offset + 3] = 40
                }
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            XCTAssertTrue(adaptor.append(pixelBuffer, withPresentationTime: CMTime(value: Int64(index), timescale: 1)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return url
    }
    private func makePlayer() -> PlayerStateViewModel {
        PlayerStateViewModel(
            videoURL: nil, audioURL: nil, title: "Surface geometry probe", referer: "https://www.bilibili.com",
            engine: AVPlayerHLSBridgeEngine())
    }
    private func findSurface(in view: UIView) -> VideoSurfaceContainerView? {
        if let surface = view as? VideoSurfaceContainerView { return surface }
        return view.subviews.lazy.compactMap { self.findSurface(in: $0) }.first
    }
    private func findDanmakuHost(in view: UIView) -> DanmakuRendererHostView? {
        if let host = view as? DanmakuRendererHostView { return host }
        return view.subviews.lazy.compactMap { self.findDanmakuHost(in: $0) }.first
    }
    private func findView(withIdentifier identifier: String, in view: UIView) -> UIView? {
        if view.accessibilityIdentifier == identifier { return view }
        return view.subviews.lazy.compactMap { self.findView(withIdentifier: identifier, in: $0) }.first
    }
    func testPortraitFeedLiveStandbyHandoffRejectsFailedMPVAndMismatchedPreviewBeforePromotion() async throws {
        let previousSettingsPreference = PlayerSettings.shared.playbackEnginePreference
        let previousAirPlayOverride = PortraitFeedStandbyTestHooks.airPlayRouteActiveOverride
        PlayerSettings.shared.setPlaybackEnginePreference(.avPlayer)
        PortraitFeedStandbyTestHooks.airPlayRouteActiveOverride = false
        let suiteName = "VideoDetailSurfaceHostTests.StandbyReject.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer {
            PortraitFeedStandbyTestHooks.airPlayRouteActiveOverride = previousAirPlayOverride
            PlayerSettings.shared.setPlaybackEnginePreference(previousSettingsPreference)
            defaults.removePersistentDomain(forName: suiteName)
            coordinator.stopActivePlayback()
        }

        let libraryStore = LibraryStore(userDefaults: defaults)
        let dependencies = AppDependencies()
        let videoA = makePortraitVideo(bvid: "BV1HANDOFFA", cid: 101)
        let videoB = makePortraitVideo(bvid: "BV1HANDOFFB", cid: 202)
        let videoC = makePortraitVideo(bvid: "BV1HANDOFFC", cid: 303)
        let detail = VideoDetailViewModel(
            seedVideo: videoA, api: dependencies.api, libraryStore: libraryStore,
            sessionStore: dependencies.sessionStore, sponsorBlockService: dependencies.sponsorBlockService)
        let session = PortraitFeedSession(
            startVideo: videoA, candidates: [videoA, videoB, videoC], source: nil, providers: [],
            allowsVerticalPaging: true)
        detail.portraitFeed = session
        let initialPlayer = makePlayer()
        let host = makeShellHost(
            player: initialPlayer, detail: detail, dependencies: dependencies,
            runtime: VideoDetailRuntimeSettingsStore())
        host.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        host.attachPortraitFeedPagingIfNeeded()
        host.layoutIfNeeded()
        let views = try XCTUnwrap(host.portraitFeedPagingViewsForTesting)
        defer {
            detail.clearPortraitFeedStandby()
            detail.stopAndClearStablePlayer()
            host.tearDown()
            initialPlayer.stop()
        }

        // 1) Standby fails during swipe after preview was already ready.
        let failedEngine = PortraitStandbyPreviewTestEngine()
        let failedStandby = try await makeReadyStandbyEntry(for: videoB, cid: 202, engine: failedEngine)
        detail.portraitFeedStandbyEntry = failedStandby
        host.portraitFeedUpdateStandbyPreview(for: videoB, player: failedEngine.previewAVPlayer)
        views.neighborImageView.previewReadyForDisplayOverrideForTesting = true
        XCTAssertTrue(views.canBeginLiveStandbyHandoff(for: videoB))
        XCTAssertTrue(detail.canBeginPortraitFeedLiveStandbyHandoff(for: videoB, previewPlayer: views.standbyPreviewPlayer))

        failedEngine.onPlaybackStateChange?(.failed("standby timeout"))
        XCTAssertTrue(failedStandby.playerViewModel.isStandbyPrewarmFailed)
        await finishPortraitFeedPaging(host: host, direction: .next, neighbor: videoB) {
            XCTAssertNil(detail.consumePortraitFeedStandby(for: videoB.bvid, cid: 202))
        }
        XCTAssertFalse(views.isLiveStandbyHandoffActive)
        XCTAssertNil(views.neighborImageView.previewPlayer)
        XCTAssertTrue(views.neighborImageView.isHidden)
        XCTAssertTrue(views.neighborImageView.superview === host.pausedHeaderClipContainerForTesting)
        XCTAssertFalse(views.placeholderImageView.isHidden)
        XCTAssertFalse(views.hasStandbyPreview)

        // 2) Engine switches to MPV during swipe after preview was already ready.
        let mpvEngine = PortraitStandbyPreviewTestEngine()
        let mpvStandby = try await makeReadyStandbyEntry(for: videoB, cid: 202, engine: mpvEngine)
        detail.portraitFeedStandbyEntry = mpvStandby
        host.portraitFeedUpdateStandbyPreview(for: videoB, player: mpvEngine.previewAVPlayer)
        views.neighborImageView.previewReadyForDisplayOverrideForTesting = true
        libraryStore.setPlaybackEnginePreference(.mpv)
        XCTAssertFalse(detail.canBeginPortraitFeedLiveStandbyHandoff(for: videoB, previewPlayer: views.standbyPreviewPlayer))
        await finishPortraitFeedPaging(host: host, direction: .next, neighbor: videoB) {
            XCTAssertNil(detail.consumePortraitFeedStandby(for: videoB.bvid, cid: 202))
        }
        XCTAssertFalse(views.isLiveStandbyHandoffActive)
        XCTAssertNil(views.neighborImageView.previewPlayer)
        XCTAssertTrue(views.neighborImageView.isHidden)
        XCTAssertTrue(views.neighborImageView.superview === host.pausedHeaderClipContainerForTesting)
        XCTAssertFalse(views.placeholderImageView.isHidden)

        // 3) AirPlay becomes active during swipe after preview was already ready.
        libraryStore.setPlaybackEnginePreference(.avPlayer)
        let airPlayEngine = PortraitStandbyPreviewTestEngine()
        let airPlayStandby = try await makeReadyStandbyEntry(for: videoB, cid: 202, engine: airPlayEngine)
        detail.portraitFeedStandbyEntry = airPlayStandby
        host.portraitFeedUpdateStandbyPreview(for: videoB, player: airPlayEngine.previewAVPlayer)
        views.neighborImageView.previewReadyForDisplayOverrideForTesting = true
        PortraitFeedStandbyTestHooks.airPlayRouteActiveOverride = true
        XCTAssertFalse(detail.canBeginPortraitFeedLiveStandbyHandoff(for: videoB, previewPlayer: views.standbyPreviewPlayer))
        await finishPortraitFeedPaging(host: host, direction: .next, neighbor: videoB) {
            XCTAssertNil(detail.consumePortraitFeedStandby(for: videoB.bvid, cid: 202))
        }
        XCTAssertFalse(views.isLiveStandbyHandoffActive)
        XCTAssertNil(views.neighborImageView.previewPlayer)
        XCTAssertTrue(views.neighborImageView.isHidden)
        XCTAssertTrue(views.neighborImageView.superview === host.pausedHeaderClipContainerForTesting)
        XCTAssertFalse(views.placeholderImageView.isHidden)
        PortraitFeedStandbyTestHooks.airPlayRouteActiveOverride = false

        // 4) CID mismatch and AVPlayer object identity mismatch are rejected before promotion.
        let mismatchEngine = PortraitStandbyPreviewTestEngine()
        let wrongCIDStandby = try await makeReadyStandbyEntry(for: videoB, cid: 999, engine: mismatchEngine)
        detail.portraitFeedStandbyEntry = wrongCIDStandby
        host.portraitFeedUpdateStandbyPreview(for: videoB, player: mismatchEngine.previewAVPlayer)
        views.neighborImageView.previewReadyForDisplayOverrideForTesting = true
        XCTAssertFalse(detail.canBeginPortraitFeedLiveStandbyHandoff(for: videoB, previewPlayer: views.standbyPreviewPlayer))
        await finishPortraitFeedPaging(host: host, direction: .next, neighbor: videoB) {
            XCTAssertNil(detail.consumePortraitFeedStandby(for: videoB.bvid, cid: 202))
        }
        XCTAssertFalse(views.isLiveStandbyHandoffActive)
        XCTAssertNil(views.neighborImageView.previewPlayer)
        XCTAssertTrue(views.neighborImageView.isHidden)
        XCTAssertFalse(views.placeholderImageView.isHidden)

        let identityEngine = PortraitStandbyPreviewTestEngine()
        let identityStandby = try await makeReadyStandbyEntry(for: videoB, cid: 202, engine: identityEngine)
        detail.portraitFeedStandbyEntry = identityStandby
        let stalePlayer = AVPlayer()
        host.portraitFeedUpdateStandbyPreview(for: videoB, player: stalePlayer)
        views.neighborImageView.previewReadyForDisplayOverrideForTesting = true
        XCTAssertFalse(detail.canBeginPortraitFeedLiveStandbyHandoff(for: videoB, previewPlayer: views.standbyPreviewPlayer))
        await finishPortraitFeedPaging(host: host, direction: .next, neighbor: videoB)
        XCTAssertFalse(views.isLiveStandbyHandoffActive)
        XCTAssertNil(views.neighborImageView.previewPlayer)
        XCTAssertTrue(views.neighborImageView.isHidden)
        XCTAssertFalse(views.placeholderImageView.isHidden)
    }

    func testPortraitFeedLiveStandbyHandoffRollsBackImmediatelyWhenRejectedAfterBegin() async throws {
        let previousSettingsPreference = PlayerSettings.shared.playbackEnginePreference
        let previousAirPlayOverride = PortraitFeedStandbyTestHooks.airPlayRouteActiveOverride
        PlayerSettings.shared.setPlaybackEnginePreference(.avPlayer)
        PortraitFeedStandbyTestHooks.airPlayRouteActiveOverride = false
        let suiteName = "VideoDetailSurfaceHostTests.StandbyRollback.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer {
            PortraitFeedStandbyTestHooks.airPlayRouteActiveOverride = previousAirPlayOverride
            PlayerSettings.shared.setPlaybackEnginePreference(previousSettingsPreference)
            defaults.removePersistentDomain(forName: suiteName)
            coordinator.stopActivePlayback()
        }

        let libraryStore = LibraryStore(userDefaults: defaults)
        let dependencies = AppDependencies()
        let videoA = makePortraitVideo(bvid: "BV1ROLLBACKA", cid: 111)
        let videoB = makePortraitVideo(bvid: "BV1ROLLBACKB", cid: 222)
        let detail = VideoDetailViewModel(
            seedVideo: videoA, api: dependencies.api, libraryStore: libraryStore,
            sessionStore: dependencies.sessionStore, sponsorBlockService: dependencies.sponsorBlockService)
        let session = PortraitFeedSession(
            startVideo: videoA, candidates: [videoA, videoB], source: nil, providers: [], allowsVerticalPaging: true)
        detail.portraitFeed = session
        let initialPlayer = makePlayer()
        let host = makeShellHost(
            player: initialPlayer, detail: detail, dependencies: dependencies,
            runtime: VideoDetailRuntimeSettingsStore())
        host.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        host.attachPortraitFeedPagingIfNeeded()
        host.layoutIfNeeded()
        let views = try XCTUnwrap(host.portraitFeedPagingViewsForTesting)
        defer {
            detail.clearPortraitFeedStandby()
            detail.stopAndClearStablePlayer()
            host.tearDown()
            initialPlayer.stop()
        }

        // Simulate live handoff already begun when VM immediately rejects standby via clearPortraitFeedStandby().
        let standbyEngine = PortraitStandbyPreviewTestEngine()
        let standbyEntry = try await makeReadyStandbyEntry(for: videoB, cid: 222, engine: standbyEngine)
        detail.portraitFeedStandbyEntry = standbyEntry
        host.portraitFeedUpdateStandbyPreview(for: videoB, player: standbyEngine.previewAVPlayer)
        views.beginLiveStandbyHandoff(for: videoB)
        host.pausedHeaderContentContainerForTesting.addSubview(views.neighborImageView)
        XCTAssertTrue(views.isLiveStandbyHandoffActive)
        XCTAssertTrue(views.neighborImageView.superview === host.pausedHeaderContentContainerForTesting)
        XCTAssertTrue(views.neighborImageView.previewPlayer === standbyEngine.previewAVPlayer)
        XCTAssertTrue(views.placeholderImageView.isHidden)

        detail.clearPortraitFeedStandby()
        XCTAssertFalse(views.isLiveStandbyHandoffActive)
        XCTAssertNil(views.neighborImageView.previewPlayer)
        XCTAssertTrue(views.neighborImageView.isHidden)
        XCTAssertTrue(views.neighborImageView.superview === host.pausedHeaderClipContainerForTesting)
        XCTAssertFalse(views.placeholderImageView.isHidden)

        // Also verify portraitFeedPagingDidSettle rolls back an unpromoted live handoff layer.
        let settleEngine = PortraitStandbyPreviewTestEngine()
        host.portraitFeedUpdateStandbyPreview(for: videoB, player: settleEngine.previewAVPlayer)
        views.beginLiveStandbyHandoff(for: videoB)
        host.pausedHeaderContentContainerForTesting.addSubview(views.neighborImageView)
        XCTAssertTrue(views.isLiveStandbyHandoffActive)

        host.portraitFeedPagingDidSettle(switchedTo: videoB)
        XCTAssertFalse(views.isLiveStandbyHandoffActive)
        XCTAssertNil(views.neighborImageView.previewPlayer)
        XCTAssertTrue(views.neighborImageView.isHidden)
        XCTAssertTrue(views.neighborImageView.superview === host.pausedHeaderClipContainerForTesting)
        XCTAssertFalse(views.placeholderImageView.isHidden)
    }

    func testPortraitFeedLiveStandbyHandoffSucceedsForValidPreviewAndSurvivesNextStandbyClear() async throws {
        let previousSettingsPreference = PlayerSettings.shared.playbackEnginePreference
        let previousAirPlayOverride = PortraitFeedStandbyTestHooks.airPlayRouteActiveOverride
        PlayerSettings.shared.setPlaybackEnginePreference(.avPlayer)
        PortraitFeedStandbyTestHooks.airPlayRouteActiveOverride = false
        let suiteName = "VideoDetailSurfaceHostTests.StandbySuccess.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer {
            PortraitFeedStandbyTestHooks.airPlayRouteActiveOverride = previousAirPlayOverride
            PlayerSettings.shared.setPlaybackEnginePreference(previousSettingsPreference)
            defaults.removePersistentDomain(forName: suiteName)
            coordinator.stopActivePlayback()
        }

        let libraryStore = LibraryStore(userDefaults: defaults)
        let dependencies = AppDependencies()
        let videoA = makePortraitVideo(bvid: "BV1GOODA", cid: 101)
        let videoB = makePortraitVideo(bvid: "BV1GOODB", cid: 202)
        let videoC = makePortraitVideo(bvid: "BV1GOODC", cid: 303)
        let detail = VideoDetailViewModel(
            seedVideo: videoA, api: dependencies.api, libraryStore: libraryStore,
            sessionStore: dependencies.sessionStore, sponsorBlockService: dependencies.sponsorBlockService)
        let session = PortraitFeedSession(
            startVideo: videoA, candidates: [videoA, videoB, videoC], source: nil, providers: [],
            allowsVerticalPaging: true)
        detail.portraitFeed = session
        let initialPlayer = makePlayer()
        let host = makeShellHost(
            player: initialPlayer, detail: detail, dependencies: dependencies,
            runtime: VideoDetailRuntimeSettingsStore())
        host.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        host.attachPortraitFeedPagingIfNeeded()
        host.layoutIfNeeded()
        let views = try XCTUnwrap(host.portraitFeedPagingViewsForTesting)
        defer {
            detail.clearPortraitFeedStandby()
            detail.stopAndClearStablePlayer()
            host.tearDown()
            initialPlayer.stop()
        }

        let standbyEngineB = PortraitStandbyPreviewTestEngine()
        let standbyEntryB = try await makeReadyStandbyEntry(for: videoB, cid: 202, engine: standbyEngineB)
        detail.portraitFeedStandbyEntry = standbyEntryB
        host.portraitFeedUpdateStandbyPreview(for: videoB, player: standbyEngineB.previewAVPlayer)
        views.neighborImageView.previewReadyForDisplayOverrideForTesting = true
        XCTAssertTrue(detail.canBeginPortraitFeedLiveStandbyHandoff(for: videoB, previewPlayer: views.standbyPreviewPlayer))

        await finishPortraitFeedPaging(host: host, direction: .next, neighbor: videoB) {
            detail.switchToPortraitFeedVideo(videoB)
            host.portraitFeedPagingDidSettle(switchedTo: videoB)
        }
        XCTAssertTrue(views.isLiveStandbyHandoffActive)
        XCTAssertTrue(views.neighborImageView.superview === host.pausedHeaderContentContainerForTesting)
        XCTAssertTrue(views.neighborImageView.previewPlayer === standbyEngineB.previewAVPlayer)
        XCTAssertFalse(views.neighborImageView.isHidden)
        XCTAssertTrue(views.placeholderImageView.isHidden)
        XCTAssertTrue(detail.stablePlayerViewModel === standbyEntryB.playerViewModel)

        // Subsequent next-slot standby clear & bind (as triggered 50ms post-commit) must not disturb valid live handoff.
        detail.clearPortraitFeedStandby()
        XCTAssertTrue(views.isLiveStandbyHandoffActive)
        XCTAssertTrue(views.neighborImageView.previewPlayer === standbyEngineB.previewAVPlayer)
        XCTAssertFalse(views.neighborImageView.isHidden)
        XCTAssertTrue(views.placeholderImageView.isHidden)

        let playerC = AVPlayer()
        host.portraitFeedUpdateStandbyPreview(for: videoC, player: playerC)
        XCTAssertTrue(views.isLiveStandbyHandoffActive)
        XCTAssertTrue(host.hasLiveStandbyHandoffInvalidationObserversForTesting)
        XCTAssertTrue(views.neighborImageView.previewPlayer === standbyEngineB.previewAVPlayer)
        XCTAssertTrue(views.hasStandbyPreview)

        let surface = VideoSurfaceContainerView()
        standbyEntryB.playerViewModel.attachSurface(surface, prefersNativePlaybackControls: false)
        defer { standbyEntryB.playerViewModel.detachSurface(surface) }
        standbyEngineB.onFirstFrame?(0)
        XCTAssertTrue(standbyEntryB.playerViewModel.isPlaybackSurfaceReady)
        for _ in 0..<80 where views.isLiveStandbyHandoffActive {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(views.isLiveStandbyHandoffActive)
        XCTAssertFalse(host.hasLiveStandbyHandoffInvalidationObserversForTesting)
        XCTAssertTrue(views.neighborImageView.superview === host.pausedHeaderClipContainerForTesting)
        XCTAssertTrue(views.neighborImageView.previewPlayer === playerC)
        XCTAssertFalse(views.neighborImageView.isHidden)
    }

    func testPortraitFeedLiveStandbyHandoffWithdrawsAutomaticallyOnAsyncFailureBeforeFirstFrame() async throws {
        let previousSettingsPreference = PlayerSettings.shared.playbackEnginePreference
        let previousAirPlayOverride = PortraitFeedStandbyTestHooks.airPlayRouteActiveOverride
        PlayerSettings.shared.setPlaybackEnginePreference(.avPlayer)
        PortraitFeedStandbyTestHooks.airPlayRouteActiveOverride = false
        let suiteName = "VideoDetailSurfaceHostTests.StandbyAsyncFailure.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer {
            PortraitFeedStandbyTestHooks.airPlayRouteActiveOverride = previousAirPlayOverride
            PlayerSettings.shared.setPlaybackEnginePreference(previousSettingsPreference)
            defaults.removePersistentDomain(forName: suiteName)
            coordinator.stopActivePlayback()
        }

        let libraryStore = LibraryStore(userDefaults: defaults)
        let dependencies = AppDependencies()
        let videoA = makePortraitVideo(bvid: "BV1ASYNCFAILA", cid: 101)
        let videoB = makePortraitVideo(bvid: "BV1ASYNCFAILB", cid: 202)
        let videoC = makePortraitVideo(bvid: "BV1ASYNCFAILC", cid: 303)
        let detail = VideoDetailViewModel(
            seedVideo: videoA, api: dependencies.api, libraryStore: libraryStore,
            sessionStore: dependencies.sessionStore, sponsorBlockService: dependencies.sponsorBlockService)
        detail.portraitFeed = PortraitFeedSession(
            startVideo: videoA, candidates: [videoA, videoB, videoC], source: nil, providers: [],
            allowsVerticalPaging: true)
        let initialPlayer = makePlayer()
        let host = makeShellHost(
            player: initialPlayer, detail: detail, dependencies: dependencies,
            runtime: VideoDetailRuntimeSettingsStore())
        host.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        host.attachPortraitFeedPagingIfNeeded()
        host.layoutIfNeeded()
        let views = try XCTUnwrap(host.portraitFeedPagingViewsForTesting)
        defer {
            detail.clearPortraitFeedStandby()
            detail.stopAndClearStablePlayer()
            host.tearDown()
            initialPlayer.stop()
        }

        let engineB = PortraitStandbyPreviewTestEngine()
        let standbyB = try await promotePortraitFeedLiveStandby(
            host: host, detail: detail, views: views, video: videoB, cid: 202, engine: engineB)
        let generationB = views.placeholderGeneration
        XCTAssertTrue(host.hasLiveStandbyHandoffInvalidationObserversForTesting)
        // Mismatched BVID or generation must never withdraw the active layer.
        XCTAssertFalse(views.withdrawLiveStandbyHandoff(expectedBVID: videoC.bvid, generation: generationB))
        XCTAssertFalse(views.withdrawLiveStandbyHandoff(expectedBVID: videoB.bvid, generation: generationB &+ 1))
        XCTAssertTrue(views.isLiveStandbyHandoffActive)

        // Async terminal failure before first frame withdraws live handoff immediately, keeping error UI visible.
        engineB.onPlaybackStateChange?(.failed("standby promoted decode failed"))
        XCTAssertNotNil(standbyB.playerViewModel.errorMessage)
        XCTAssertFalse(views.isLiveStandbyHandoffActive)
        XCTAssertFalse(host.hasLiveStandbyHandoffInvalidationObserversForTesting)
        XCTAssertNil(views.neighborImageView.previewPlayer)
        XCTAssertTrue(views.neighborImageView.isHidden)
        XCTAssertTrue(views.neighborImageView.superview === host.pausedHeaderClipContainerForTesting)
        XCTAssertTrue(views.placeholderImageView.isHidden)
    }

    func testPortraitFeedLiveStandbyHandoffWithdrawsAutomaticallyOnReplacementEngineChangeOrNoLocalFirstFrame() async throws {
        let previousSettingsPreference = PlayerSettings.shared.playbackEnginePreference
        let previousAirPlayOverride = PortraitFeedStandbyTestHooks.airPlayRouteActiveOverride
        PlayerSettings.shared.setPlaybackEnginePreference(.avPlayer)
        PortraitFeedStandbyTestHooks.airPlayRouteActiveOverride = false
        let suiteName = "VideoDetailSurfaceHostTests.StandbyInvalidation.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let coordinator = ActivePlaybackCoordinator.shared
        coordinator.stopActivePlayback()
        defer {
            PortraitFeedStandbyTestHooks.airPlayRouteActiveOverride = previousAirPlayOverride
            PlayerSettings.shared.setPlaybackEnginePreference(previousSettingsPreference)
            defaults.removePersistentDomain(forName: suiteName)
            coordinator.stopActivePlayback()
        }

        let libraryStore = LibraryStore(userDefaults: defaults)
        let dependencies = AppDependencies()
        let videoA = makePortraitVideo(bvid: "BV1INVALA", cid: 101)
        let videoB = makePortraitVideo(bvid: "BV1INVALB", cid: 202)
        let videoC = makePortraitVideo(bvid: "BV1INVALC", cid: 303)
        let videoD = makePortraitVideo(bvid: "BV1INVALD", cid: 404)
        let videoE = makePortraitVideo(bvid: "BV1INVALE", cid: 505)
        let detail = VideoDetailViewModel(
            seedVideo: videoA, api: dependencies.api, libraryStore: libraryStore,
            sessionStore: dependencies.sessionStore, sponsorBlockService: dependencies.sponsorBlockService)
        detail.portraitFeed = PortraitFeedSession(
            startVideo: videoA, candidates: [videoA, videoB, videoC, videoD, videoE], source: nil, providers: [],
            allowsVerticalPaging: true)
        let initialPlayer = makePlayer()
        let host = makeShellHost(
            player: initialPlayer, detail: detail, dependencies: dependencies,
            runtime: VideoDetailRuntimeSettingsStore())
        host.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        host.attachPortraitFeedPagingIfNeeded()
        host.layoutIfNeeded()
        let views = try XCTUnwrap(host.portraitFeedPagingViewsForTesting)
        defer {
            detail.clearPortraitFeedStandby()
            detail.stopAndClearStablePlayer()
            host.tearDown()
            initialPlayer.stop()
        }

        // 1) detail.stablePlayerViewModel replaced by another PlayerStateViewModel before first frame.
        let engineB = PortraitStandbyPreviewTestEngine()
        _ = try await promotePortraitFeedLiveStandby(
            host: host, detail: detail, views: views, video: videoB, cid: 202, engine: engineB)
        let replacementPlayer = makePlayer()
        defer { replacementPlayer.stop() }
        detail.stablePlayerViewModel = replacementPlayer
        XCTAssertFalse(views.isLiveStandbyHandoffActive)
        XCTAssertFalse(host.hasLiveStandbyHandoffInvalidationObserversForTesting)
        XCTAssertNil(views.neighborImageView.previewPlayer)
        XCTAssertTrue(views.neighborImageView.isHidden)
        XCTAssertTrue(views.neighborImageView.superview === host.pausedHeaderClipContainerForTesting)
        XCTAssertTrue(views.placeholderImageView.isHidden)

        // 2) Same PlayerStateViewModel instance changes backing preview AVPlayer identity before first frame.
        let engineC = PortraitStandbyPreviewTestEngine()
        _ = try await promotePortraitFeedLiveStandby(
            host: host, detail: detail, views: views, video: videoC, cid: 303, engine: engineC)
        engineC.danmakuSyncPlayerOverride = AVPlayer()
        engineC.onPlaybackStateChange?(.buffering)
        XCTAssertFalse(views.isLiveStandbyHandoffActive)
        XCTAssertFalse(host.hasLiveStandbyHandoffInvalidationObserversForTesting)
        XCTAssertNil(views.neighborImageView.previewPlayer)
        XCTAssertTrue(views.neighborImageView.isHidden)
        XCTAssertTrue(views.neighborImageView.superview === host.pausedHeaderClipContainerForTesting)
        XCTAssertTrue(views.placeholderImageView.isHidden)

        // 3) External playback / AirPlay becomes active before first frame (no local video first frame expected).
        let engineD = PortraitStandbyPreviewTestEngine()
        _ = try await promotePortraitFeedLiveStandby(
            host: host, detail: detail, views: views, video: videoD, cid: 404, engine: engineD)
        engineD.isExternalPlaybackActive = true
        engineD.onExternalPlaybackActiveChange?(true)
        XCTAssertFalse(views.isLiveStandbyHandoffActive)
        XCTAssertFalse(host.hasLiveStandbyHandoffInvalidationObserversForTesting)
        XCTAssertNil(views.neighborImageView.previewPlayer)
        XCTAssertTrue(views.neighborImageView.isHidden)
        XCTAssertTrue(views.neighborImageView.superview === host.pausedHeaderClipContainerForTesting)
        XCTAssertTrue(views.placeholderImageView.isHidden)

        // 4) Switching to audio-only mode before first frame withdraws live handoff immediately.
        let engineE = PortraitStandbyPreviewTestEngine()
        _ = try await promotePortraitFeedLiveStandby(
            host: host, detail: detail, views: views, video: videoE, cid: 505, engine: engineE)
        detail.playbackContentMode = .audioOnly
        XCTAssertFalse(views.isLiveStandbyHandoffActive)
        XCTAssertFalse(host.hasLiveStandbyHandoffInvalidationObserversForTesting)
        XCTAssertNil(views.neighborImageView.previewPlayer)
        XCTAssertTrue(views.neighborImageView.isHidden)
        XCTAssertTrue(views.neighborImageView.superview === host.pausedHeaderClipContainerForTesting)
        XCTAssertTrue(views.placeholderImageView.isHidden)
    }

    private func makePortraitVideo(bvid: String, cid: Int) -> VideoItem {
        VideoItem(
            bvid: bvid, aid: cid, title: bvid, pic: nil, desc: nil, duration: 30, pubdate: nil,
            owner: nil, stat: nil, cid: cid, pages: nil,
            dimension: VideoDimension(width: 1080, height: 1920, rotate: 0))
    }
    private func makeReadyStandbyEntry(
        for video: VideoItem, cid: Int, engine: PortraitStandbyPreviewTestEngine
    ) async throws -> PortraitFeedStandbyEntry {
        let standbyPlayer = PlayerStateViewModel(
            videoURL: URL(string: "https://example.com/\(video.bvid).m4s"), audioURL: nil,
            title: video.title, referer: "https://www.bilibili.com/video/\(video.bvid)",
            metricsID: video.bvid, engine: engine)
        standbyPlayer.prepareForStandbyPrewarm()
        for _ in 0..<100 where !standbyPlayer.isStandbyReady { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(standbyPlayer.isStandbyReady)
        let variant = PlayVariant(
            quality: 80, title: "1080P", videoURL: URL(string: "https://example.com/\(video.bvid).m4s"),
            audioURL: nil, videoStream: nil, audioStream: nil, codec: "HEVC", resolution: "1080x1920",
            frameRate: "60", bandwidth: 4_000_000, isHDR: false, badge: nil)
        let playURLData = PlayURLData(
            code: 0, message: nil, durl: [], dash: nil, quality: 80, acceptQuality: [80], acceptDescription: nil,
            supportFormats: [], lastPlayTime: nil, lastPlayCID: nil)
        return PortraitFeedStandbyEntry(
            bvid: video.bvid, cid: cid, playURLData: playURLData, playVariants: [variant],
            selectedVariant: variant, playerViewModel: standbyPlayer)
    }
    @discardableResult
    private func promotePortraitFeedLiveStandby(
        host: VideoDetailShellSurfaceHost, detail: VideoDetailViewModel, views: PortraitFeedSurfacePagingViews,
        video: VideoItem, cid: Int, engine: PortraitStandbyPreviewTestEngine
    ) async throws -> PortraitFeedStandbyEntry {
        let standbyEntry = try await makeReadyStandbyEntry(for: video, cid: cid, engine: engine)
        detail.portraitFeedStandbyEntry = standbyEntry
        host.portraitFeedUpdateStandbyPreview(for: video, player: engine.previewAVPlayer)
        views.neighborImageView.previewReadyForDisplayOverrideForTesting = true
        await finishPortraitFeedPaging(host: host, direction: .next, neighbor: video) {
            detail.switchToPortraitFeedVideo(video)
            host.portraitFeedPagingDidSettle(switchedTo: video)
        }
        XCTAssertTrue(views.isLiveStandbyHandoffActive)
        XCTAssertTrue(views.neighborImageView.superview === host.pausedHeaderContentContainerForTesting)
        XCTAssertTrue(views.neighborImageView.previewPlayer === engine.previewAVPlayer)
        XCTAssertFalse(views.neighborImageView.isHidden)
        XCTAssertTrue(views.placeholderImageView.isHidden)
        XCTAssertTrue(detail.stablePlayerViewModel === standbyEntry.playerViewModel)
        return standbyEntry
    }
    private func finishPortraitFeedPaging(
        host: VideoDetailShellSurfaceHost, direction: PortraitFeedDirection?, neighbor: VideoItem?,
        onCommit: @escaping @MainActor () -> Void = {}
    ) async {
        await withCheckedContinuation { continuation in
            var resumed = false
            host.portraitFeedPagingFinish(direction: direction, neighbor: neighbor, velocity: 0) {
                onCommit()
                guard !resumed else { return }
                resumed = true
                continuation.resume()
            }
        }
    }
    private func layerMatchesSurface(_ surface: VideoSurfaceContainerView, size: CGSize) -> Bool {
        let layer = surface.drawableView.layer.sublayers?.compactMap { $0 as? AVPlayerLayer }.first
        return surface.bounds.size == size && surface.drawableView.bounds.size == size && layer?.frame.size == size
            && layer?.videoGravity == .resizeAspect
    }
}

@MainActor private final class PortraitStandbyPreviewTestEngine: PlayerRenderingEngine {
    var hasMedia = false
    var needsMediaRecovery = false
    var playbackErrorMessage: String?
    var lastFailureReason: HLSBridgeFailureReason?
    var supportsPictureInPicture = false
    var isPictureInPictureActive = false
    var usesNativePlaybackControls = false
    var diagnostics = PlayerEngineDiagnostics.empty
    let previewAVPlayer = AVPlayer()
    var danmakuSyncPlayerOverride: AVPlayer?
    var danmakuSyncPlayer: AVPlayer? { danmakuSyncPlayerOverride ?? previewAVPlayer }
    var isExternalPlaybackActive = false
    var volume: Float = 1
    var isMuted = false
    var onPlaybackStateChange: (@MainActor (PlayerEnginePlaybackState) -> Void)?
    var onPlaybackIntentChange: (@MainActor (Bool) -> Void)?
    var onLoadingProgressChange: (@MainActor (Double) -> Void)?
    var onFirstFrame: (@MainActor (TimeInterval) -> Void)?
    var onExternalPlaybackActiveChange: (@MainActor (Bool) -> Void)?
    func attachSurface(_: UIView) {}
    func detachSurface(_: UIView) {}
    func refreshSurfaceLayout() {}
    func recoverSurface() {}
    func setViewModel(_: PlayerStateViewModel?) {}
    func setVideoGravity(_: AVLayerVideoGravity) {}
    func attachNativePlaybackController(_: AVPlayerViewController) {}
    func detachNativePlaybackController(_: AVPlayerViewController) {}
    func prepare(source _: PlayerStreamSource) async throws { hasMedia = true }
    func play() {
        onPlaybackIntentChange?(true)
        onPlaybackStateChange?(.playing)
    }
    func pause() {
        onPlaybackIntentChange?(false)
        onPlaybackStateChange?(.paused)
    }
    func pauseForNavigation() { pause() }
    func stop() { hasMedia = false }
    func setPlaybackRate(_: Double) {}
    func setPreferredPeakBitRate(_: Double?) {}
    func setVolume(_ volume: Float) { self.volume = volume }
    func setMuted(_ isMuted: Bool) { self.isMuted = isMuted }
    func seek(toTime time: TimeInterval) -> TimeInterval? { time }
    func seekToLiveEdge() -> TimeInterval? { nil }
    func seek(toProgress progress: Double, duration: TimeInterval?) -> TimeInterval? { duration.map { $0 * progress } }
    func seek(by interval: TimeInterval, from currentTime: TimeInterval, duration _: TimeInterval?) -> TimeInterval? {
        max(currentTime + interval, 0)
    }
    func seekAfterUserScrub(toProgress progress: Double, duration: TimeInterval?) async -> TimeInterval? {
        seek(toProgress: progress, duration: duration)
    }
    func snapshot(durationHint: TimeInterval?) -> PlayerPlaybackSnapshot {
        PlayerPlaybackSnapshot(
            currentTime: 0, duration: durationHint ?? 60, isPlaying: false, isSeekable: true, bufferedRanges: [])
    }
    func pictureInPictureContentSource() -> AVPictureInPictureController.ContentSource? { nil }
    func togglePictureInPicture() {}
    func invalidatePictureInPicturePlaybackState() {}
}
