import Combine
import SwiftUI
import UIKit
import XCTest
@testable import bili

@MainActor
final class VideoDetailCommentPopupBindingTests: XCTestCase {
    private func makeFixture() throws -> (
        dependencies: AppDependencies,
        model: VideoDetailSwiftUIContainerModel,
        overlay: VideoDetailSplitColumnOverlayController,
        popup: VideoDetailCommentPopupContainerController,
        comment: Comment
    ) {
        let dependencies = AppDependencies()
        let video = try JSONDecoder.bili.decode(
            VideoItem.self,
            from: Data(
                """
                {"bvid":"BVPopupBind1191","title":"Popup binding test","cid":1,"dimension":{"width":1080,"height":1920,"rotate":0}}
                """.utf8
            )
        )
        let comment = try JSONDecoder.bili.decode(
            Comment.self,
            from: Data(
                """
                {"rpid":101,"content":{"message":"测试评论"},"replies":[{"rpid":102,"content":{"message":"测试回复"}}]}
                """.utf8
            )
        )
        let viewModel = VideoDetailViewModel(
            seedVideo: video,
            api: dependencies.api,
            libraryStore: dependencies.libraryStore,
            sessionStore: dependencies.sessionStore,
            sponsorBlockService: dependencies.sponsorBlockService
        )
        let runtime = VideoDetailRuntimeSettingsStore()
        runtime.bind(dependencies.libraryStore)
        let model = VideoDetailSwiftUIContainerModel(
            viewModel: viewModel,
            initialVideo: video,
            runtimeSettings: runtime,
            rotationCoordinator: PlaybackRotationCoordinator(),
            initialContentTab: .comments
        )
        let overlay = VideoDetailSplitColumnOverlayController()
        let popup = VideoDetailCommentPopupContainerController(
            viewModel: viewModel,
            dependencies: dependencies,
            splitColumnOverlay: overlay,
            sheetDriver: model.contentState.sheetDriver,
            openVideoOwnerRoute: nil,
            openAppURL: nil,
            submitReply: { _, _, _ in },
            submitReplyWithMetadata: nil
        )
        return (dependencies, model, overlay, popup, comment)
    }

    private func makeSplitSnapshot(size: CGSize = CGSize(width: 1194, height: 823)) -> VideoDetailCommentPopupGeometrySnapshot {
        let layout = VideoDetailShellLayout.resolve(
            bounds: CGRect(origin: .zero, size: size),
            safeAreaTop: 24,
            safeAreaBottom: 20,
            safeAreaLeading: 0,
            safeAreaTrailing: 0,
            videoAspectRatio: 9.0 / 16.0,
            currentPlayerHeight: nil,
            isPlaybackActive: false,
            isLandscape: false,
            isPortraitFullscreen: false,
            fullscreenContentFrameSize: nil,
            horizontalSizeClass: .regular
        )
        return VideoDetailCommentPopupGeometrySnapshot(
            containerSize: size,
            adaptiveMode: layout.adaptiveMode,
            usesFullscreenLayout: layout.usesFullscreenLayout,
            playerFrame: layout.playerFrame,
            contentFrame: layout.contentFrame,
            topSafeAreaInset: 24,
            bottomSafeAreaInset: 20,
            videoAspectRatio: 9.0 / 16.0,
            collapsedBarHeight: 54,
            liveCommentsTopY: nil
        )
    }

    private func makeCompactSnapshot(size: CGSize = CGSize(width: 823, height: 823)) -> VideoDetailCommentPopupGeometrySnapshot {
        VideoDetailCommentPopupGeometrySnapshot(
            containerSize: size,
            adaptiveMode: .compactStacked,
            usesFullscreenLayout: false,
            playerFrame: CGRect(x: 0, y: 0, width: size.width, height: 463),
            contentFrame: CGRect(x: 0, y: 463, width: size.width, height: max(size.height - 463, 0)),
            topSafeAreaInset: 24,
            bottomSafeAreaInset: 20,
            videoAspectRatio: 9.0 / 16.0,
            collapsedBarHeight: 54,
            liveCommentsTopY: nil
        )
    }

    private func makeThreadPresentation(comment: Comment) -> VideoDetailCommentPopupPresentation {
        .commentThread(
            VideoDetailCommentThreadSheetPresentation(
                rootComment: comment,
                secondaryID: nil,
                targetReply: nil,
                opensDialogDirectly: false
            )
        )
    }

    private func flushMainQueue() async {
        let exp = expectation(description: "flush main queue")
        DispatchQueue.main.async { exp.fulfill() }
        await fulfillment(of: [exp], timeout: 2.0)
    }

    private func makeHostWindow(for viewController: UIViewController, frame: CGRect) throws -> UIWindow {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("No connected UIWindowScene available")
        }
        let window = UIWindow(windowScene: scene)
        window.frame = frame
        window.rootViewController = viewController
        window.makeKeyAndVisible()
        viewController.view.frame = window.bounds
        viewController.view.setNeedsLayout()
        viewController.view.layoutIfNeeded()
        return window
    }

    // MARK: - 1. Layout Synchronization & Geometry Reconciliation

    func testRestoredTwoColumnSplitOverridesQueuedCompactLayout() async throws {
        let (_, model, _, _, _) = try makeFixture()
        let coordinator = model.rotationCoordinator

        let splitLayout = model.layout(
            in: CGSize(width: 1194, height: 823),
            safeAreaTop: 24,
            safeAreaBottom: 20,
            horizontalSizeClass: .regular,
            rotationCoordinator: coordinator
        )
        XCTAssertEqual(splitLayout.adaptiveMode, .twoColumnSplit)

        let compactLayout = model.layout(
            in: CGSize(width: 600, height: 823),
            safeAreaTop: 24,
            safeAreaBottom: 20,
            horizontalSizeClass: .compact,
            rotationCoordinator: coordinator
        )
        XCTAssertEqual(compactLayout.adaptiveMode, .compactStacked)

        var emittedModes: [VideoDetailAdaptiveMode] = []
        model.onCommentPopupGeometryChange = { snapshot in
            emittedModes.append(snapshot.adaptiveMode)
        }

        model.synchronize(layout: splitLayout)
        emittedModes.removeAll()

        // Queue stale compact layout B, then restore A before main queue flushes.
        model.scheduleLayoutSynchronization(compactLayout)
        XCTAssertTrue(model.hasPendingLayoutSynchronization)
        model.scheduleLayoutSynchronization(splitLayout)

        await flushMainQueue()

        XCTAssertFalse(model.hasPendingLayoutSynchronization)
        XCTAssertFalse(emittedModes.contains(.compactStacked), "Queued stale compact layout must not commit")
        XCTAssertEqual(model.commentPopupGeometrySnapshot.adaptiveMode, .twoColumnSplit)
        XCTAssertTrue(model.isTwoColumnSplitActive)
    }

    func testTwoColumnSplitThresholdsAcrossSizeClasses() {
        for sizeClass: UserInterfaceSizeClass? in [.regular, .compact, nil] {
            let mode = AdaptiveLayoutPolicy.videoDetailMode(
                containerSize: CGSize(width: 1194, height: 823),
                horizontalSizeClass: sizeClass,
                isFullscreenActive: false,
                adaptiveEnabled: true
            )
            XCTAssertEqual(mode, .twoColumnSplit, "1194x823 must stay two-column split for \(String(describing: sizeClass))")
        }

        let shortCompact = AdaptiveLayoutPolicy.videoDetailMode(
            containerSize: CGSize(width: 1194, height: 480),
            horizontalSizeClass: .compact,
            isFullscreenActive: false,
            adaptiveEnabled: true
        )
        XCTAssertEqual(shortCompact, .compactStacked)

        let shortRegular = AdaptiveLayoutPolicy.videoDetailMode(
            containerSize: CGSize(width: 1194, height: 480),
            horizontalSizeClass: .regular,
            isFullscreenActive: false,
            adaptiveEnabled: true
        )
        XCTAssertEqual(shortRegular, .twoColumnSplit)
    }

    func testPopupViewDidLayoutSubviewsDoesNotPatchContainerSizeOntoStaleSnapshot() throws {
        let (_, _, _, popup, comment) = try makeFixture()
        let window = try makeHostWindow(for: popup, frame: CGRect(x: 0, y: 0, width: 823, height: 823))
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        popup.updateGeometry(makeCompactSnapshot(size: CGSize(width: 823, height: 823)))
        popup.updatePresentation(makeThreadPresentation(comment: comment), animated: false)
        XCTAssertEqual(popup.resolvedGeometry.clipFrame.width, 823, accuracy: 0.5)

        // Expand popup container view bounds to landscape without sending a fresh geometry snapshot.
        popup.view.frame = CGRect(x: 0, y: 0, width: 1194, height: 823)
        popup.view.setNeedsLayout()
        popup.view.layoutIfNeeded()

        XCTAssertEqual(popup.geometrySnapshot.containerSize.width, 823, accuracy: 0.5)
        XCTAssertEqual(popup.resolvedGeometry.clipFrame.width, 823, accuracy: 0.5)

        // Deliver complete split snapshot -> popup snaps cleanly to right column.
        let splitSnapshot = makeSplitSnapshot(size: CGSize(width: 1194, height: 823))
        popup.updateGeometry(splitSnapshot)
        XCTAssertEqual(popup.geometrySnapshot.adaptiveMode, .twoColumnSplit)
        XCTAssertGreaterThan(popup.resolvedGeometry.clipFrame.minX, 0)
        XCTAssertEqual(popup.resolvedGeometry.clipFrame.width, splitSnapshot.contentFrame.width, accuracy: 0.5)

        // Empty transient snapshot must not clobber the valid active split snapshot.
        popup.updateGeometry(.empty)
        XCTAssertEqual(popup.geometrySnapshot.adaptiveMode, .twoColumnSplit)
        XCTAssertGreaterThan(popup.resolvedGeometry.clipFrame.minX, 0)
    }

    func testStaleCompactDriverIgnoredForTwoColumnAndMismatchedWidth() throws {
        let (_, _, _, popup, comment) = try makeFixture()
        let window = try makeHostWindow(for: popup, frame: CGRect(x: 0, y: 0, width: 1194, height: 823))
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let splitSnapshot = makeSplitSnapshot(size: CGSize(width: 1194, height: 823))
        popup.updateGeometry(splitSnapshot)
        popup.updatePresentation(makeThreadPresentation(comment: comment), animated: false)

        let staleCompactConfig = VideoDetailContentSheetConfiguration(
            restingTopY: 463,
            minimumTopY: 54,
            standardPlayerHeight: VideoDetailShellLayout.standardPlayerHeight(forWidth: 823),
            topSafeArea: 24,
            isPausedCoverMode: true,
            isCompactStacked: true
        )
        popup.applyPausedHeaderState(outerOffset: 100, configuration: staleCompactConfig)
        XCTAssertNil(popup.geometrySnapshot.liveCommentsTopY)
        XCTAssertEqual(popup.geometrySnapshot.adaptiveMode, .twoColumnSplit)

        // Switch to compact at width 390; mismatched 823-width driver config must be ignored.
        popup.updateGeometry(makeCompactSnapshot(size: CGSize(width: 390, height: 844)))
        popup.applyPausedHeaderState(outerOffset: 80, configuration: staleCompactConfig)
        XCTAssertNil(popup.geometrySnapshot.liveCommentsTopY)

        // Matching 390-width driver config DOES move liveCommentsTopY.
        let matchingConfig = VideoDetailContentSheetConfiguration(
            restingTopY: 400,
            minimumTopY: 54,
            standardPlayerHeight: VideoDetailShellLayout.standardPlayerHeight(forWidth: 390),
            topSafeArea: 24,
            isPausedCoverMode: true,
            isCompactStacked: true
        )
        popup.applyPausedHeaderState(outerOffset: 100, configuration: matchingConfig)
        XCTAssertEqual(popup.geometrySnapshot.liveCommentsTopY ?? -1, 324, accuracy: 0.5)
    }

    // MARK: - 2. Unclosable Popup Prevention

    func testSameRouteRefreshDuringDismissDoesNotRevokeExit() throws {
        let (_, _, _, popup, comment) = try makeFixture()
        let window = try makeHostWindow(for: popup, frame: CGRect(x: 0, y: 0, width: 1194, height: 823))
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        popup.updateGeometry(makeSplitSnapshot())
        let presentation = makeThreadPresentation(comment: comment)
        var dismissedIDs: [UUID] = []
        popup.onDidDismiss = { dismissedIDs.append($0) }

        popup.updatePresentation(presentation, animated: false)
        popup.dismissPopup(animated: true)
        XCTAssertEqual(popup.dismissingPresentationID, presentation.id)
        XCTAssertFalse(popup.hasActivePopup)

        // Refreshing the same UUID mid-dismiss must NOT cancel or re-open the card.
        popup.updatePresentation(presentation, animated: true)
        XCTAssertEqual(popup.dismissingPresentationID, presentation.id)
        XCTAssertFalse(popup.hasActivePopup)

        // Finish exit animation.
        popup.activeAnimator?.stopAnimation(false)
        popup.activeAnimator?.finishAnimation(at: .end)
        XCTAssertNil(popup.activePresentationID)
        XCTAssertNil(popup.dismissingPresentationID)
        XCTAssertEqual(dismissedIDs, [presentation.id])
    }

    func testInterruptedDismissAnimatorCompletesTeardownForAllPositions() throws {
        let (_, _, _, popup, comment) = try makeFixture()
        let window = try makeHostWindow(for: popup, frame: CGRect(x: 0, y: 0, width: 1194, height: 823))
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        popup.updateGeometry(makeSplitSnapshot())
        var dismissedIDs: [UUID] = []
        popup.onDidDismiss = { dismissedIDs.append($0) }

        for position in [UIViewAnimatingPosition.end, .current, .start] {
            let presentation = makeThreadPresentation(comment: comment)
            popup.updatePresentation(presentation, animated: false)
            XCTAssertTrue(popup.hasActivePopup)

            popup.dismissPopup(animated: true)
            let animator = try XCTUnwrap(popup.activeAnimator)
            animator.stopAnimation(false)
            animator.finishAnimation(at: position)

            XCTAssertNil(popup.activePresentationID, "position=\(position.rawValue) must clear activePresentationID")
            XCTAssertNil(popup.dismissingPresentationID, "position=\(position.rawValue) must clear dismissingPresentationID")
            XCTAssertEqual(dismissedIDs.last, presentation.id)
            XCTAssertFalse(popup.view.isUserInteractionEnabled)
        }
        XCTAssertEqual(dismissedIDs.count, 3)
    }

    func testSceneLifecyclePreservesStablePopupAndFinalizesInFlightDismiss() throws {
        let (_, _, _, popup, comment) = try makeFixture()
        let window = try makeHostWindow(for: popup, frame: CGRect(x: 0, y: 0, width: 1194, height: 823))
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        popup.updateGeometry(makeSplitSnapshot())
        var dismissedIDs: [UUID] = []
        popup.onDidDismiss = { dismissedIDs.append($0) }

        let stable = makeThreadPresentation(comment: comment)
        popup.updatePresentation(stable, animated: false)
        popup.sceneWillDeactivate()
        popup.sceneDidActivate()
        XCTAssertTrue(popup.hasActivePopup)
        XCTAssertEqual(popup.activePresentationID, stable.id)
        XCTAssertTrue(popup.view.isUserInteractionEnabled)
        XCTAssertTrue(dismissedIDs.isEmpty)

        // Start dismiss, then background scene -> dismissal must settle immediately.
        popup.dismissPopup(animated: true)
        XCTAssertEqual(popup.dismissingPresentationID, stable.id)
        popup.sceneWillDeactivate()
        XCTAssertNil(popup.activePresentationID)
        XCTAssertNil(popup.dismissingPresentationID)
        XCTAssertEqual(dismissedIDs, [stable.id])
    }

    func testStaleExpectedIDDismissDoesNotCloseNewPresentation() throws {
        let (_, _, _, popup, comment) = try makeFixture()
        let window = try makeHostWindow(for: popup, frame: CGRect(x: 0, y: 0, width: 1194, height: 823))
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        popup.updateGeometry(makeSplitSnapshot())
        let first = makeThreadPresentation(comment: comment)
        let second = makeThreadPresentation(comment: comment)
        popup.updatePresentation(first, animated: false)
        popup.updatePresentation(second, animated: false)

        popup.dismissPopup(animated: false, expectedID: first.id)
        XCTAssertTrue(popup.hasActivePopup)
        XCTAssertEqual(popup.activePresentationID, second.id)
    }

    func testDismissAllDoesNotPublishRedundantNilDialog() {
        let overlay = VideoDetailSplitColumnOverlayController()
        var emissions = 0
        let cancellable = overlay.$commentDialogSheet.dropFirst().sink { _ in
            emissions += 1
        }
        defer { cancellable.cancel() }

        overlay.dismissAll()
        overlay.dismissAll()
        XCTAssertEqual(emissions, 0)
    }

    // MARK: - 3. Continuous Pull-Down Handoff

    private func installVerticalScrollView(in popup: VideoDetailCommentPopupContainerController, bounces: Bool) -> UIScrollView {
        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 80, width: 400, height: 700))
        scrollView.contentSize = CGSize(width: 400, height: 1400)
        scrollView.bounces = bounces
        scrollView.contentOffset = .zero
        popup.view.layoutIfNeeded()
        // Install inside the popup's cardSurfaceView hierarchy via the active content host.
        if let cardSurface = popup.view.subviews.first?.subviews.first?.subviews.first {
            scrollView.frame = CGRect(x: 0, y: 80, width: cardSurface.bounds.width, height: max(cardSurface.bounds.height - 80, 100))
            cardSurface.addSubview(scrollView)
        }
        return scrollView
    }

    func testZeroOverscrollPullDownAtScrollTopStaysEngagedAndDismisses() throws {
        for initialBounces in [true, false] {
            let (_, _, _, popup, comment) = try makeFixture()
            let window = try makeHostWindow(for: popup, frame: CGRect(x: 0, y: 0, width: 1194, height: 823))
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }

            popup.updateGeometry(makeSplitSnapshot())
            var dismissedIDs: [UUID] = []
            popup.onDidDismiss = { dismissedIDs.append($0) }
            let presentation = makeThreadPresentation(comment: comment)
            popup.updatePresentation(presentation, animated: false)

            let scrollView = installVerticalScrollView(in: popup, bounces: initialBounces)
            let location = CGPoint(x: 150, y: 200)

            // Begin dragging slightly below scroll top so .began does NOT engage yet.
            scrollView.contentOffset = CGPoint(x: 0, y: 20)
            popup.processVerticalDismissPan(
                state: .began,
                location: location,
                translation: .zero,
                velocity: .zero
            )
            // Scroll reaches top with zero overscroll on .changed -> engageVerticalDrag sets
            // verticalDragOriginTranslationY = 10, so effectiveY == 0 on this exact frame!
            scrollView.contentOffset = .zero
            popup.processVerticalDismissPan(
                state: .changed,
                location: location,
                translation: CGPoint(x: 0, y: 10),
                velocity: CGPoint(x: 0, y: 100)
            )
            XCTAssertFalse(scrollView.bounces, "scrollView must be locked while engaged at effectiveY == 0")

            // Small negative jitter within [-1.0, 0) stays engaged (effectiveY == -0.5).
            popup.processVerticalDismissPan(
                state: .changed,
                location: location,
                translation: CGPoint(x: 0, y: 9.5),
                velocity: CGPoint(x: 0, y: -10)
            )
            XCTAssertFalse(scrollView.bounces)

            // Continue pulling down 120pt -> card must translate smoothly and stay engaged.
            popup.processVerticalDismissPan(
                state: .changed,
                location: location,
                translation: CGPoint(x: 0, y: 130),
                velocity: CGPoint(x: 0, y: 400)
            )
            let cardView = try XCTUnwrap(popup.view.subviews.first?.subviews.first)
            XCTAssertEqual(cardView.transform.ty, 120, accuracy: 0.5)

            // End drag -> bounces restored and dismissal started.
            popup.processVerticalDismissPan(
                state: .ended,
                location: location,
                translation: CGPoint(x: 0, y: 130),
                velocity: CGPoint(x: 0, y: 400)
            )
            XCTAssertEqual(scrollView.bounces, initialBounces)
            XCTAssertEqual(popup.dismissingPresentationID, presentation.id)
        }
    }

    func testGenuineUpwardPushHandsBackToScrollAndCancelledDuringDismissRestoresBounces() throws {
        let (_, _, _, popup, comment) = try makeFixture()
        let window = try makeHostWindow(for: popup, frame: CGRect(x: 0, y: 0, width: 1194, height: 823))
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        popup.updateGeometry(makeSplitSnapshot())
        popup.updatePresentation(makeThreadPresentation(comment: comment), animated: false)
        let scrollView = installVerticalScrollView(in: popup, bounces: true)
        let location = CGPoint(x: 150, y: 200)

        scrollView.contentOffset = CGPoint(x: 0, y: 15)
        popup.processVerticalDismissPan(
            state: .began,
            location: location,
            translation: .zero,
            velocity: .zero
        )
        scrollView.contentOffset = .zero
        popup.processVerticalDismissPan(
            state: .changed,
            location: location,
            translation: CGPoint(x: 0, y: 10),
            velocity: CGPoint(x: 0, y: 50)
        )
        XCTAssertFalse(scrollView.bounces)

        // Genuine upward push past -1.0pt (effectiveY == -3) disengages and restores bounces.
        popup.processVerticalDismissPan(
            state: .changed,
            location: location,
            translation: CGPoint(x: 0, y: 7),
            velocity: CGPoint(x: 0, y: -60)
        )
        XCTAssertTrue(scrollView.bounces)

        // Re-engage, trigger dismiss, then deliver .cancelled -> bounces MUST stay restored.
        popup.processVerticalDismissPan(
            state: .changed,
            location: location,
            translation: CGPoint(x: 0, y: 12),
            velocity: CGPoint(x: 0, y: 60)
        )
        XCTAssertFalse(scrollView.bounces)
        popup.dismissPopup(animated: true)
        popup.processVerticalDismissPan(
            state: .cancelled,
            location: location,
            translation: CGPoint(x: 0, y: 12),
            velocity: .zero
        )
        XCTAssertTrue(scrollView.bounces)
    }
}
