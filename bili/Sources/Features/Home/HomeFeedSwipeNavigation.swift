import CoreGraphics
import Foundation
import SwiftUI
import UIKit

/// Lightweight directional and eligibility gating for Home feed horizontal swipe switching
/// between 「推荐」 and 「热门」.
nonisolated enum HomeFeedSwipeSwitchPolicy {
    /// Leading/trailing margin reserved for system and navigation edge gestures.
    static let edgeExclusionWidth: CGFloat = 24
    /// Horizontal-to-vertical ratio required for both pan begin and release commit.
    static let horizontalAxisBias: CGFloat = 1.5
    /// Fixed horizontal travel (pt) in window coordinates required to commit a switch.
    static let commitDistanceThreshold: CGFloat = 60
    /// Minimum vertical lift-off speed (pt/s) that cancels a switch when vertical velocity is not dominated by horizontal motion.
    static let verticalCancelVelocityThreshold: CGFloat = 180
    /// Opposite horizontal lift-off speed (pt/s) that cancels a switch when the user flicks back.
    static let oppositeCancelVelocityThreshold: CGFloat = 180
    /// Top rubberband overscroll limit (pt) to keep native pull-to-refresh unimpeded.
    static let maxAllowedTopOverscroll: CGFloat = 8
    /// Maximum vertical scrollView offset drift (pt) tolerated across a simultaneous pan.
    static let maxAllowedVerticalScrollDrift: CGFloat = 20

    static func isEnabled(
        idiom: UIUserInterfaceIdiom,
        visibleOptions: [HomePageOption],
        isShowingLiveFeed: Bool = false,
        isDetailPathEmpty: Bool = true
    ) -> Bool {
        (idiom == .phone || idiom == .pad) && !isShowingLiveFeed && isDetailPathEmpty
            && visibleOptions.contains(.recommend) && visibleOptions.contains(.popular)
    }

    static func allowsTouchStart(atX localX: CGFloat, containerWidth: CGFloat) -> Bool {
        guard containerWidth.isFinite, localX.isFinite, containerWidth > edgeExclusionWidth * 2 else {
            return false
        }
        return localX >= edgeExclusionWidth && localX <= containerWidth - edgeExclusionWidth
    }

    static func topOverscroll(contentOffsetY: CGFloat, adjustedTopInset: CGFloat) -> CGFloat {
        guard contentOffsetY.isFinite, adjustedTopInset.isFinite else { return .infinity }
        return max(0, -adjustedTopInset - contentOffsetY)
    }

    static func directionalTargetMode(for selection: HomePageSelection, horizontalDelta: CGFloat) -> HomeFeedMode? {
        guard horizontalDelta.isFinite, horizontalDelta != 0 else { return nil }
        switch selection {
        case .feed(.recommend): return horizontalDelta < 0 ? .popular : nil
        case .feed(.popular): return horizontalDelta > 0 ? .recommend : nil
        case .live, .dailyPicks: return nil
        }
    }

    /// Begin gate uses real window-coordinate translation only (no instantaneous velocity override).
    static func beginTargetMode(
        from selection: HomePageSelection,
        visibleOptions: [HomePageOption],
        idiom: UIUserInterfaceIdiom,
        isDetailPathEmpty: Bool = true,
        translation: CGPoint,
        topOverscroll: CGFloat = 0,
        isRefreshActive: Bool = false
    ) -> HomeFeedMode? {
        guard case .feed = selection,
            isEnabled(
                idiom: idiom,
                visibleOptions: visibleOptions,
                isShowingLiveFeed: false,
                isDetailPathEmpty: isDetailPathEmpty),
            !isRefreshActive,
            topOverscroll.isFinite, topOverscroll <= Self.maxAllowedTopOverscroll,
            translation.x.isFinite, translation.y.isFinite,
            abs(translation.x) > abs(translation.y) * horizontalAxisBias
        else { return nil }
        return directionalTargetMode(for: selection, horizontalDelta: translation.x)
    }

    /// Release gate requires clear 60pt horizontal travel, 1.5 axis ratio, no vertical/pull-refresh hijack,
    /// and no clear vertical or opposite lift-off intent.
    static func commitTargetMode(
        from selection: HomePageSelection,
        visibleOptions: [HomePageOption],
        idiom: UIUserInterfaceIdiom,
        isDetailPathEmpty: Bool = true,
        translation: CGPoint,
        velocity: CGPoint,
        maxVerticalScrollDrift: CGFloat = 0,
        maxTopOverscroll: CGFloat = 0,
        isRefreshActive: Bool = false
    ) -> HomeFeedMode? {
        guard case .feed = selection,
            isEnabled(
                idiom: idiom,
                visibleOptions: visibleOptions,
                isShowingLiveFeed: false,
                isDetailPathEmpty: isDetailPathEmpty),
            !isRefreshActive,
            maxVerticalScrollDrift.isFinite, maxVerticalScrollDrift <= Self.maxAllowedVerticalScrollDrift,
            maxTopOverscroll.isFinite, maxTopOverscroll <= Self.maxAllowedTopOverscroll,
            translation.x.isFinite, translation.y.isFinite,
            velocity.x.isFinite, velocity.y.isFinite,
            abs(translation.x) >= commitDistanceThreshold,
            abs(translation.x) > abs(translation.y) * horizontalAxisBias,
            let targetMode = directionalTargetMode(for: selection, horizontalDelta: translation.x)
        else { return nil }

        if abs(velocity.y) >= verticalCancelVelocityThreshold,
            abs(velocity.x) <= abs(velocity.y) * horizontalAxisBias
        {
            return nil
        }

        let directionSign: CGFloat = targetMode == .popular ? -1 : 1
        if velocity.x * directionSign <= -oppositeCancelVelocityThreshold {
            return nil
        }

        return targetMode
    }
}

struct HomeFeedHorizontalSwipeConfiguration {
    let currentMode: HomeFeedMode
    let visibleOptions: [HomePageOption]
    let idiom: UIUserInterfaceIdiom
    let isDetailPathEmpty: Bool
    var isBusy: () -> Bool = { false }
    var liveMode: (() -> HomeFeedMode)? = nil
    var isAtHomeRoot: () -> Bool = { true }
    let onCommitMode: (HomeFeedMode) -> Void

    var isEnabled: Bool {
        HomeFeedSwipeSwitchPolicy.isEnabled(
            idiom: idiom, visibleOptions: visibleOptions, isDetailPathEmpty: isDetailPathEmpty)
    }
}

@MainActor final class HomeFeedHorizontalSwipeCoordinator: NSObject, UIGestureRecognizerDelegate {
    let panGestureRecognizer: UIPanGestureRecognizer
    private(set) weak var attachedScrollView: UIScrollView?
    private var configuration: HomeFeedHorizontalSwipeConfiguration
    private var activeStartMode: HomeFeedMode?
    private var tracking = FeedHorizontalSwipeTrackingState()

    init(
        configuration: HomeFeedHorizontalSwipeConfiguration,
        panGestureRecognizer: UIPanGestureRecognizer = UIPanGestureRecognizer()
    ) {
        self.configuration = configuration
        self.panGestureRecognizer = panGestureRecognizer
        super.init()
        FeedHorizontalSwipeCoordinatorSupport.configure(pan: panGestureRecognizer, target: self, action: #selector(handlePan(_:)), delegate: self, isEnabled: configuration.isEnabled)
    }

    func update(configuration: HomeFeedHorizontalSwipeConfiguration, probeView: UIView) {
        let previous = self.configuration
        self.configuration = configuration
        attachIfNeeded(from: probeView)
        if !configuration.isEnabled || configuration.currentMode != previous.currentMode
            || configuration.visibleOptions != previous.visibleOptions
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
        activeStartMode = nil
        tracking.reset()
        FeedHorizontalSwipeCoordinatorSupport.cancel(pan: panGestureRecognizer)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer === panGestureRecognizer, configuration.isEnabled, let scrollView = attachedScrollView,
            !scrollView.isDecelerating, resolvedIsAtHomeRoot(), !isLiveBusy(for: scrollView)
        else { return false }
        // The feed can occupy only part of the window on iPad.
        let localX = touch.location(in: scrollView).x - scrollView.bounds.minX
        guard HomeFeedSwipeSwitchPolicy.allowsTouchStart(atX: localX, containerWidth: scrollView.bounds.width) else {
            return false
        }
        return !Self.shouldIgnoreTouch(on: touch.view, within: scrollView)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === panGestureRecognizer, configuration.isEnabled, let scrollView = attachedScrollView,
            !scrollView.isDecelerating
        else { return false }
        let liveMode = resolvedCurrentMode()
        let liveAtRoot = resolvedIsAtHomeRoot()
        let coordinateView = FeedHorizontalSwipeCoordinatorSupport.coordinateView(for: scrollView)
        let translation = panGestureRecognizer.translation(in: coordinateView)
        let overscroll = HomeFeedSwipeSwitchPolicy.topOverscroll(
            contentOffsetY: scrollView.contentOffset.y, adjustedTopInset: scrollView.adjustedContentInset.top)
        let isRefreshActive = isLiveBusy(for: scrollView)
        guard
            HomeFeedSwipeSwitchPolicy.beginTargetMode(
                from: .feed(liveMode),
                visibleOptions: configuration.visibleOptions,
                idiom: configuration.idiom,
                isDetailPathEmpty: liveAtRoot,
                translation: translation,
                topOverscroll: overscroll,
                isRefreshActive: isRefreshActive) != nil
        else { return false }

        activeStartMode = liveMode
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
        return FeedHorizontalSwipeCoordinatorSupport.requiresFailure(
            of: otherGestureRecognizer, attachedScrollView: attachedScrollView)
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began, .changed:
            guard configuration.isEnabled, resolvedIsAtHomeRoot(), activeStartMode == resolvedCurrentMode(),
                let scrollView = attachedScrollView
            else {
                cancelActiveGesture()
                return
            }
            tracking.recordSample(for: scrollView, isBusy: isLiveBusy(for: scrollView))
        case .ended:
            let startMode = activeStartMode
            activeStartMode = nil
            let summary = tracking.finish(for: attachedScrollView, isBusy: { isLiveBusy(for: $0) })

            let liveMode = resolvedCurrentMode()
            let liveAtRoot = resolvedIsAtHomeRoot()
            guard configuration.isEnabled, let startMode, startMode == liveMode, liveAtRoot,
                let scrollView = attachedScrollView, let summary
            else { return }

            let coordinateView = FeedHorizontalSwipeCoordinatorSupport.coordinateView(for: scrollView)
            let translation = gesture.translation(in: coordinateView)
            let velocity = gesture.velocity(in: coordinateView)
            guard
                let targetMode = HomeFeedSwipeSwitchPolicy.commitTargetMode(
                    from: .feed(liveMode),
                    visibleOptions: configuration.visibleOptions,
                    idiom: configuration.idiom,
                    isDetailPathEmpty: liveAtRoot,
                    translation: translation,
                    velocity: velocity,
                    maxVerticalScrollDrift: summary.drift,
                    maxTopOverscroll: summary.overscroll,
                    isRefreshActive: summary.isRefreshActive),
                targetMode != liveMode
            else { return }
            configuration.onCommitMode(targetMode)
        case .cancelled, .failed:
            activeStartMode = nil
            tracking.reset()
        default:
            break
        }
    }

    private func resolvedCurrentMode() -> HomeFeedMode {
        configuration.liveMode?() ?? configuration.currentMode
    }

    private func resolvedIsAtHomeRoot() -> Bool {
        configuration.isDetailPathEmpty && configuration.isAtHomeRoot()
    }

    private func isLiveBusy(for scrollView: UIScrollView) -> Bool {
        configuration.isBusy() || (scrollView.refreshControl?.isRefreshing ?? false)
    }

    static func shouldIgnoreTouch(on view: UIView?, within hostScrollView: UIScrollView) -> Bool {
        var cursor = view
        while let current = cursor, current !== hostScrollView {
            if current is UISlider || current is UISegmentedControl || current is UIToolbar
                || current is UINavigationBar
            {
                return true
            }
            if let nestedScrollView = current as? UIScrollView {
                let visibleWidth =
                    nestedScrollView.bounds.width - nestedScrollView.adjustedContentInset.left
                    - nestedScrollView.adjustedContentInset.right
                if nestedScrollView.contentSize.width > max(visibleWidth, 0) + 1 { return true }
            }
            cursor = current.superview
        }
        return false
    }
}

struct HomeFeedHorizontalSwipeBridge: UIViewRepresentable {
    let configuration: HomeFeedHorizontalSwipeConfiguration
    func makeCoordinator() -> HomeFeedHorizontalSwipeCoordinator {
        HomeFeedHorizontalSwipeCoordinator(configuration: configuration)
    }
    func makeUIView(context: Context) -> ScrollViewHierarchyProbeView {
        ScrollViewHierarchyProbeView.make(
            onAttach: { [weak coordinator = context.coordinator] view in coordinator?.attachIfNeeded(from: view) },
            onDetach: { [weak coordinator = context.coordinator] in coordinator?.detach() })
    }
    func updateUIView(_ uiView: ScrollViewHierarchyProbeView, context: Context) {
        context.coordinator.update(configuration: configuration, probeView: uiView)
    }
    static func dismantleUIView(_ uiView: ScrollViewHierarchyProbeView, coordinator: HomeFeedHorizontalSwipeCoordinator) {
        uiView.teardown()
        coordinator.detach()
    }
}

@MainActor struct FeedHorizontalSwipeTrackingState {
    struct Summary {
        let drift: CGFloat
        let overscroll: CGFloat
        let isRefreshActive: Bool
    }
    private var startContentOffsetY: CGFloat = 0
    private var maxVerticalScrollDrift: CGFloat = 0
    private var maxTopOverscroll: CGFloat = 0
    private var observedRefreshActive = false

    mutating func begin(contentOffsetY: CGFloat, overscroll: CGFloat, isRefreshActive: Bool) {
        startContentOffsetY = contentOffsetY
        maxVerticalScrollDrift = 0
        maxTopOverscroll = overscroll
        observedRefreshActive = isRefreshActive
    }

    mutating func recordSample(for scrollView: UIScrollView, isBusy: Bool) {
        let overscroll = HomeFeedSwipeSwitchPolicy.topOverscroll(
            contentOffsetY: scrollView.contentOffset.y, adjustedTopInset: scrollView.adjustedContentInset.top)
        maxVerticalScrollDrift = max(maxVerticalScrollDrift, abs(scrollView.contentOffset.y - startContentOffsetY))
        maxTopOverscroll = max(maxTopOverscroll, overscroll)
        if isBusy { observedRefreshActive = true }
    }

    mutating func finish(for scrollView: UIScrollView?, isBusy: (UIScrollView) -> Bool) -> Summary? {
        let previousDrift = maxVerticalScrollDrift
        let previousOverscroll = maxTopOverscroll
        let previousRefresh = observedRefreshActive
        let baselineOffsetY = startContentOffsetY
        reset()
        guard let scrollView else { return nil }
        let currentOverscroll = HomeFeedSwipeSwitchPolicy.topOverscroll(
            contentOffsetY: scrollView.contentOffset.y, adjustedTopInset: scrollView.adjustedContentInset.top)
        return Summary(
            drift: max(previousDrift, abs(scrollView.contentOffset.y - baselineOffsetY)),
            overscroll: max(previousOverscroll, currentOverscroll),
            isRefreshActive: previousRefresh || isBusy(scrollView))
    }

    mutating func reset() {
        startContentOffsetY = 0
        maxVerticalScrollDrift = 0
        maxTopOverscroll = 0
        observedRefreshActive = false
    }
}

@MainActor enum FeedHorizontalSwipeCoordinatorSupport {
    static func configure(
        pan: UIPanGestureRecognizer, target: Any, action: Selector, delegate: UIGestureRecognizerDelegate, isEnabled: Bool
    ) {
        pan.addTarget(target, action: action)
        pan.delegate = delegate
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = true
        pan.isEnabled = isEnabled
    }

    static func attach(
        pan: UIPanGestureRecognizer, to scrollView: UIScrollView,
        attachedScrollView: inout UIScrollView?, isEnabled: Bool, onBeforeDetach: () -> Void
    ) {
        guard attachedScrollView !== scrollView else { return }
        onBeforeDetach()
        detach(pan: pan, attachedScrollView: &attachedScrollView)
        attachedScrollView = scrollView
        scrollView.addGestureRecognizer(pan)
        pan.isEnabled = isEnabled
    }

    static func detach(pan: UIPanGestureRecognizer, attachedScrollView: inout UIScrollView?) {
        (attachedScrollView ?? pan.view)?.removeGestureRecognizer(pan)
        attachedScrollView = nil
    }

    static func cancel(pan: UIPanGestureRecognizer) {
        if pan.state == .began || pan.state == .changed {
            let wasEnabled = pan.isEnabled
            pan.isEnabled = false
            pan.isEnabled = wasEnabled
        }
    }

    static func coordinateView(for scrollView: UIScrollView) -> UIView {
        scrollView.window ?? scrollView.superview ?? scrollView
    }

    static func requiresFailure(
        of otherGestureRecognizer: UIGestureRecognizer, attachedScrollView: UIScrollView?
    ) -> Bool {
        if otherGestureRecognizer is UIScreenEdgePanGestureRecognizer { return true }
        guard let scrollView = attachedScrollView,
            let navigation = scrollView.enclosingNavigationControllerForGestureBridge,
            navigation.viewControllers.count > 1
        else { return false }
        return otherGestureRecognizer === navigation.interactivePopGestureRecognizer
            || otherGestureRecognizer === navigation.interactiveContentPopGestureRecognizer
    }
}

final class ScrollViewHierarchyProbeView: UIView {
    var onHierarchyChange: (() -> Void)?
    var onDetach: (() -> Void)?
    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        backgroundColor = .clear
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    static func make(onAttach: @escaping (UIView) -> Void, onDetach: @escaping () -> Void) -> ScrollViewHierarchyProbeView {
        let view = ScrollViewHierarchyProbeView()
        view.onHierarchyChange = { [weak view] in
            guard let view else { return }
            onAttach(view)
        }
        view.onDetach = onDetach
        return view
    }
    func teardown() {
        onHierarchyChange = nil
        onDetach = nil
    }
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

extension UIView {
    var enclosingScrollViewForGestureBridge: UIScrollView? {
        var current = superview
        while let view = current {
            if let scrollView = view as? UIScrollView { return scrollView }
            current = view.superview
        }
        return nil
    }
    var enclosingNavigationControllerForGestureBridge: UINavigationController? {
        var responder: UIResponder? = self
        while let current = responder {
            if let controller = current as? UIViewController { return controller.navigationController }
            responder = current.next
        }
        return nil
    }
}
