import CoreGraphics
import Foundation
import SwiftUI
import UIKit

nonisolated enum DynamicFollowingSwipeTarget: Equatable, Sendable {
    case all
    case uploader(VideoOwner)
}

/// Lightweight directional and eligibility gating for iPhone Dynamic feed horizontal swipe switching
/// across 「全部动态」 and currently loaded followed uploaders in visible avatar order.
/// Reuses `HomeFeedSwipeSwitchPolicy` thresholds, edge exclusion, and scroll-conflict guards.
nonisolated enum DynamicFollowingSwipePolicy {
    static func currentTarget(
        isAllFeedSelected: Bool,
        selectedUP: VideoOwner?
    ) -> DynamicFollowingSwipeTarget? {
        if let selectedUP, selectedUP.mid > 0 {
            return .uploader(selectedUP)
        }
        return isAllFeedSelected ? .all : nil
    }

    static func isEnabled(
        isPhoneIdiom: Bool,
        isLoggedIn: Bool,
        entries: [DynamicFollowingEntry],
        hasCommitHandlers: Bool = true
    ) -> Bool {
        isPhoneIdiom && isLoggedIn && hasCommitHandlers && entries.contains(where: { $0.mid > 0 })
    }

    static func adjacentTarget(
        from currentTarget: DynamicFollowingSwipeTarget?,
        entries: [DynamicFollowingEntry],
        horizontalDelta: CGFloat
    ) -> DynamicFollowingSwipeTarget? {
        guard let currentTarget, horizontalDelta.isFinite, horizontalDelta != 0 else { return nil }
        let validEntries = entries.filter { $0.mid > 0 }
        guard !validEntries.isEmpty else { return nil }

        // Sequence: index 0 = .all (「全部动态」), index 1...N = validEntries in visible order.
        let currentIndex: Int
        switch currentTarget {
        case .all:
            currentIndex = 0
        case .uploader(let owner):
            guard let entryIndex = validEntries.firstIndex(where: { $0.mid == owner.mid }) else {
                return nil
            }
            currentIndex = entryIndex + 1
        }

        // Swipe left (dx < 0) advances to the next item on the right; swipe right (dx > 0) returns left.
        // Non-wrapping at both ends.
        let nextIndex = horizontalDelta < 0 ? currentIndex + 1 : currentIndex - 1
        guard nextIndex >= 0, nextIndex <= validEntries.count else { return nil }
        return nextIndex == 0 ? .all : .uploader(validEntries[nextIndex - 1].owner)
    }

    static func hasAnyAdjacentTarget(
        from currentTarget: DynamicFollowingSwipeTarget?,
        entries: [DynamicFollowingEntry]
    ) -> Bool {
        adjacentTarget(from: currentTarget, entries: entries, horizontalDelta: -1) != nil
            || adjacentTarget(from: currentTarget, entries: entries, horizontalDelta: 1) != nil
    }

    /// Begin gate uses real window-coordinate translation only (reusing Home swipe bias & overscroll limits).
    static func beginTarget(
        from currentTarget: DynamicFollowingSwipeTarget?,
        entries: [DynamicFollowingEntry],
        isPhoneIdiom: Bool,
        isLoggedIn: Bool,
        translation: CGPoint,
        topOverscroll: CGFloat = 0,
        isRefreshActive: Bool = false
    ) -> DynamicFollowingSwipeTarget? {
        guard isEnabled(isPhoneIdiom: isPhoneIdiom, isLoggedIn: isLoggedIn, entries: entries),
            !isRefreshActive,
            topOverscroll.isFinite, topOverscroll <= HomeFeedSwipeSwitchPolicy.maxAllowedTopOverscroll,
            translation.x.isFinite, translation.y.isFinite,
            abs(translation.x) > abs(translation.y) * HomeFeedSwipeSwitchPolicy.horizontalAxisBias
        else { return nil }
        return adjacentTarget(from: currentTarget, entries: entries, horizontalDelta: translation.x)
    }

    /// Release gate mirrors `HomeFeedSwipeSwitchPolicy.commitTargetMode` (60pt travel, 1.5 axis bias,
    /// vertical scroll drift & overscroll caps, and vertical / opposite lift-off velocity cancellation).
    static func commitTarget(
        from currentTarget: DynamicFollowingSwipeTarget?,
        entries: [DynamicFollowingEntry],
        isPhoneIdiom: Bool,
        isLoggedIn: Bool,
        translation: CGPoint,
        velocity: CGPoint,
        maxVerticalScrollDrift: CGFloat = 0,
        maxTopOverscroll: CGFloat = 0,
        isRefreshActive: Bool = false
    ) -> DynamicFollowingSwipeTarget? {
        guard isEnabled(isPhoneIdiom: isPhoneIdiom, isLoggedIn: isLoggedIn, entries: entries),
            !isRefreshActive,
            maxVerticalScrollDrift.isFinite,
            maxVerticalScrollDrift <= HomeFeedSwipeSwitchPolicy.maxAllowedVerticalScrollDrift,
            maxTopOverscroll.isFinite,
            maxTopOverscroll <= HomeFeedSwipeSwitchPolicy.maxAllowedTopOverscroll,
            translation.x.isFinite, translation.y.isFinite,
            velocity.x.isFinite, velocity.y.isFinite,
            abs(translation.x) >= HomeFeedSwipeSwitchPolicy.commitDistanceThreshold,
            abs(translation.x) > abs(translation.y) * HomeFeedSwipeSwitchPolicy.horizontalAxisBias,
            let target = adjacentTarget(from: currentTarget, entries: entries, horizontalDelta: translation.x)
        else { return nil }

        if abs(velocity.y) >= HomeFeedSwipeSwitchPolicy.verticalCancelVelocityThreshold,
            abs(velocity.x) <= abs(velocity.y) * HomeFeedSwipeSwitchPolicy.horizontalAxisBias
        {
            return nil
        }

        let directionSign: CGFloat = translation.x < 0 ? -1 : 1
        if velocity.x * directionSign <= -HomeFeedSwipeSwitchPolicy.oppositeCancelVelocityThreshold {
            return nil
        }

        return target
    }
}

@MainActor struct DynamicFollowingHorizontalSwipeConfiguration {
    let isPhoneIdiom: Bool
    let isLoggedIn: Bool
    let currentTarget: DynamicFollowingSwipeTarget?
    let liveEntries: () -> [DynamicFollowingEntry]
    var isBusy: () -> Bool = { false }
    let onCommitTarget: (DynamicFollowingSwipeTarget) -> Void

    var isEnabled: Bool { isPhoneIdiom && isLoggedIn && currentTarget != nil }

    static func makeIfSupported(
        viewModel: DynamicViewModel,
        followingListStore: DynamicFollowingListStore?,
        isLoggedIn: Bool,
        isAllFeedSelected: Bool,
        selectedUP: VideoOwner?,
        onFilterByUP: ((VideoOwner) -> Void)?,
        onClearSelectedUP: (() -> Void)?,
        allowsIPadAuthorSwipe: Bool = false
    ) -> Self? {
        // The existing directional/overscroll gates remain shared with iPhone.
        // Only the adaptive narrow iPad page opts in.
        let idiom = UIDevice.current.userInterfaceIdiom
        guard idiom == .phone || (idiom == .pad && allowsIPadAuthorSwipe),
            isLoggedIn,
            let followingListStore,
            let onFilterByUP,
            let onClearSelectedUP
        else { return nil }
        return Self(
            isPhoneIdiom: true,
            isLoggedIn: isLoggedIn,
            currentTarget: DynamicFollowingSwipePolicy.currentTarget(
                isAllFeedSelected: isAllFeedSelected, selectedUP: selectedUP),
            liveEntries: { [weak followingListStore] in followingListStore?.entries ?? [] },
            isBusy: { [weak viewModel] in viewModel?.isRefreshing ?? false },
            onCommitTarget: { [weak followingListStore] target in
                Haptics.light()
                switch target {
                case .all:
                    onClearSelectedUP()
                case .uploader(let owner):
                    followingListStore?.loadMoreIfNeeded(currentMID: owner.mid)
                    onFilterByUP(owner)
                }
            })
    }
}

@MainActor final class DynamicFollowingHorizontalSwipeCoordinator: NSObject, UIGestureRecognizerDelegate {
    static let horizontalAvatarBarAccessibilityID = "dynamic.following.horizontalBar"

    let panGestureRecognizer: UIPanGestureRecognizer
    private(set) weak var attachedScrollView: UIScrollView?
    private var configuration: DynamicFollowingHorizontalSwipeConfiguration
    private var activeStartTarget: DynamicFollowingSwipeTarget?
    private var tracking = FeedHorizontalSwipeTrackingState()

    init(
        configuration: DynamicFollowingHorizontalSwipeConfiguration,
        panGestureRecognizer: UIPanGestureRecognizer = UIPanGestureRecognizer()
    ) {
        self.configuration = configuration
        self.panGestureRecognizer = panGestureRecognizer
        super.init()
        FeedHorizontalSwipeCoordinatorSupport.configure(
            pan: panGestureRecognizer, target: self, action: #selector(handlePan(_:)),
            delegate: self, isEnabled: configuration.isEnabled)
    }

    func update(configuration: DynamicFollowingHorizontalSwipeConfiguration, probeView: UIView) {
        let previous = self.configuration
        self.configuration = configuration
        attachIfNeeded(from: probeView)
        if !configuration.isEnabled || configuration.currentTarget != previous.currentTarget
            || configuration.isLoggedIn != previous.isLoggedIn
        {
            cancelActiveGesture()
        }
        panGestureRecognizer.isEnabled = configuration.isEnabled
    }

    func attachIfNeeded(from probeView: UIView) {
        guard let scrollView = probeView.enclosingScrollViewForGestureBridge else { return }
        attach(to: scrollView)
    }

    func attach(to scrollView: UIScrollView) {
        FeedHorizontalSwipeCoordinatorSupport.attach(
            pan: panGestureRecognizer, to: scrollView, attachedScrollView: &attachedScrollView,
            isEnabled: configuration.isEnabled, onBeforeDetach: cancelActiveGesture)
    }

    func detach() {
        cancelActiveGesture()
        FeedHorizontalSwipeCoordinatorSupport.detach(pan: panGestureRecognizer, attachedScrollView: &attachedScrollView)
    }

    func cancelActiveGesture() {
        activeStartTarget = nil
        tracking.reset()
        FeedHorizontalSwipeCoordinatorSupport.cancel(pan: panGestureRecognizer)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer === panGestureRecognizer, configuration.isEnabled, let scrollView = attachedScrollView,
            !scrollView.isDecelerating, !isLiveBusy(for: scrollView),
            let currentTarget = configuration.currentTarget
        else { return false }
        let entries = configuration.liveEntries()
        guard DynamicFollowingSwipePolicy.hasAnyAdjacentTarget(from: currentTarget, entries: entries) else {
            return false
        }
        let host = FeedHorizontalSwipeCoordinatorSupport.coordinateView(for: scrollView)
        let localX = touch.location(in: host).x - host.bounds.minX
        guard HomeFeedSwipeSwitchPolicy.allowsTouchStart(atX: localX, containerWidth: host.bounds.width) else {
            return false
        }
        return !Self.shouldIgnoreTouch(on: touch.view, within: scrollView)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === panGestureRecognizer, configuration.isEnabled, let scrollView = attachedScrollView,
            !scrollView.isDecelerating,
            let currentTarget = configuration.currentTarget
        else { return false }
        let entries = configuration.liveEntries()
        let coordinateView = FeedHorizontalSwipeCoordinatorSupport.coordinateView(for: scrollView)
        let translation = panGestureRecognizer.translation(in: coordinateView)
        let overscroll = HomeFeedSwipeSwitchPolicy.topOverscroll(
            contentOffsetY: scrollView.contentOffset.y, adjustedTopInset: scrollView.adjustedContentInset.top)
        let isRefreshActive = isLiveBusy(for: scrollView)
        guard
            DynamicFollowingSwipePolicy.beginTarget(
                from: currentTarget,
                entries: entries,
                isPhoneIdiom: configuration.isPhoneIdiom,
                isLoggedIn: configuration.isLoggedIn,
                translation: translation,
                topOverscroll: overscroll,
                isRefreshActive: isRefreshActive) != nil
        else { return false }

        activeStartTarget = currentTarget
        tracking.begin(contentOffsetY: scrollView.contentOffset.y, overscroll: overscroll, isRefreshActive: isRefreshActive)
        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard gestureRecognizer === panGestureRecognizer, let scrollView = attachedScrollView else { return false }
        return otherGestureRecognizer === scrollView.panGestureRecognizer
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard gestureRecognizer === panGestureRecognizer else { return false }
        if let otherScrollView = otherGestureRecognizer.view as? UIScrollView,
            otherScrollView !== attachedScrollView,
            otherGestureRecognizer === otherScrollView.panGestureRecognizer,
            Self.isHorizontalOrPagingScrollView(otherScrollView)
        {
            return true
        }
        return FeedHorizontalSwipeCoordinatorSupport.requiresFailure(
            of: otherGestureRecognizer, attachedScrollView: attachedScrollView)
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began, .changed:
            guard configuration.isEnabled, activeStartTarget != nil,
                activeStartTarget == configuration.currentTarget,
                let scrollView = attachedScrollView
            else {
                cancelActiveGesture()
                return
            }
            tracking.recordSample(for: scrollView, isBusy: isLiveBusy(for: scrollView))
        case .ended:
            let startTarget = activeStartTarget
            activeStartTarget = nil
            let summary = tracking.finish(for: attachedScrollView, isBusy: { isLiveBusy(for: $0) })

            let liveTarget = configuration.currentTarget
            guard configuration.isEnabled, let startTarget, startTarget == liveTarget,
                let scrollView = attachedScrollView, let summary
            else { return }

            let coordinateView = FeedHorizontalSwipeCoordinatorSupport.coordinateView(for: scrollView)
            let translation = gesture.translation(in: coordinateView)
            let velocity = gesture.velocity(in: coordinateView)
            let entries = configuration.liveEntries()
            guard
                let target = DynamicFollowingSwipePolicy.commitTarget(
                    from: liveTarget,
                    entries: entries,
                    isPhoneIdiom: configuration.isPhoneIdiom,
                    isLoggedIn: configuration.isLoggedIn,
                    translation: translation,
                    velocity: velocity,
                    maxVerticalScrollDrift: summary.drift,
                    maxTopOverscroll: summary.overscroll,
                    isRefreshActive: summary.isRefreshActive),
                target != liveTarget
            else { return }
            configuration.onCommitTarget(target)
        case .cancelled, .failed:
            activeStartTarget = nil
            tracking.reset()
        default:
            break
        }
    }

    private func isLiveBusy(for scrollView: UIScrollView) -> Bool {
        configuration.isBusy() || (scrollView.refreshControl?.isRefreshing ?? false)
    }

    static func isHorizontalOrPagingScrollView(_ scrollView: UIScrollView) -> Bool {
        guard scrollView.isScrollEnabled else { return false }
        if scrollView.isPagingEnabled || scrollView.alwaysBounceHorizontal {
            return true
        }
        let visibleWidth =
            scrollView.bounds.width - scrollView.adjustedContentInset.left
            - scrollView.adjustedContentInset.right
        return scrollView.contentSize.width > max(visibleWidth, 0) + 1
    }

    static func shouldIgnoreTouch(on view: UIView?, within hostScrollView: UIScrollView) -> Bool {
        if HomeFeedHorizontalSwipeCoordinator.shouldIgnoreTouch(on: view, within: hostScrollView) {
            return true
        }
        var cursor = view
        while let current = cursor, current !== hostScrollView {
            if current.accessibilityIdentifier == horizontalAvatarBarAccessibilityID {
                return true
            }
            if current is UISwitch || current is UIStepper || current is UIPageControl
                || current is UITextField || current is UIDatePicker
            {
                return true
            }
            if let textView = current as? UITextView, textView.isEditable || textView.isSelectable {
                return true
            }
            if let nestedScrollView = current as? UIScrollView, isHorizontalOrPagingScrollView(nestedScrollView) {
                return true
            }
            cursor = current.superview
        }
        return false
    }
}

struct DynamicFollowingHorizontalSwipeBridge: UIViewRepresentable {
    let configuration: DynamicFollowingHorizontalSwipeConfiguration

    func makeCoordinator() -> DynamicFollowingHorizontalSwipeCoordinator {
        DynamicFollowingHorizontalSwipeCoordinator(configuration: configuration)
    }

    func makeUIView(context: Context) -> ScrollViewHierarchyProbeView {
        ScrollViewHierarchyProbeView.make(
            onAttach: { [weak coordinator = context.coordinator] view in coordinator?.attachIfNeeded(from: view) },
            onDetach: { [weak coordinator = context.coordinator] in coordinator?.detach() })
    }

    func updateUIView(_ uiView: ScrollViewHierarchyProbeView, context: Context) {
        context.coordinator.update(configuration: configuration, probeView: uiView)
    }

    static func dismantleUIView(_ uiView: ScrollViewHierarchyProbeView, coordinator: DynamicFollowingHorizontalSwipeCoordinator) {
        uiView.teardown()
        coordinator.detach()
    }
}
