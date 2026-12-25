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
    private var startContentOffsetY: CGFloat = 0
    private var maxVerticalScrollDrift: CGFloat = 0
    private var maxTopOverscroll: CGFloat = 0
    private var observedRefreshActive = false

    init(
        configuration: DynamicFollowingHorizontalSwipeConfiguration,
        panGestureRecognizer: UIPanGestureRecognizer = UIPanGestureRecognizer()
    ) {
        self.configuration = configuration
        self.panGestureRecognizer = panGestureRecognizer
        super.init()
        panGestureRecognizer.addTarget(self, action: #selector(handlePan(_:)))
        panGestureRecognizer.delegate = self
        panGestureRecognizer.maximumNumberOfTouches = 1
        panGestureRecognizer.cancelsTouchesInView = true
        panGestureRecognizer.isEnabled = configuration.isEnabled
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
        guard let scrollView = probeView.dynamicSwipeEnclosingScrollView else { return }
        attach(to: scrollView)
    }

    func attach(to scrollView: UIScrollView) {
        guard attachedScrollView !== scrollView else { return }
        detach()
        attachedScrollView = scrollView
        scrollView.addGestureRecognizer(panGestureRecognizer)
        panGestureRecognizer.isEnabled = configuration.isEnabled
    }

    func detach() {
        cancelActiveGesture()
        (attachedScrollView ?? panGestureRecognizer.view)?.removeGestureRecognizer(panGestureRecognizer)
        attachedScrollView = nil
    }

    func cancelActiveGesture() {
        resetTrackingState()
        if panGestureRecognizer.state == .began || panGestureRecognizer.state == .changed {
            let wasEnabled = panGestureRecognizer.isEnabled
            panGestureRecognizer.isEnabled = false
            panGestureRecognizer.isEnabled = wasEnabled
        }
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
        let host = Self.coordinateView(for: scrollView)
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
        let coordinateView = Self.coordinateView(for: scrollView)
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
        startContentOffsetY = scrollView.contentOffset.y
        maxVerticalScrollDrift = 0
        maxTopOverscroll = overscroll
        observedRefreshActive = isRefreshActive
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
        if otherGestureRecognizer is UIScreenEdgePanGestureRecognizer { return true }
        if let otherScrollView = otherGestureRecognizer.view as? UIScrollView,
            otherScrollView !== attachedScrollView,
            otherGestureRecognizer === otherScrollView.panGestureRecognizer,
            Self.isHorizontalOrPagingScrollView(otherScrollView)
        {
            return true
        }
        guard let scrollView = attachedScrollView,
            let navigation = scrollView.dynamicSwipeEnclosingNavigationController,
            navigation.viewControllers.count > 1
        else { return false }
        return otherGestureRecognizer === navigation.interactivePopGestureRecognizer
            || otherGestureRecognizer === navigation.interactiveContentPopGestureRecognizer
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
            recordScrollSample(for: scrollView)
        case .ended:
            let startTarget = activeStartTarget
            let previousDrift = maxVerticalScrollDrift
            let previousOverscroll = maxTopOverscroll
            let previousRefresh = observedRefreshActive
            let baselineOffsetY = startContentOffsetY
            resetTrackingState()

            let liveTarget = configuration.currentTarget
            guard configuration.isEnabled, let startTarget, startTarget == liveTarget,
                let scrollView = attachedScrollView
            else { return }
            let currentOverscroll = HomeFeedSwipeSwitchPolicy.topOverscroll(
                contentOffsetY: scrollView.contentOffset.y, adjustedTopInset: scrollView.adjustedContentInset.top)
            let totalDrift = max(previousDrift, abs(scrollView.contentOffset.y - baselineOffsetY))
            let totalOverscroll = max(previousOverscroll, currentOverscroll)
            let isRefreshActive = previousRefresh || isLiveBusy(for: scrollView)

            let coordinateView = Self.coordinateView(for: scrollView)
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
                    maxVerticalScrollDrift: totalDrift,
                    maxTopOverscroll: totalOverscroll,
                    isRefreshActive: isRefreshActive),
                target != liveTarget
            else { return }
            configuration.onCommitTarget(target)
        case .cancelled, .failed:
            resetTrackingState()
        default:
            break
        }
    }

    private func isLiveBusy(for scrollView: UIScrollView) -> Bool {
        configuration.isBusy() || (scrollView.refreshControl?.isRefreshing ?? false)
    }

    private func recordScrollSample(for scrollView: UIScrollView) {
        let overscroll = HomeFeedSwipeSwitchPolicy.topOverscroll(
            contentOffsetY: scrollView.contentOffset.y, adjustedTopInset: scrollView.adjustedContentInset.top)
        maxVerticalScrollDrift = max(maxVerticalScrollDrift, abs(scrollView.contentOffset.y - startContentOffsetY))
        maxTopOverscroll = max(maxTopOverscroll, overscroll)
        if isLiveBusy(for: scrollView) { observedRefreshActive = true }
    }

    private func resetTrackingState() {
        activeStartTarget = nil
        startContentOffsetY = 0
        maxVerticalScrollDrift = 0
        maxTopOverscroll = 0
        observedRefreshActive = false
    }

    private static func coordinateView(for scrollView: UIScrollView) -> UIView {
        scrollView.window ?? scrollView.superview ?? scrollView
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

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        let coordinator = context.coordinator
        view.onHierarchyChange = { [weak coordinator, weak view] in
            guard let coordinator, let view else { return }
            coordinator.attachIfNeeded(from: view)
        }
        view.onDetach = { [weak coordinator] in coordinator?.detach() }
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        context.coordinator.update(configuration: configuration, probeView: uiView)
    }

    static func dismantleUIView(_ uiView: ProbeView, coordinator: DynamicFollowingHorizontalSwipeCoordinator) {
        uiView.onHierarchyChange = nil
        uiView.onDetach = nil
        coordinator.detach()
    }

    final class ProbeView: UIView {
        var onHierarchyChange: (() -> Void)?
        var onDetach: (() -> Void)?
        init() {
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            backgroundColor = .clear
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            if superview != nil { onHierarchyChange?() }
        }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { onDetach?() } else { onHierarchyChange?() }
        }
        override func layoutSubviews() {
            super.layoutSubviews()
            onHierarchyChange?()
        }
    }
}

extension UIView {
    fileprivate var dynamicSwipeEnclosingScrollView: UIScrollView? {
        var current = superview
        while let view = current {
            if let scrollView = view as? UIScrollView { return scrollView }
            current = view.superview
        }
        return nil
    }

    fileprivate var dynamicSwipeEnclosingNavigationController: UINavigationController? {
        var responder: UIResponder? = self
        while let current = responder {
            if let controller = current as? UIViewController { return controller.navigationController }
            responder = current.next
        }
        return nil
    }
}
