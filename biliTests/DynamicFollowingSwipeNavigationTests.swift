import CoreGraphics
import Foundation
import UIKit
import XCTest

@testable import bili

final class DynamicFollowingSwipeNavigationTests: XCTestCase {
    private func makeEntry(mid: Int, name: String, unread: Bool = false) -> DynamicFollowingEntry {
        DynamicFollowingEntry(mid: mid, name: name, face: nil, hasUnreadUpdate: unread)
    }

    func testFollowsVisibleAvatarOrderAndDoesNotWrapAtBoundaries() {
        let up1 = makeEntry(mid: 101, name: "UP甲", unread: true)
        let up2 = makeEntry(mid: 202, name: "UP乙", unread: true)
        let up3 = makeEntry(mid: 303, name: "UP丙", unread: false)
        let entries = [up1, up2, up3]

        // Index 0 (「全部动态」): right swipe blocked (no wrap), left swipe advances to first visible UP.
        XCTAssertNil(
            DynamicFollowingSwipePolicy.adjacentTarget(from: .all, entries: entries, horizontalDelta: 80))
        XCTAssertEqual(
            DynamicFollowingSwipePolicy.adjacentTarget(from: .all, entries: entries, horizontalDelta: -80),
            .uploader(up1.owner))

        // Index 1 (UP甲): right swipe returns to 「全部动态」, left swipe advances to UP乙.
        XCTAssertEqual(
            DynamicFollowingSwipePolicy.adjacentTarget(from: .uploader(up1.owner), entries: entries, horizontalDelta: 80),
            .all)
        XCTAssertEqual(
            DynamicFollowingSwipePolicy.adjacentTarget(from: .uploader(up1.owner), entries: entries, horizontalDelta: -80),
            .uploader(up2.owner))

        // Index 2 (UP乙): neighbors are UP甲 and UP丙.
        XCTAssertEqual(
            DynamicFollowingSwipePolicy.adjacentTarget(from: .uploader(up2.owner), entries: entries, horizontalDelta: 80),
            .uploader(up1.owner))
        XCTAssertEqual(
            DynamicFollowingSwipePolicy.adjacentTarget(from: .uploader(up2.owner), entries: entries, horizontalDelta: -80),
            .uploader(up3.owner))

        // Last loaded index (UP丙): right swipe returns to UP乙, left swipe blocked (no wrap).
        XCTAssertEqual(
            DynamicFollowingSwipePolicy.adjacentTarget(from: .uploader(up3.owner), entries: entries, horizontalDelta: 80),
            .uploader(up2.owner))
        XCTAssertNil(
            DynamicFollowingSwipePolicy.adjacentTarget(from: .uploader(up3.owner), entries: entries, horizontalDelta: -80))

        // Unloaded / non-visible UP and non-all/non-UP feed kinds (e.g. 投稿/番剧/专栏) disable swipe.
        let unknownOwner = VideoOwner(mid: 999, name: "未加载UP", face: nil)
        XCTAssertNil(
            DynamicFollowingSwipePolicy.adjacentTarget(
                from: .uploader(unknownOwner), entries: entries, horizontalDelta: -80))
        XCTAssertNil(
            DynamicFollowingSwipePolicy.adjacentTarget(
                from: .uploader(unknownOwner), entries: entries, horizontalDelta: 80))
        XCTAssertFalse(
            DynamicFollowingSwipePolicy.hasAnyAdjacentTarget(from: .uploader(unknownOwner), entries: entries))
        XCTAssertNil(DynamicFollowingSwipePolicy.currentTarget(isAllFeedSelected: false, selectedUP: nil))
        XCTAssertEqual(DynamicFollowingSwipePolicy.currentTarget(isAllFeedSelected: true, selectedUP: nil), .all)
        XCTAssertEqual(
            DynamicFollowingSwipePolicy.currentTarget(isAllFeedSelected: false, selectedUP: up2.owner),
            .uploader(up2.owner))
    }

    func testIPadLoggedOutEmptyListAndDirectionalCommitGuards() {
        let up1 = makeEntry(mid: 101, name: "UP甲")
        let up2 = makeEntry(mid: 202, name: "UP乙")
        let entries = [up1, up2]

        // iPad, logged-out, or empty entries are strictly disabled.
        XCTAssertFalse(DynamicFollowingSwipePolicy.isEnabled(isPhoneIdiom: false, isLoggedIn: true, entries: entries))
        XCTAssertFalse(DynamicFollowingSwipePolicy.isEnabled(isPhoneIdiom: true, isLoggedIn: false, entries: entries))
        XCTAssertFalse(DynamicFollowingSwipePolicy.isEnabled(isPhoneIdiom: true, isLoggedIn: true, entries: []))
        XCTAssertNil(
            DynamicFollowingSwipePolicy.beginTarget(
                from: .all, entries: entries, isPhoneIdiom: false, isLoggedIn: true,
                translation: CGPoint(x: -40, y: 0)))
        XCTAssertNil(
            DynamicFollowingSwipePolicy.commitTarget(
                from: .all, entries: entries, isPhoneIdiom: false, isLoggedIn: true,
                translation: CGPoint(x: -80, y: 0), velocity: .zero))

        // Vertical-dominant displacement or insufficient travel (< 60pt) never triggers switch.
        XCTAssertNil(
            DynamicFollowingSwipePolicy.beginTarget(
                from: .all, entries: entries, isPhoneIdiom: true, isLoggedIn: true,
                translation: CGPoint(x: -7, y: 13)))
        XCTAssertNil(
            DynamicFollowingSwipePolicy.commitTarget(
                from: .all, entries: entries, isPhoneIdiom: true, isLoggedIn: true,
                translation: CGPoint(x: -59, y: 0), velocity: CGPoint(x: -600, y: 0)))

        // Strong vertical lift-off, opposite flick, top overscroll, vertical drift, or active refresh cancel commit.
        XCTAssertNil(
            DynamicFollowingSwipePolicy.commitTarget(
                from: .all, entries: entries, isPhoneIdiom: true, isLoggedIn: true,
                translation: CGPoint(x: -72, y: 12), velocity: CGPoint(x: 0, y: 550)))
        XCTAssertNil(
            DynamicFollowingSwipePolicy.commitTarget(
                from: .all, entries: entries, isPhoneIdiom: true, isLoggedIn: true,
                translation: CGPoint(x: -80, y: 4), velocity: CGPoint(x: 200, y: 0)))
        XCTAssertNil(
            DynamicFollowingSwipePolicy.commitTarget(
                from: .all, entries: entries, isPhoneIdiom: true, isLoggedIn: true,
                translation: CGPoint(x: -80, y: 4), velocity: .zero,
                maxVerticalScrollDrift: 24, maxTopOverscroll: 0, isRefreshActive: false))
        XCTAssertNil(
            DynamicFollowingSwipePolicy.commitTarget(
                from: .all, entries: entries, isPhoneIdiom: true, isLoggedIn: true,
                translation: CGPoint(x: -80, y: 4), velocity: .zero,
                maxVerticalScrollDrift: 0, maxTopOverscroll: 10, isRefreshActive: false))
        XCTAssertNil(
            DynamicFollowingSwipePolicy.commitTarget(
                from: .all, entries: entries, isPhoneIdiom: true, isLoggedIn: true,
                translation: CGPoint(x: -80, y: 4), velocity: .zero,
                maxVerticalScrollDrift: 0, maxTopOverscroll: 0, isRefreshActive: true))

        // Clear horizontal swipe commits cleanly.
        XCTAssertEqual(
            DynamicFollowingSwipePolicy.commitTarget(
                from: .all, entries: entries, isPhoneIdiom: true, isLoggedIn: true,
                translation: CGPoint(x: -68, y: 10), velocity: CGPoint(x: -360, y: 120),
                maxVerticalScrollDrift: 6, maxTopOverscroll: 2, isRefreshActive: false),
            .uploader(up1.owner))
        XCTAssertEqual(
            DynamicFollowingSwipePolicy.commitTarget(
                from: .uploader(up2.owner), entries: entries, isPhoneIdiom: true, isLoggedIn: true,
                translation: CGPoint(x: 68, y: -10), velocity: CGPoint(x: 320, y: 40),
                maxVerticalScrollDrift: 4, maxTopOverscroll: 0, isRefreshActive: false),
            .uploader(up1.owner))
    }

    @MainActor func testCoordinatorConflictGuardsForEdgeBackAvatarBarCarouselAndControls() throws {
        let root = UIViewController()
        let navigation = UINavigationController(rootViewController: root)
        navigation.loadViewIfNeeded()
        root.loadViewIfNeeded()

        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        root.view.addSubview(scrollView)

        let up1 = makeEntry(mid: 101, name: "UP甲")
        let coordinator = DynamicFollowingHorizontalSwipeCoordinator(
            configuration: DynamicFollowingHorizontalSwipeConfiguration(
                isPhoneIdiom: true, isLoggedIn: true, currentTarget: .all,
                liveEntries: { [up1] }, onCommitTarget: { _ in }))
        coordinator.attach(to: scrollView)

        let pan = coordinator.panGestureRecognizer
        XCTAssertEqual(pan.maximumNumberOfTouches, 1)
        XCTAssertTrue(pan.cancelsTouchesInView)
        XCTAssertTrue(pan.isEnabled)

        // Never blocks native vertical scrollView.panGestureRecognizer via shouldBeRequiredToFailBy.
        XCTAssertFalse(
            coordinator.responds(
                to: #selector(UIGestureRecognizerDelegate.gestureRecognizer(_:shouldBeRequiredToFailBy:))))
        XCTAssertTrue(
            coordinator.gestureRecognizer(pan, shouldRecognizeSimultaneouslyWith: scrollView.panGestureRecognizer))
        XCTAssertFalse(
            coordinator.gestureRecognizer(pan, shouldRecognizeSimultaneouslyWith: UILongPressGestureRecognizer()))

        // System edge back & pushed navigation interactive pop always win.
        XCTAssertTrue(coordinator.gestureRecognizer(pan, shouldRequireFailureOf: UIScreenEdgePanGestureRecognizer()))
        let pushed = UIViewController()
        navigation.pushViewController(pushed, animated: false)
        pushed.loadViewIfNeeded()
        XCTAssertTrue(
            coordinator.gestureRecognizer(
                pan, shouldRequireFailureOf: try XCTUnwrap(navigation.interactivePopGestureRecognizer)))
        XCTAssertTrue(
            coordinator.gestureRecognizer(
                pan, shouldRequireFailureOf: try XCTUnwrap(navigation.interactiveContentPopGestureRecognizer)))

        // Avatar horizontal bar (even short / non-overflowing) is excluded.
        let avatarBarContainer = UIView(frame: CGRect(x: 0, y: 0, width: 393, height: 90))
        avatarBarContainer.accessibilityIdentifier = DynamicFollowingHorizontalSwipeCoordinator.horizontalAvatarBarAccessibilityID
        let avatarButton = UIButton(type: .custom)
        avatarBarContainer.addSubview(avatarButton)
        scrollView.addSubview(avatarBarContainer)
        XCTAssertTrue(
            DynamicFollowingHorizontalSwipeCoordinator.shouldIgnoreTouch(on: avatarButton, within: scrollView))

        // Post image carousel / paging scroll view is excluded and wins failure arbitration.
        let carousel = UIScrollView(frame: CGRect(x: 0, y: 120, width: 360, height: 220))
        carousel.isPagingEnabled = true
        let photoView = UIImageView()
        carousel.addSubview(photoView)
        scrollView.addSubview(carousel)
        XCTAssertTrue(
            DynamicFollowingHorizontalSwipeCoordinator.shouldIgnoreTouch(on: photoView, within: scrollView))
        XCTAssertTrue(
            coordinator.gestureRecognizer(pan, shouldRequireFailureOf: carousel.panGestureRecognizer))

        // Horizontal inner scroll view (even non-paging) is excluded; regular card UIButton stays swipeable.
        let horizontalStrip = UIScrollView(frame: CGRect(x: 0, y: 360, width: 360, height: 80))
        horizontalStrip.contentSize = CGSize(width: 720, height: 80)
        scrollView.addSubview(horizontalStrip)
        XCTAssertTrue(
            DynamicFollowingHorizontalSwipeCoordinator.shouldIgnoreTouch(on: horizontalStrip, within: scrollView))
        XCTAssertTrue(
            coordinator.gestureRecognizer(pan, shouldRequireFailureOf: horizontalStrip.panGestureRecognizer))

        let slider = UISlider()
        scrollView.addSubview(slider)
        XCTAssertTrue(DynamicFollowingHorizontalSwipeCoordinator.shouldIgnoreTouch(on: slider, within: scrollView))

        let toggle = UISwitch()
        scrollView.addSubview(toggle)
        XCTAssertTrue(DynamicFollowingHorizontalSwipeCoordinator.shouldIgnoreTouch(on: toggle, within: scrollView))

        let cardButton = UIButton(type: .custom)
        scrollView.addSubview(cardButton)
        XCTAssertFalse(
            DynamicFollowingHorizontalSwipeCoordinator.shouldIgnoreTouch(on: cardButton, within: scrollView))

        coordinator.detach()
        XCTAssertNil(coordinator.attachedScrollView)
    }
}
