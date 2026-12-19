import CoreGraphics
import Foundation
import UIKit
import XCTest

@testable import bili

final class HomeFeedSwipeNavigationTests: XCTestCase {
    func testAstraP1CounterexamplesNeverHijackPullRefreshOrVerticalFlick() {
        let all = HomePageOption.defaultOrder

        // P1 #1: Initial vertical-dominant real displacement (dx=-7, dy=13; even with noisy vx=-180, vy=15)
        // must never begin horizontal recognition (begin gate uses real translation only, no velocity override).
        XCTAssertNil(
            HomeFeedSwipeSwitchPolicy.beginTargetMode(
                from: .feed(.recommend), visibleOptions: all, idiom: .phone,
                translation: CGPoint(x: -7, y: 13)))
        XCTAssertNil(
            HomeFeedSwipeSwitchPolicy.beginTargetMode(
                from: .feed(.recommend), visibleOptions: all, idiom: .phone,
                translation: .zero))

        // P1 #2: Horizontal displacement with strong vertical lift-off velocity (dx=-70, dy=15, vx=0, vy=550)
        // must cancel instead of committing a page switch.
        XCTAssertNil(
            HomeFeedSwipeSwitchPolicy.commitTargetMode(
                from: .feed(.recommend), visibleOptions: all, idiom: .phone,
                translation: CGPoint(x: -70, y: 15), velocity: CGPoint(x: 0, y: 550)))
        XCTAssertNil(
            HomeFeedSwipeSwitchPolicy.commitTargetMode(
                from: .feed(.popular), visibleOptions: all, idiom: .phone,
                translation: CGPoint(x: 70, y: 15), velocity: CGPoint(x: 120, y: 240)))

        // Fast horizontal swipe whose horizontal speed still dominates moderate vertical noise commits cleanly.
        XCTAssertEqual(
            HomeFeedSwipeSwitchPolicy.commitTargetMode(
                from: .feed(.recommend), visibleOptions: all, idiom: .phone,
                translation: CGPoint(x: -70, y: 15), velocity: CGPoint(x: -420, y: 190)),
            .popular)
    }

    func testRecommendPopularDirectionsNonWrappingSettingsRootAndFixed60ptThreshold() {
        let all = HomePageOption.defaultOrder

        // Recommend <-> Popular semantic directions; no wrap-around; Live excluded.
        XCTAssertEqual(
            HomeFeedSwipeSwitchPolicy.beginTargetMode(
                from: .feed(.recommend), visibleOptions: all, idiom: .phone,
                translation: CGPoint(x: -16, y: 4)),
            .popular)
        XCTAssertNil(
            HomeFeedSwipeSwitchPolicy.beginTargetMode(
                from: .feed(.recommend), visibleOptions: all, idiom: .phone,
                translation: CGPoint(x: 16, y: 4)))
        XCTAssertEqual(
            HomeFeedSwipeSwitchPolicy.beginTargetMode(
                from: .feed(.popular), visibleOptions: all, idiom: .phone,
                translation: CGPoint(x: 16, y: -4)),
            .recommend)
        XCTAssertNil(
            HomeFeedSwipeSwitchPolicy.beginTargetMode(
                from: .feed(.popular), visibleOptions: all, idiom: .phone,
                translation: CGPoint(x: -16, y: 4)))
        XCTAssertNil(
            HomeFeedSwipeSwitchPolicy.beginTargetMode(
                from: .live, visibleOptions: all, idiom: .phone,
                translation: CGPoint(x: -80, y: 0)))
        XCTAssertNil(
            HomeFeedSwipeSwitchPolicy.commitTargetMode(
                from: .live, visibleOptions: all, idiom: .phone,
                translation: CGPoint(x: 80, y: 0), velocity: .zero))

        // Fixed 60pt distance threshold + 1.5 axis ratio; no short fast-flick shortcut.
        XCTAssertNil(
            HomeFeedSwipeSwitchPolicy.commitTargetMode(
                from: .feed(.recommend), visibleOptions: all, idiom: .phone,
                translation: CGPoint(x: -59, y: 0), velocity: CGPoint(x: -600, y: 0)))
        XCTAssertEqual(
            HomeFeedSwipeSwitchPolicy.commitTargetMode(
                from: .feed(.recommend), visibleOptions: all, idiom: .phone,
                translation: CGPoint(x: -60, y: 10), velocity: CGPoint(x: -20, y: 0)),
            .popular)
        XCTAssertEqual(
            HomeFeedSwipeSwitchPolicy.commitTargetMode(
                from: .feed(.popular), visibleOptions: [.popular, .recommend], idiom: .phone,
                translation: CGPoint(x: 64, y: -12), velocity: .zero),
            .recommend)
        XCTAssertNil(
            HomeFeedSwipeSwitchPolicy.commitTargetMode(
                from: .feed(.recommend), visibleOptions: all, idiom: .phone,
                translation: CGPoint(x: -75, y: 50), velocity: .zero))
        XCTAssertNil(
            HomeFeedSwipeSwitchPolicy.commitTargetMode(
                from: .feed(.recommend), visibleOptions: all, idiom: .phone,
                translation: CGPoint(x: -80, y: 4), velocity: CGPoint(x: 200, y: 0)))

        // 24pt leading/trailing system edge exclusion.
        XCTAssertFalse(HomeFeedSwipeSwitchPolicy.allowsTouchStart(atX: 23.9, containerWidth: 393))
        XCTAssertTrue(HomeFeedSwipeSwitchPolicy.allowsTouchStart(atX: 24, containerWidth: 393))
        XCTAssertTrue(HomeFeedSwipeSwitchPolicy.allowsTouchStart(atX: 369, containerWidth: 393))
        XCTAssertFalse(HomeFeedSwipeSwitchPolicy.allowsTouchStart(atX: 369.1, containerWidth: 393))
    }

    func testPhoneAndPadRequireBothFeedsAtHomeRoot() {
        let all = HomePageOption.defaultOrder
        for idiom in [UIUserInterfaceIdiom.phone, .pad] {
            XCTAssertTrue(HomeFeedSwipeSwitchPolicy.isEnabled(idiom: idiom, visibleOptions: all))
            XCTAssertFalse(HomeFeedSwipeSwitchPolicy.isEnabled(idiom: idiom, visibleOptions: [.recommend, .live]))
            XCTAssertFalse(HomeFeedSwipeSwitchPolicy.isEnabled(idiom: idiom, visibleOptions: [.popular, .live]))
            XCTAssertFalse(
                HomeFeedSwipeSwitchPolicy.isEnabled(idiom: idiom, visibleOptions: all, isShowingLiveFeed: true))
            XCTAssertFalse(
                HomeFeedSwipeSwitchPolicy.isEnabled(idiom: idiom, visibleOptions: all, isDetailPathEmpty: false))
        }
        XCTAssertFalse(HomeFeedSwipeSwitchPolicy.isEnabled(idiom: .unspecified, visibleOptions: all))
    }

    func testPadSwipesBothWaysWithTheSameThresholdInANarrowFeed() {
        let options: [HomePageOption] = [.recommend, .popular]
        for mode in HomeFeedMode.allCases {
            let target: HomeFeedMode = mode == .recommend ? .popular : .recommend
            let direction: CGFloat = mode == .recommend ? -1 : 1
            XCTAssertEqual(
                HomeFeedSwipeSwitchPolicy.beginTargetMode(
                    from: .feed(mode), visibleOptions: options, idiom: .pad,
                    translation: CGPoint(x: direction * 16, y: 2)), target)
            XCTAssertNil(
                HomeFeedSwipeSwitchPolicy.commitTargetMode(
                    from: .feed(mode), visibleOptions: options, idiom: .pad,
                    translation: CGPoint(x: direction * 59, y: 2), velocity: .zero))
            XCTAssertEqual(
                HomeFeedSwipeSwitchPolicy.commitTargetMode(
                    from: .feed(mode), visibleOptions: options, idiom: .pad,
                    translation: CGPoint(x: direction * 60, y: 2), velocity: .zero), target)
        }
        XCTAssertFalse(HomeFeedSwipeSwitchPolicy.allowsTouchStart(atX: 23, containerWidth: 320))
        XCTAssertTrue(HomeFeedSwipeSwitchPolicy.allowsTouchStart(atX: 296, containerWidth: 320))
        XCTAssertFalse(HomeFeedSwipeSwitchPolicy.allowsTouchStart(atX: 297, containerWidth: 320))
    }

    func testVerticalScrollDriftTopRubberbandAndRefreshStateRejectSwitch() {
        let all = HomePageOption.defaultOrder

        // Top rubberband calculation.
        XCTAssertEqual(HomeFeedSwipeSwitchPolicy.topOverscroll(contentOffsetY: -98, adjustedTopInset: 98), 0)
        XCTAssertEqual(HomeFeedSwipeSwitchPolicy.topOverscroll(contentOffsetY: 200, adjustedTopInset: 98), 0)
        XCTAssertEqual(HomeFeedSwipeSwitchPolicy.topOverscroll(contentOffsetY: -110, adjustedTopInset: 98), 12)

        // Small thumb arc at top (overscroll <= 8pt, vertical drift <= 20pt) still commits.
        XCTAssertEqual(
            HomeFeedSwipeSwitchPolicy.commitTargetMode(
                from: .feed(.recommend), visibleOptions: all, idiom: .phone,
                translation: CGPoint(x: -72, y: 10), velocity: CGPoint(x: -180, y: 20),
                maxVerticalScrollDrift: 8, maxTopOverscroll: 5, isRefreshActive: false),
            .popular)

        // Top rubberband pull-to-refresh (> 8pt) rejects both begin and commit.
        XCTAssertNil(
            HomeFeedSwipeSwitchPolicy.beginTargetMode(
                from: .feed(.recommend), visibleOptions: all, idiom: .phone,
                translation: CGPoint(x: -18, y: 4), topOverscroll: 9, isRefreshActive: false))
        XCTAssertNil(
            HomeFeedSwipeSwitchPolicy.commitTargetMode(
                from: .feed(.recommend), visibleOptions: all, idiom: .phone,
                translation: CGPoint(x: -72, y: 10), velocity: .zero,
                maxVerticalScrollDrift: 9, maxTopOverscroll: 9, isRefreshActive: false))

        // Real vertical scroll drift (> 20pt) rejects commit even if net horizontal distance >= 60pt.
        XCTAssertNil(
            HomeFeedSwipeSwitchPolicy.commitTargetMode(
                from: .feed(.recommend), visibleOptions: all, idiom: .phone,
                translation: CGPoint(x: -72, y: 10), velocity: .zero,
                maxVerticalScrollDrift: 24, maxTopOverscroll: 0, isRefreshActive: false))

        // Active pull-to-refresh rejects both begin and commit.
        XCTAssertNil(
            HomeFeedSwipeSwitchPolicy.beginTargetMode(
                from: .feed(.recommend), visibleOptions: all, idiom: .phone,
                translation: CGPoint(x: -18, y: 0), topOverscroll: 0, isRefreshActive: true))
        XCTAssertNil(
            HomeFeedSwipeSwitchPolicy.commitTargetMode(
                from: .feed(.recommend), visibleOptions: all, idiom: .phone,
                translation: CGPoint(x: -72, y: 0), velocity: .zero,
                maxVerticalScrollDrift: 0, maxTopOverscroll: 0, isRefreshActive: true))
    }

    @MainActor func testCoordinatorSimultaneousOnlyNoRequireFailureAndCardEdgeGuards() throws {
        let root = UIViewController()
        let navigation = UINavigationController(rootViewController: root)
        navigation.loadViewIfNeeded()
        root.loadViewIfNeeded()

        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        root.view.addSubview(scrollView)

        let coordinator = HomeFeedHorizontalSwipeCoordinator(
            configuration: HomeFeedHorizontalSwipeConfiguration(
                currentMode: .recommend, visibleOptions: HomePageOption.defaultOrder,
                idiom: .phone, isDetailPathEmpty: true, onCommitMode: { _ in }))
        coordinator.attach(to: scrollView)

        let pan = coordinator.panGestureRecognizer
        XCTAssertEqual(pan.maximumNumberOfTouches, 1)
        XCTAssertTrue(pan.cancelsTouchesInView)
        XCTAssertTrue(pan.isEnabled)

        // Must NOT force native scrollView.panGestureRecognizer to wait via shouldBeRequiredToFailBy.
        XCTAssertFalse(
            coordinator.responds(
                to: #selector(UIGestureRecognizerDelegate.gestureRecognizer(_:shouldBeRequiredToFailBy:))))

        // Runs simultaneously ONLY with the exact enclosing scrollView.panGestureRecognizer.
        XCTAssertTrue(
            coordinator.gestureRecognizer(pan, shouldRecognizeSimultaneouslyWith: scrollView.panGestureRecognizer))
        XCTAssertFalse(
            coordinator.gestureRecognizer(pan, shouldRecognizeSimultaneouslyWith: UIScrollView().panGestureRecognizer))
        XCTAssertFalse(
            coordinator.gestureRecognizer(pan, shouldRecognizeSimultaneouslyWith: UILongPressGestureRecognizer()))

        // Edge gestures always win; interactive content pop wins only when navigation stack is pushed.
        XCTAssertTrue(coordinator.gestureRecognizer(pan, shouldRequireFailureOf: UIScreenEdgePanGestureRecognizer()))
        let contentPop = try XCTUnwrap(navigation.interactiveContentPopGestureRecognizer)
        XCTAssertFalse(coordinator.gestureRecognizer(pan, shouldRequireFailureOf: contentPop))

        let pushed = UIViewController()
        navigation.pushViewController(pushed, animated: false)
        pushed.loadViewIfNeeded()
        XCTAssertTrue(
            coordinator.gestureRecognizer(
                pan, shouldRequireFailureOf: try XCTUnwrap(navigation.interactivePopGestureRecognizer)))
        XCTAssertTrue(coordinator.gestureRecognizer(pan, shouldRequireFailureOf: contentPop))

        // Video card UIButton stays swipeable; sliders and horizontal inner scroll views are excluded.
        let cardButton = UIButton(type: .custom)
        scrollView.addSubview(cardButton)
        XCTAssertFalse(HomeFeedHorizontalSwipeCoordinator.shouldIgnoreTouch(on: cardButton, within: scrollView))

        let slider = UISlider()
        scrollView.addSubview(slider)
        XCTAssertTrue(HomeFeedHorizontalSwipeCoordinator.shouldIgnoreTouch(on: slider, within: scrollView))

        let carousel = UIScrollView(frame: CGRect(x: 0, y: 0, width: 160, height: 100))
        carousel.contentSize = CGSize(width: 400, height: 100)
        scrollView.addSubview(carousel)
        carousel.addSubview(cardButton)
        XCTAssertTrue(HomeFeedHorizontalSwipeCoordinator.shouldIgnoreTouch(on: cardButton, within: scrollView))

        coordinator.detach()
        XCTAssertNil(coordinator.attachedScrollView)
        XCTAssertFalse(scrollView.gestureRecognizers?.contains(where: { $0 === pan }) ?? false)
    }

    @MainActor func testModeSwitcherInFlightSetsSynchronouslyAndOnlyActiveTokenClears() async {
        let switcher = HomeFeedModeSwitcher()
        XCTAssertFalse(switcher.isSwitchInFlight)

        var firstResume: CheckedContinuation<Void, Never>?
        var secondResume: CheckedContinuation<Void, Never>?

        switcher.startSwitchTask {
            await withCheckedContinuation { firstResume = $0 }
        }
        // Synchronously true before the Task body even starts.
        XCTAssertTrue(switcher.isSwitchInFlight)

        // Superseding switch cancels Task 1; when Task 1 exits, it must NOT clear Task 2's in-flight state.
        switcher.startSwitchTask {
            await withCheckedContinuation { secondResume = $0 }
        }
        XCTAssertTrue(switcher.isSwitchInFlight)

        while firstResume == nil || secondResume == nil {
            await Task.yield()
        }
        firstResume?.resume()
        await Task.yield()
        XCTAssertTrue(switcher.isSwitchInFlight, "Superseded task exit must not clear newer active switch")

        secondResume?.resume()
        while switcher.isSwitchInFlight {
            await Task.yield()
        }
        XCTAssertFalse(switcher.isSwitchInFlight)

        // Explicit cancel resets immediately and stale task exit does not affect a later switch.
        var thirdResume: CheckedContinuation<Void, Never>?
        switcher.startSwitchTask {
            await withCheckedContinuation { thirdResume = $0 }
        }
        XCTAssertTrue(switcher.isSwitchInFlight)
        while thirdResume == nil {
            await Task.yield()
        }
        switcher.cancelActiveSwitch()
        XCTAssertFalse(switcher.isSwitchInFlight)
        thirdResume?.resume()
        await Task.yield()
        XCTAssertFalse(switcher.isSwitchInFlight)
    }

    @MainActor func testLiveBusySwiftUIRefreshRapidReverseSwitchInertiaAndMidGestureRootOrSettingsGuards() {
        let scrollView = StubDeceleratingScrollView(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        XCTAssertNil(scrollView.refreshControl, "Covers SwiftUI RefreshAction with no native UIRefreshControl")

        let stubPan = StubPanGestureRecognizer()
        var isSwiftUIRefreshing = false
        var isSwitchInFlight = false
        var liveMode: HomeFeedMode = .recommend
        var isAtHomeRoot = true
        var committedModes: [HomeFeedMode] = []

        func makeConfig(
            visibleOptions: [HomePageOption] = HomePageOption.defaultOrder
        ) -> HomeFeedHorizontalSwipeConfiguration {
            HomeFeedHorizontalSwipeConfiguration(
                currentMode: liveMode,
                visibleOptions: visibleOptions,
                idiom: .pad,
                isDetailPathEmpty: true,
                isBusy: { isSwitchInFlight || isSwiftUIRefreshing },
                liveMode: { liveMode },
                isAtHomeRoot: { isAtHomeRoot },
                onCommitMode: { mode in
                    committedModes.append(mode)
                    // Simulate HomeFeedModeSwitcher synchronously setting isSwitchInFlight on commit.
                    isSwitchInFlight = true
                })
        }

        let coordinator = HomeFeedHorizontalSwipeCoordinator(
            configuration: makeConfig(), panGestureRecognizer: stubPan)
        coordinator.attach(to: scrollView)

        // 1. SwiftUI RefreshAction (isUserRefreshing / isRefreshing) blocks begin even without UIRefreshControl.
        isSwiftUIRefreshing = true
        stubPan.stubTranslation = CGPoint(x: -24, y: 0)
        XCTAssertFalse(coordinator.gestureRecognizerShouldBegin(stubPan))
        isSwiftUIRefreshing = false

        // 2. Scroll inertia (isDecelerating) is dropped cleanly at begin without any failure dependency.
        scrollView.stubDecelerating = true
        XCTAssertFalse(coordinator.gestureRecognizerShouldBegin(stubPan))
        scrollView.stubDecelerating = false

        // 3. First valid horizontal swipe commits once and immediately marks switch in flight;
        // rapid reverse swipe while in flight is rejected at begin.
        stubPan.stubTranslation = CGPoint(x: -20, y: 2)
        XCTAssertTrue(coordinator.gestureRecognizerShouldBegin(stubPan))
        stubPan.stubTranslation = CGPoint(x: -76, y: 6)
        stubPan.stubVelocity = CGPoint(x: -240, y: 0)
        stubPan.fire(state: .ended)
        XCTAssertEqual(committedModes, [.popular])
        XCTAssertTrue(isSwitchInFlight)

        liveMode = .popular
        stubPan.stubTranslation = CGPoint(x: 24, y: 0)
        XCTAssertFalse(coordinator.gestureRecognizerShouldBegin(stubPan), "Rapid reverse swipe blocked while switch in flight")

        // 4. Once switch settles, mid-gesture root loss (tab/nav push) blocks commit before selectPage.
        isSwitchInFlight = false
        let probe = HomeFeedHorizontalSwipeBridge.ProbeView()
        scrollView.addSubview(probe)
        coordinator.update(configuration: makeConfig(), probeView: probe)
        stubPan.stubTranslation = CGPoint(x: 20, y: 0)
        XCTAssertTrue(coordinator.gestureRecognizerShouldBegin(stubPan))
        isAtHomeRoot = false
        stubPan.stubTranslation = CGPoint(x: 80, y: 0)
        stubPan.fire(state: .ended)
        XCTAssertEqual(committedModes, [.popular], "Lost home root mid-gesture must not commit")

        // 5. Mid-gesture settings change disabling recommend aborts commit.
        isAtHomeRoot = true
        stubPan.stubTranslation = CGPoint(x: 20, y: 0)
        XCTAssertTrue(coordinator.gestureRecognizerShouldBegin(stubPan))
        coordinator.update(
            configuration: makeConfig(visibleOptions: [.popular, .live]), probeView: probe)
        stubPan.stubTranslation = CGPoint(x: 80, y: 0)
        stubPan.fire(state: .ended)
        XCTAssertEqual(committedModes, [.popular], "Settings disabling target mid-gesture must not commit")
    }
}

@MainActor private final class StubDeceleratingScrollView: UIScrollView {
    var stubDecelerating = false
    override var isDecelerating: Bool { stubDecelerating }
}

@MainActor private final class StubPanGestureRecognizer: UIPanGestureRecognizer {
    var stubTranslation: CGPoint = .zero
    var stubVelocity: CGPoint = .zero
    private var stubState: UIGestureRecognizer.State = .possible
    private weak var recordedTarget: NSObject?
    private var recordedAction: Selector?

    override var state: UIGestureRecognizer.State {
        get { stubState }
        set { stubState = newValue }
    }

    override func addTarget(_ target: Any, action: Selector) {
        recordedTarget = target as? NSObject
        recordedAction = action
        super.addTarget(target, action: action)
    }

    override func translation(in view: UIView?) -> CGPoint { stubTranslation }
    override func velocity(in view: UIView?) -> CGPoint { stubVelocity }

    func fire(state nextState: UIGestureRecognizer.State) {
        stubState = nextState
        if let target = recordedTarget, let action = recordedAction {
            _ = target.perform(action, with: self)
        }
    }
}
