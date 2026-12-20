import Observation
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Fine-grained scroll progress driver for horizontal pager indicators.
/// Leaf indicator views read `progress` directly so dragging between pages
/// never invalidates parent feed containers or scroll views.
@MainActor @Observable final class PagerIndicatorMotion {
    private(set) var progress: CGFloat
    private(set) var nearestIndex: Int

    init(initialIndex: Int = 0) {
        let clampedIndex = max(0, initialIndex)
        self.progress = CGFloat(clampedIndex)
        self.nearestIndex = clampedIndex
    }

    func update(_ value: CGFloat) {
        guard value.isFinite, value != progress else { return }
        progress = value
        let nextNearest = Int(value.rounded())
        if nextNearest != nearestIndex {
            nearestIndex = nextNearest
        }
    }

    func reset(to index: Int = 0) {
        let clampedIndex = max(0, index)
        let nextProgress = CGFloat(clampedIndex)
        if progress != nextProgress { progress = nextProgress }
        if nearestIndex != clampedIndex { nearestIndex = clampedIndex }
    }
}

private struct IsPagerPageActiveKey: EnvironmentKey { static let defaultValue = true }
private struct IsPagerPagePreparedKey: EnvironmentKey { static let defaultValue = true }

extension EnvironmentValues {
    var isPagerPageActive: Bool {
        get { self[IsPagerPageActiveKey.self] }
        set { self[IsPagerPageActiveKey.self] = newValue }
    }

    var isPagerPagePrepared: Bool {
        get { self[IsPagerPagePreparedKey.self] }
        set { self[IsPagerPagePreparedKey.self] = newValue }
    }
}

/// Pure testable policy helpers for `RetainedPagerDeck`.
nonisolated enum RetainedPagerDeckPolicy {
    static let neighborPreparationDelay: Duration = .milliseconds(350)
    static let widthRealignmentThreshold: CGFloat = 0.5

    static func isAdjacent<Choice: Hashable>(_ candidate: Choice, to center: Choice?, in choices: [Choice]) -> Bool {
        guard let center,
            let candidateIndex = choices.firstIndex(of: candidate),
            let centerIndex = choices.firstIndex(of: center)
        else { return false }
        return abs(candidateIndex - centerIndex) == 1
    }

    static func shouldMount<Choice: Hashable>(
        _ candidate: Choice,
        selection: Choice,
        visited: Set<Choice>,
        center: Choice?,
        in choices: [Choice]
    ) -> Bool {
        selection == candidate || visited.contains(candidate) || isAdjacent(candidate, to: center, in: choices)
    }

    static func prunedVisited<Choice: Hashable>(
        recentVisited: [Choice],
        selection: Choice,
        in choices: [Choice],
        maxRetainedPages: Int?
    ) -> (recentVisited: [Choice], visited: Set<Choice>) {
        let allowed = Set(choices)
        var deduped: [Choice] = []
        deduped.reserveCapacity(recentVisited.count + 1)
        var seen = Set<Choice>()
        for item in recentVisited.reversed() {
            guard item != selection else { continue }
            guard allowed.isEmpty || allowed.contains(item) else { continue }
            if seen.insert(item).inserted {
                deduped.append(item)
            }
        }
        deduped.reverse()
        if allowed.isEmpty || allowed.contains(selection) {
            deduped.append(selection)
        }
        guard let maxRetainedPages else {
            return (deduped, Set(deduped))
        }
        let cap = max(1, maxRetainedPages)
        let kept = Array(deduped.suffix(cap))
        return (kept, Set(kept))
    }

    static func clampedProgress(contentOffsetX: CGFloat, containerWidth: CGFloat, pageCount: Int) -> CGFloat {
        guard contentOffsetX.isFinite, containerWidth.isFinite, containerWidth > 0, pageCount > 1 else { return 0 }
        return min(max(contentOffsetX / containerWidth, 0), CGFloat(pageCount - 1))
    }

    static func idleCommitSelection<Choice: Hashable>(
        isIdle: Bool,
        scrolled: Choice?,
        selection: Choice
    ) -> Choice? {
        guard isIdle, let scrolled, scrolled != selection else { return nil }
        return scrolled
    }

    static func shouldRealignForWidthChange(previousWidth: CGFloat, newWidth: CGFloat) -> Bool {
        guard previousWidth.isFinite, newWidth.isFinite, previousWidth > 0, newWidth > 0 else { return false }
        return abs(previousWidth - newWidth) > widthRealignmentThreshold
    }

    static func shouldAlignInitialNonLeadingPage<Choice: Hashable>(
        previousWidth: CGFloat,
        newWidth: CGFloat,
        selection: Choice,
        in choices: [Choice]
    ) -> Bool {
        guard previousWidth <= 0, newWidth.isFinite, newWidth > 0,
            let index = choices.firstIndex(of: selection)
        else { return false }
        return index > 0
    }
}

/// Eligibility rules for binding a vertical feed `UIScrollView` to the tab root controller's
/// content scroll view so iOS 26 `.tabBarMinimizeBehavior(.onScrollDown)` tracks the active page.
nonisolated enum TabBarContentScrollViewPolicy {
    static let minimumWidthFraction: CGFloat = 0.5
    static let horizontalOverflowTolerance: CGFloat = 2

    static func isEligibleVerticalFeedScrollView(
        contentWidth: CGFloat,
        boundsWidth: CGFloat,
        hostBoundsWidth: CGFloat
    ) -> Bool {
        guard contentWidth.isFinite, boundsWidth.isFinite, hostBoundsWidth.isFinite,
            boundsWidth > 0, hostBoundsWidth > 0
        else { return false }
        return contentWidth <= boundsWidth + horizontalOverflowTolerance
            && boundsWidth >= hostBoundsWidth * minimumWidthFraction
    }
}

/// Native iOS 26 horizontal paging container that retains visited pages and defers mounting
/// adjacent neighbor pages until 350ms after selection settles (or immediately on interaction).
struct RetainedPagerDeck<Choice: Hashable, Content: View>: View {
    let choices: [Choice]
    @Binding var selection: Choice
    var isScrollEnabled: Bool = true
    var maxRetainedPages: Int? = nil
    var usesLazyStack: Bool = false
    var onProgress: ((CGFloat) -> Void)? = nil
    @ViewBuilder let content: (Choice) -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scrolled: Choice?
    @State private var recentVisited: [Choice]
    @State private var visited: Set<Choice>
    @State private var center: Choice? = nil
    @State private var pageWidth: CGFloat = 0
    @State private var hasAlignedInitialSelection: Bool
    @State private var settleTask: Task<Void, Never>?

    init(
        choices: [Choice],
        selection: Binding<Choice>,
        isScrollEnabled: Bool = true,
        maxRetainedPages: Int? = nil,
        usesLazyStack: Bool = false,
        onProgress: ((CGFloat) -> Void)? = nil,
        @ViewBuilder content: @escaping (Choice) -> Content
    ) {
        self.choices = choices
        self._selection = selection
        self.isScrollEnabled = isScrollEnabled
        self.maxRetainedPages = maxRetainedPages
        self.usesLazyStack = usesLazyStack
        self.onProgress = onProgress
        self.content = content
        let initial = selection.wrappedValue
        self._scrolled = State(initialValue: initial)
        self._recentVisited = State(initialValue: [initial])
        self._visited = State(initialValue: [initial])
        self._hasAlignedInitialSelection = State(initialValue: (choices.firstIndex(of: initial) ?? 0) == 0)
    }

    @ViewBuilder private var pagerPages: some View {
        ForEach(choices, id: \.self) { key in
            let isActive = selection == key
            let isMounted = RetainedPagerDeckPolicy.shouldMount(
                key, selection: selection, visited: visited, center: center, in: choices)
            Group {
                if isMounted {
                    content(key)
                        .environment(\.isPagerPageActive, isActive)
                        .environment(\.isPagerPagePrepared, isMounted)
                } else {
                    Color.clear
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .containerRelativeFrame(.horizontal)
            .id(key)
            .accessibilityHidden(!isActive)
            .allowsHitTesting(isActive)
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                if usesLazyStack {
                    LazyHStack(spacing: 0) {
                        pagerPages
                    }
                    .scrollTargetLayout()
                } else {
                    HStack(spacing: 0) {
                        pagerPages
                    }
                    .scrollTargetLayout()
                }
            }
            .scrollTargetBehavior(.paging)
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .scrollIndicators(.hidden)
            .scrollDisabled(!isScrollEnabled)
            .scrollPosition(id: $scrolled)
            .onScrollGeometryChange(for: CGFloat?.self) { geo in
                guard geo.containerSize.width > 0, choices.count > 1 else { return nil }
                return RetainedPagerDeckPolicy.clampedProgress(
                    contentOffsetX: geo.contentOffset.x,
                    containerWidth: geo.containerSize.width,
                    pageCount: choices.count)
            } action: { _, next in
                guard let next else { return }
                if !hasAlignedInitialSelection {
                    if let idx = choices.firstIndex(of: selection), abs(next - CGFloat(idx)) < 0.05 {
                        hasAlignedInitialSelection = true
                    } else {
                        return
                    }
                }
                onProgress?(next)
            }
            .onScrollPhaseChange { _, phase in
                if phase != .idle {
                    hasAlignedInitialSelection = true
                    if center != selection {
                        settleTask?.cancel()
                        settleTask = nil
                        center = selection
                    }
                }
                if let committed = RetainedPagerDeckPolicy.idleCommitSelection(
                    isIdle: phase == .idle, scrolled: scrolled, selection: selection),
                    choices.contains(committed)
                {
                    recordVisit(committed, in: choices)
                    selection = committed
                }
            }
            .onChange(of: selection) { _, next in
                hasAlignedInitialSelection = true
                recordVisit(next, in: choices)
                if scrolled != next {
                    if reduceMotion {
                        var transaction = Transaction(animation: nil)
                        transaction.disablesAnimations = true
                        withTransaction(transaction) { scrolled = next }
                    } else {
                        withAnimation(.smooth(duration: 0.32)) { scrolled = next }
                    }
                }
                scheduleCenterUpdate(to: next)
            }
            .onChange(of: choices) { oldChoices, nextChoices in
                hasAlignedInitialSelection = true
                guard !nextChoices.isEmpty else { return }
                if !nextChoices.contains(selection), let fallback = nextChoices.first {
                    recordVisit(fallback, in: nextChoices)
                    selection = fallback
                } else {
                    recordVisit(selection, in: nextChoices)
                    if oldChoices.firstIndex(of: selection) != nextChoices.firstIndex(of: selection) {
                        var transaction = Transaction(animation: nil)
                        transaction.disablesAnimations = true
                        withTransaction(transaction) {
                            scrolled = selection
                            proxy.scrollTo(selection, anchor: .leading)
                        }
                    }
                }
                if let currentCenter = center, !nextChoices.contains(currentCenter) {
                    center = selection
                }
                if let currentScrolled = scrolled, !nextChoices.contains(currentScrolled) {
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { scrolled = selection }
                }
                if let idx = nextChoices.firstIndex(of: selection) {
                    onProgress?(CGFloat(idx))
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
                let previousWidth = pageWidth
                pageWidth = newWidth
                let needsInitialAlign = RetainedPagerDeckPolicy.shouldAlignInitialNonLeadingPage(
                    previousWidth: previousWidth, newWidth: newWidth, selection: selection, in: choices)
                let needsWidthRealign = RetainedPagerDeckPolicy.shouldRealignForWidthChange(
                    previousWidth: previousWidth, newWidth: newWidth)
                guard (needsInitialAlign || needsWidthRealign), choices.contains(selection) else {
                    if newWidth > 0 { hasAlignedInitialSelection = true }
                    return
                }
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    scrolled = selection
                    proxy.scrollTo(selection, anchor: .leading)
                }
                if needsWidthRealign {
                    hasAlignedInitialSelection = true
                }
                if let idx = choices.firstIndex(of: selection) {
                    onProgress?(CGFloat(idx))
                }
            }
            .onAppear {
                recordVisit(selection, in: choices)
                if choices.contains(selection),
                    scrolled != selection || choices.firstIndex(of: selection) != 0
                {
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        scrolled = selection
                        proxy.scrollTo(selection, anchor: .leading)
                    }
                }
                if let idx = choices.firstIndex(of: selection) {
                    onProgress?(CGFloat(idx))
                }
                scheduleCenterUpdate(to: selection)
            }
            .onDisappear {
                settleTask?.cancel()
                settleTask = nil
            }
        }
    }

    private func recordVisit(_ target: Choice, in targetChoices: [Choice]) {
        let result = RetainedPagerDeckPolicy.prunedVisited(
            recentVisited: recentVisited,
            selection: target,
            in: targetChoices,
            maxRetainedPages: maxRetainedPages)
        recentVisited = result.recentVisited
        visited = result.visited
    }

    private func scheduleCenterUpdate(to target: Choice) {
        settleTask?.cancel()
        settleTask = Task { @MainActor in
            try? await Task.sleep(for: RetainedPagerDeckPolicy.neighborPreparationDelay)
            guard !Task.isCancelled else { return }
            if center != target {
                center = target
            }
            settleTask = nil
        }
    }
}

/// Shared `scrollsToTop` toggle so inactive pager pages never intercept status-bar taps.
struct PagerScrollsToTopBehavior: UIViewRepresentable {
    let isEnabled: Bool

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        DispatchQueue.main.async { [weak view] in
            var current = view?.superview
            while let candidate = current {
                if let scrollView = candidate as? UIScrollView {
                    scrollView.scrollsToTop = isEnabled
                    break
                }
                current = candidate.superview
            }
        }
    }

    static func dismantleUIView(_ view: UIView, coordinator: ()) {
        var current = view.superview
        while let candidate = current {
            if let scrollView = candidate as? UIScrollView {
                scrollView.scrollsToTop = true
                break
            }
            current = candidate.superview
        }
    }
}

/// Installs a passive non-recognizing gesture recognizer on the tab root view controller so
/// `setContentScrollView(_:for: .bottom)` always points at the touched vertical feed scroll view
/// inside a horizontal pager, preserving iOS 26 `.tabBarMinimizeBehavior(.onScrollDown)`.
struct TabBarContentScrollViewBinder: UIViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }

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
        context.coordinator.attachIfNeeded(from: uiView)
    }

    static func dismantleUIView(_ uiView: ProbeView, coordinator: Coordinator) {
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

        @available(*, unavailable) required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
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

    private final class PassiveTouchObserverGesture: UIGestureRecognizer, UIGestureRecognizerDelegate {
        var onTouchBegan: ((UITouch) -> Void)?

        init() {
            super.init(target: nil, action: nil)
            cancelsTouchesInView = false
            delaysTouchesBegan = false
            delaysTouchesEnded = false
            delegate = self
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            if let touch = touches.first {
                onTouchBegan?(touch)
            }
            state = .failed
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            true
        }
    }

    @MainActor final class Coordinator {
        private weak var installedHostView: UIView?
        private weak var ownerViewController: UIViewController?
        private weak var lastBoundScrollView: UIScrollView?
        private var observerGesture: PassiveTouchObserverGesture?

        func attachIfNeeded(from sourceView: UIView) {
            guard sourceView.window != nil,
                let enclosingVC = Self.enclosingViewController(for: sourceView)
            else { return }
            let owner = enclosingVC.navigationController?.viewControllers.first ?? enclosingVC
            guard let hostView = owner.viewIfLoaded else { return }
            if installedHostView === hostView, observerGesture != nil {
                ownerViewController = owner
                return
            }
            detach()
            let gesture = PassiveTouchObserverGesture()
            gesture.onTouchBegan = { [weak self, weak hostView, weak owner] touch in
                guard let self, let hostView, let owner else { return }
                self.bindScrollView(for: touch, in: hostView, owner: owner)
            }
            hostView.addGestureRecognizer(gesture)
            installedHostView = hostView
            ownerViewController = owner
            observerGesture = gesture
        }

        func detach() {
            if let gesture = observerGesture {
                installedHostView?.removeGestureRecognizer(gesture)
            }
            observerGesture?.onTouchBegan = nil
            observerGesture = nil
            installedHostView = nil
            ownerViewController = nil
            lastBoundScrollView = nil
        }

        private func bindScrollView(for touch: UITouch, in hostView: UIView, owner: UIViewController) {
            var cursor: UIView? = touch.view
            while let view = cursor, view !== hostView {
                if let scrollView = view as? UIScrollView,
                    TabBarContentScrollViewPolicy.isEligibleVerticalFeedScrollView(
                        contentWidth: scrollView.contentSize.width,
                        boundsWidth: scrollView.bounds.width,
                        hostBoundsWidth: hostView.bounds.width)
                {
                    if lastBoundScrollView !== scrollView {
                        owner.setContentScrollView(scrollView, for: .bottom)
                        lastBoundScrollView = scrollView
                    }
                    return
                }
                cursor = view.superview
            }
        }

        private static func enclosingViewController(for view: UIView) -> UIViewController? {
            var responder: UIResponder? = view.next
            while let current = responder {
                if let vc = current as? UIViewController {
                    return vc
                }
                responder = current.next
            }
            return nil
        }
    }
}
