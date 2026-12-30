import Combine
import SwiftUI
import UIKit

extension HomeFeedLayout {
    var homeFeedBackground: Color {
        switch self {
        case .borderedSingleColumn, .borderedDoubleColumn: Color(.systemGroupedBackground)
        case .singleColumn, .doubleColumn: Color(.systemBackground)
        }
    }
}

struct HomeFeedViewportState: Equatable {
    private(set) var feedContainerWidth: CGFloat = 0
    private(set) var viewportHeight: CGFloat = 0
    var currentPullRefreshDistance: CGFloat = 0
    mutating func updateFeedContainerWidth(_ width: CGFloat) {
        let rounded = width.rounded(.down)
        if abs(rounded - feedContainerWidth) > 0.5 { feedContainerWidth = rounded }
    }
    mutating func updateViewportHeight(_ height: CGFloat) -> CGFloat? {
        let rounded = height.rounded(.down)
        guard rounded > 0, abs(rounded - viewportHeight) > 0.5 else { return nil }
        viewportHeight = rounded
        return rounded
    }
    func layoutMetrics(
        for mode: HomeFeedLayout, horizontalSizeClass: UserInterfaceSizeClass? = nil,
        coverAspectRatio: VideoCoverAspectRatio = .defaultValue,
        padGridColumnDensity: PadGridColumnDensity = .defaultValue,
        userInterfaceIdiom: UIUserInterfaceIdiom = .unspecified
    ) -> HomeFeedLayoutMetrics {
        HomeFeedLayoutMetrics(
            mode: mode, containerWidth: feedContainerWidth, viewportHeight: viewportHeight > 0 ? viewportHeight : 900,
            horizontalSizeClass: horizontalSizeClass, coverAspectRatio: coverAspectRatio,
            padGridColumnDensity: padGridColumnDensity, userInterfaceIdiom: userInterfaceIdiom)
    }
}

struct HomeFeedLayoutMetrics: Equatable {
    static func == (lhs: HomeFeedLayoutMetrics, rhs: HomeFeedLayoutMetrics) -> Bool {
        lhs.mode == rhs.mode && lhs.coverAspectRatio == rhs.coverAspectRatio
            && lhs.padGridColumnDensity == rhs.padGridColumnDensity
            && lhs.doubleColumns.count == rhs.doubleColumns.count
            && lhs.singleColumnColumns.count == rhs.singleColumnColumns.count
            && lhs.singleColumnGridSpacing == rhs.singleColumnGridSpacing && lhs.feedSpacing == rhs.feedSpacing
            && lhs.feedHorizontalPadding == rhs.feedHorizontalPadding
            && lhs.singleColumnHorizontalPadding == rhs.singleColumnHorizontalPadding
            && lhs.maxContentWidth == rhs.maxContentWidth
            && lhs.singleColumnFixedCoverSize == rhs.singleColumnFixedCoverSize
            && lhs.doubleColumnFixedCoverSize == rhs.doubleColumnFixedCoverSize
            && lhs.borderedSingleColumnCoverSize == rhs.borderedSingleColumnCoverSize
    }
    let mode: HomeFeedLayout
    let coverAspectRatio: VideoCoverAspectRatio
    let padGridColumnDensity: PadGridColumnDensity
    let doubleColumns, feedColumns, singleColumnColumns: [GridItem]
    let singleColumnGridSpacing, feedSpacing, feedHorizontalPadding, singleColumnHorizontalPadding: CGFloat
    let maxContentWidth: CGFloat?
    let singleColumnFixedCoverSize, doubleColumnFixedCoverSize, borderedSingleColumnCoverSize: CGSize?
    init(
        mode: HomeFeedLayout, containerWidth: CGFloat, viewportHeight: CGFloat = 900,
        horizontalSizeClass: UserInterfaceSizeClass? = nil, coverAspectRatio: VideoCoverAspectRatio = .defaultValue,
        padGridColumnDensity: PadGridColumnDensity = .defaultValue,
        userInterfaceIdiom: UIUserInterfaceIdiom = .unspecified
    ) {
        self.mode = mode
        self.coverAspectRatio = coverAspectRatio
        self.padGridColumnDensity = padGridColumnDensity
        let effectiveInset = AdaptiveLayoutPolicy.horizontalInset(
            for: containerWidth, horizontalSizeClass: horizontalSizeClass, containerHeight: viewportHeight,
            adaptiveEnabled: true)
        let doubleSpacing: CGFloat = mode == .borderedDoubleColumn ? 12 : 14
        let coverHeightRatio = coverAspectRatio.heightToWidthRatio
        let doubleCount = AdaptiveLayoutPolicy.feedGridColumnCount(
            containerWidth: containerWidth, containerHeight: viewportHeight, horizontalSizeClass: horizontalSizeClass,
            horizontalInset: effectiveInset, columnSpacing: doubleSpacing, adaptiveEnabled: true,
            padGridColumnDensity: padGridColumnDensity, userInterfaceIdiom: userInterfaceIdiom)
        doubleColumns = Array(repeating: GridItem(.flexible(), spacing: doubleSpacing), count: doubleCount)
        singleColumnHorizontalPadding = effectiveInset
        let tier = AdaptiveLayoutPolicy.widthTier(
            containerSize: CGSize(width: containerWidth, height: viewportHeight),
            horizontalSizeClass: horizontalSizeClass, adaptiveEnabled: true)
        let singleCount: Int =
            switch mode {
            case .borderedSingleColumn:
                AdaptiveLayoutPolicy.listCardColumnCount(
                    containerWidth: containerWidth, containerHeight: viewportHeight,
                    horizontalSizeClass: horizontalSizeClass, adaptiveEnabled: true,
                    userInterfaceIdiom: userInterfaceIdiom)
            case .singleColumn: (containerWidth >= 920 && tier >= .expanded) ? 2 : 1
            case .doubleColumn, .borderedDoubleColumn: 1
            }
        let singleSpacing: CGFloat = mode == .borderedSingleColumn ? 12 : 18
        singleColumnGridSpacing = singleSpacing
        singleColumnColumns = Array(repeating: GridItem(.flexible(), spacing: singleSpacing), count: singleCount)
        if tier != .compact {
            switch mode {
            case .doubleColumn, .borderedDoubleColumn: maxContentWidth = AdaptiveLayoutPolicy.multiColumnFeedMaxWidth
            case .borderedSingleColumn: maxContentWidth = AdaptiveLayoutPolicy.searchResultsMaxWidth
            case .singleColumn: maxContentWidth = singleCount > 1 ? 1120 : AdaptiveLayoutPolicy.singleColumnFeedMaxWidth
            }
        } else {
            maxContentWidth = nil
        }
        switch mode {
        case .singleColumn, .borderedSingleColumn:
            feedColumns = [GridItem(.flexible(minimum: 0), spacing: 0)]
            feedSpacing = 0
            feedHorizontalPadding = 0
        case .doubleColumn:
            feedColumns = doubleColumns
            feedSpacing = 22
            feedHorizontalPadding = effectiveInset
        case .borderedDoubleColumn:
            feedColumns = doubleColumns
            feedSpacing = 18
            feedHorizontalPadding = effectiveInset
        }
        let effectiveWidth = maxContentWidth.map { min(containerWidth, $0) } ?? containerWidth
        let singleWidth =
            singleCount > 1
            ? (effectiveWidth - singleColumnHorizontalPadding * 2 - singleSpacing * CGFloat(singleCount - 1))
                / CGFloat(singleCount) : effectiveWidth - singleColumnHorizontalPadding * 2
        singleColumnFixedCoverSize =
            singleWidth > 0 ? CGSize(width: singleWidth, height: singleWidth * coverHeightRatio) : nil
        borderedSingleColumnCoverSize = singleWidth > 0 ? coverAspectRatio.compactRowCoverSize : nil
        let doubleWidth =
            (effectiveWidth - feedHorizontalPadding * 2 - doubleSpacing * CGFloat(max(doubleCount - 1, 0)))
            / CGFloat(max(doubleCount, 1))
        doubleColumnFixedCoverSize =
            doubleWidth > 0 ? CGSize(width: doubleWidth, height: doubleWidth * coverHeightRatio) : nil
    }
}

@MainActor final class HomeNativeRefreshActionStore { var action: RefreshAction? }

@MainActor final class HomeFeedScrollActions: ObservableObject {
    @Published private(set) var topScrollRequestID = 0
    @Published private(set) var programmaticRefreshRequestID = 0
    private(set) var topScrollRequestIsAnimated = true
    var isAtTop = true
    func requestScrollToTop(animated: Bool = true) {
        topScrollRequestIsAnimated = animated
        topScrollRequestID &+= 1
    }
    func requestProgrammaticRefresh() { programmaticRefreshRequestID &+= 1 }
}

private enum HomeFeedScrollAnchor { static let top = "home-feed-top" }

enum HomeNativeRefreshLayout {
    static let revealDistance: CGFloat = 44
    static func targetOffsetY(restingTopOffsetY: CGFloat) -> CGFloat { restingTopOffsetY - revealDistance }
}

struct HomeTitleScrollSample: Equatable {
    let sum, insetsTop: CGFloat
    let isAtTop: Bool
    static func quantized(sum: CGFloat, insetsTop: CGFloat) -> Self {
        let clampedInsets = (insetsTop * 2).rounded() / 2
        let isAtTop = sum <= 0.5
        let clampedSum: CGFloat
        if sum > FeedChromeTitleState.fadeDistance + 4 {
            clampedSum = FeedChromeTitleState.fadeDistance + 4
        } else {
            clampedSum = (sum * 2).rounded() / 2
        }
        return Self(sum: clampedSum, insetsTop: clampedInsets, isAtTop: isAtTop)
    }
}

nonisolated private struct HomeFeedViewportGeometry: Equatable, Sendable {
    let safeWidth, viewportHeight, trailingChromeClearance: CGFloat
}

nonisolated enum HomeFeedEmptyStatePresentation: Equatable {
    case content
    case empty
    case failed(String)
    static func resolve(videoCount: Int, state: LoadingState) -> Self {
        guard videoCount == 0 else { return .content }
        switch state {
        case .idle, .loading: return .content
        case .failed(let message): return .failed(message)
        case .loaded: return .empty
        }
    }
}

struct HomeFeedScrollView<FeedContent: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appThemeTintFillColor) private var appTintFillColor
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.rootTabScrollRequest) private var rootTabScrollRequest
    @Environment(\.feedChromeTitleState) private var chromeTitleState
    @Environment(\.isPagerPageActive) private var isPagerPageActive
    @State private var isAtTop = true
    @State private var trailingChromeClearance: CGFloat = 0
    @State private var paginationGate = HomeFeedScrollPaginationGate()
    @ObservedObject var viewModel: HomeViewModel
    @Binding var viewportState: HomeFeedViewportState
    @ObservedObject var scrollActions: HomeFeedScrollActions
    let nativeRefreshActionStore: HomeNativeRefreshActionStore
    let layout: HomeFeedLayout
    var horizontalSwipeConfiguration: HomeFeedHorizontalSwipeConfiguration? = nil
    var allowsPagination = true
    private struct PaginationSample: Equatable {
        let offset: Double
        let nearBottom: Bool
    }
    @ViewBuilder let feedContent: () -> FeedContent
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    Color.clear
                        .frame(height: 0)
                        .id(HomeFeedScrollAnchor.top)
                        .accessibilityHidden(true)
                    ZStack(alignment: .top) {
                        feedStateContent
                    }.clipped().padding(.top, 6).padding(.bottom, 18)
                }.padding(.trailing, trailingChromeClearance).background {
                    NativeFeedRefreshControlTrigger(
                        requestID: scrollActions.programmaticRefreshRequestID, action: viewModel.refreshFromUserPull
                    ).frame(width: 0, height: 0)
                }.background {
                    LowThresholdPullToRefreshBridge(
                        isEnabled: isPagerPageActive && !viewModel.isRefreshing && !viewModel.isUserRefreshing,
                        action: viewModel.refreshFromUserPull
                    ).frame(width: 0, height: 0)
                }.background { HomeNativeRefreshActionReader(store: nativeRefreshActionStore) }.background {
                    HomeScrollsToTopBehavior(isEnabled: isPagerPageActive).frame(width: 0, height: 0)
                }.background {
                    if let horizontalSwipeConfiguration {
                        HomeFeedHorizontalSwipeBridge(configuration: horizontalSwipeConfiguration)
                            .frame(width: 0, height: 0)
                    }
                }
            }.modifier(HomeFeedBottomSafeAreaPadding(isRegularWidth: horizontalSizeClass == .regular)).contentMargins(
                .top, 0, for: .scrollContent
            ).onGeometryChange(for: HomeFeedViewportGeometry.self) { proxy in
                let viewportSize = AdaptiveLayoutPolicy.gridViewportSize(for: proxy)
                return HomeFeedViewportGeometry(
                    safeWidth: viewportSize.width, viewportHeight: viewportSize.height,
                    trailingChromeClearance: AdaptiveLayoutPolicy.duoFoldedTrailingChromeClearance(for: proxy))
            } action: { geometry in
                var next = viewportState
                next.updateFeedContainerWidth(geometry.safeWidth)
                _ = next.updateViewportHeight(geometry.viewportHeight)
                if next != viewportState { viewportState = next }
                if abs(trailingChromeClearance - geometry.trailingChromeClearance) > 0.5 {
                    trailingChromeClearance = geometry.trailingChromeClearance
                }
            }.refreshable(action: viewModel.refreshFromUserPull).onScrollGeometryChange(for: HomeTitleScrollSample.self)
            { geometry in
                let sum = geometry.contentOffset.y + geometry.contentInsets.top
                return HomeTitleScrollSample.quantized(sum: sum, insetsTop: geometry.contentInsets.top)
            } action: { _, sample in
                if isAtTop != sample.isAtTop {
                    isAtTop = sample.isAtTop
                    scrollActions.isAtTop = sample.isAtTop
                }
                if isPagerPageActive, sample.sum > 24 { viewModel.markColdStartScrollInteractionIfNeeded() }
                if isPagerPageActive {
                    chromeTitleState?.update(
                        scrollSum: sample.sum, insetsTop: sample.insetsTop,
                        isRefreshing: viewModel.isRefreshing || viewModel.isUserRefreshing)
                }
            }.onScrollPhaseChange { _, phase in
                paginationGate.setUserMotion(isPagerPageActive && allowsPagination
                    && (phase == .interacting || phase == .decelerating))
            }.onScrollGeometryChange(for: PaginationSample.self) { geometry in
                let offset = Double(geometry.contentOffset.y + geometry.contentInsets.top)
                let remaining = geometry.contentSize.height + geometry.contentInsets.bottom
                    - geometry.contentOffset.y - geometry.containerSize.height
                return PaginationSample(offset: (offset / 8).rounded(.down) * 8,
                    nearBottom: remaining <= max(144, geometry.containerSize.height * 0.6))
            } action: { _, sample in
                let enabled = isPagerPageActive && allowsPagination && !viewModel.isRefreshing
                    && !viewModel.isUserRefreshing && !viewModel.state.isLoading
                    && viewModel.loadMoreErrorMessage == nil
                guard paginationGate.observe(offset: sample.offset, nearBottom: sample.nearBottom, enabled: enabled),
                    let tail = viewModel.videos.last else { return }
                viewModel.triggerLoadMore(current: tail)
            }.onChange(of: isPagerPageActive && allowsPagination) { _, enabled in
                paginationGate.reset()
                if !enabled { viewModel.cancelPagination() }
            }.onDisappear {
                paginationGate.reset()
                viewModel.cancelPagination()
            }.onChange(of: rootTabScrollRequest) { _, request in
                guard request != nil, isPagerPageActive else { return }
                if isAtTop {
                    if !viewModel.isRefreshing, !viewModel.isUserRefreshing {
                        scrollActions.requestProgrammaticRefresh()
                    }
                } else {
                    scrollActions.requestScrollToTop()
                }
            }.scrollBounceBehavior(.always, axes: .vertical).duoCoverFullWidthContainer().defersRemoteImageLoadsDuringFastScroll().oledPureBlackBackground(
                fallback: layout.homeFeedBackground
            ).nativeTopScrollEdgeEffect(hidesRootNavigationTitle: false).environment(
                \.prefersSoftTopScrollEdgeEffect, true
            ).animation(
                reduceMotion ? nil : .smooth(duration: 0.24), value: layout
            ).overlay {
                if case .failed(let message) = emptyStatePresentation {
                    ContentUnavailableView {
                        Label("加载失败", systemImage: "wifi.exclamationmark")
                    } description: {
                        Text(message)
                    } actions: {
                        Button {
                            Haptics.light()
                            Task { await viewModel.refresh() }
                        } label: {
                            Label("重新加载", systemImage: "arrow.clockwise").padding(.horizontal, 12).frame(minHeight: 36)
                        }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).tint(appTintFillColor)
                            .frame(minHeight: 44)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity).padding(.horizontal, 24)
                }
            }.onAppear {
                scrollActions.isAtTop = isAtTop
            }.onChange(of: scrollActions.topScrollRequestID) { _, _ in
                chromeTitleState?.reset()
                guard !isAtTop else { return }
                if reduceMotion || !scrollActions.topScrollRequestIsAnimated {
                    proxy.scrollTo(HomeFeedScrollAnchor.top, anchor: .top)
                } else {
                    withAnimation(.smooth(duration: 0.34)) { proxy.scrollTo(HomeFeedScrollAnchor.top, anchor: .top) }
                }
            }.transaction { transaction in
                if reduceMotion {
                    transaction.animation = nil
                    transaction.disablesAnimations = true
                }
            }.modifier(HomeRecommendationDialogHostModifier())
        }
    }
    private var emptyStatePresentation: HomeFeedEmptyStatePresentation {
        HomeFeedEmptyStatePresentation.resolve(videoCount: viewModel.videos.count, state: viewModel.state)
    }
    @ViewBuilder private var feedStateContent: some View {
        VStack(spacing: 6) {
            switch emptyStatePresentation {
            case .content:
                feedContent()
            case .empty:
                ContentUnavailableView {
                    Label("暂无内容", systemImage: "play.rectangle")
                } description: {
                    Text("下拉刷新或切换频道再试。")
                } actions: {
                    Button {
                        Haptics.light()
                        Task { await viewModel.refresh() }
                    } label: {
                        Label("重新加载", systemImage: "arrow.clockwise").padding(.horizontal, 12).frame(minHeight: 36)
                    }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).tint(appTintFillColor)
                        .frame(minHeight: 44)
                }.frame(maxWidth: .infinity).padding(.top, 96)
            case .failed:
                Color.clear.frame(height: 1).accessibilityHidden(true)
            }
        }
    }
}

private struct HomeScrollsToTopBehavior: UIViewRepresentable {
    let isEnabled: Bool
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        return view
    }
    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.apply(isEnabled: isEnabled, to: view)
    }
    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) {
        coordinator.reset(view: view)
    }
    @MainActor final class Coordinator {
        private var lastAppliedIsEnabled: Bool?
        private weak var lastScrollView: UIScrollView?
        func apply(isEnabled: Bool, to view: UIView) {
            if let scrollView = view.enclosingScrollView {
                guard lastScrollView !== scrollView || lastAppliedIsEnabled != isEnabled else { return }
                scrollView.scrollsToTop = isEnabled
                lastScrollView = scrollView
                lastAppliedIsEnabled = isEnabled
                return
            }
            guard lastAppliedIsEnabled != isEnabled else { return }
            lastAppliedIsEnabled = isEnabled
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let scrollView = view?.enclosingScrollView else { return }
                let target = self.lastAppliedIsEnabled ?? isEnabled
                scrollView.scrollsToTop = target
                self.lastScrollView = scrollView
            }
        }
        func reset(view: UIView) {
            (view.enclosingScrollView ?? lastScrollView)?.scrollsToTop = true
            lastScrollView = nil
            lastAppliedIsEnabled = nil
        }
    }
}

private struct HomeNativeRefreshActionReader: View {
    @Environment(\.refresh) private var refreshAction
    let store: HomeNativeRefreshActionStore
    var body: some View {
        Color.clear.frame(width: 0, height: 0).task { store.action = refreshAction }.onDisappear { store.action = nil }
    }
}

struct NativeFeedRefreshControlTrigger: UIViewRepresentable {
    let requestID: Int
    let action: @MainActor () async -> Void
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        return view
    }
    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.update(requestID: requestID, sourceView: view, action: action)
    }
    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) { coordinator.cancel() }
    @MainActor final class Coordinator {
        private var lastRequestID = 0
        private var refreshTask: Task<Void, Never>?
        func update(requestID: Int, sourceView: UIView, action: @escaping @MainActor () async -> Void) {
            guard requestID != lastRequestID else { return }
            lastRequestID = requestID
            guard requestID > 0, refreshTask == nil else { return }
            refreshTask = Task { @MainActor [weak self, weak sourceView] in
                defer { self?.refreshTask = nil }
                guard let sourceView, let scrollView = await self?.findScrollView(from: sourceView),
                    let refreshControl = scrollView.refreshControl, !refreshControl.isRefreshing
                else { return }
                let restingTopOffsetY = -scrollView.adjustedContentInset.top
                refreshControl.beginRefreshing()
                scrollView.layoutIfNeeded()
                let targetOffset = CGPoint(
                    x: scrollView.contentOffset.x,
                    y: HomeNativeRefreshLayout.targetOffsetY(restingTopOffsetY: restingTopOffsetY))
                scrollView.setContentOffset(targetOffset, animated: true)
                try? await Task.sleep(for: .milliseconds(320))
                guard !Task.isCancelled else {
                    refreshControl.endRefreshing()
                    return
                }
                await action()
                refreshControl.endRefreshing()
            }
        }
        func cancel() {
            refreshTask?.cancel()
            refreshTask = nil
        }
        private func findScrollView(from sourceView: UIView) async -> UIScrollView? {
            for _ in 0..<8 {
                if let scrollView = sourceView.enclosingScrollView { return scrollView }
                try? await Task.sleep(for: .milliseconds(40))
            }
            return nil
        }
    }
}

nonisolated enum LowThresholdPullToRefreshPolicy {
    /// Rubber-banded top overscroll (pt) needed to trigger refresh early (~half of UIKit's ~125pt default).
    static let triggerOverscrollDistance: CGFloat = 52
    /// Minimum downward vertical finger translation (pt) required for an intentional pull gesture.
    static let minimumDragDownTranslation: CGFloat = 42
    /// Maximum horizontal-to-vertical ratio so diagonal/horizontal tab-switch swipes are never hijacked.
    static let maximumHorizontalRatio: CGFloat = 0.65

    static func shouldArm(
        topOverscroll: CGFloat,
        verticalTranslation: CGFloat,
        horizontalTranslation: CGFloat,
        isAlreadyRefreshing: Bool
    ) -> Bool {
        guard !isAlreadyRefreshing,
            topOverscroll.isFinite, verticalTranslation.isFinite, horizontalTranslation.isFinite,
            topOverscroll >= triggerOverscrollDistance,
            verticalTranslation >= minimumDragDownTranslation
        else { return false }
        return abs(horizontalTranslation) <= verticalTranslation * maximumHorizontalRatio
    }

    static func shouldTrigger(
        topOverscroll: CGFloat,
        verticalTranslation: CGFloat,
        horizontalTranslation: CGFloat,
        isAlreadyRefreshing: Bool
    ) -> Bool {
        shouldArm(
            topOverscroll: topOverscroll,
            verticalTranslation: verticalTranslation,
            horizontalTranslation: horizontalTranslation,
            isAlreadyRefreshing: isAlreadyRefreshing)
    }
}

extension View {
    func lowThresholdPullToRefresh(
        isEnabled: Bool = true,
        action: @escaping @MainActor () async -> Void
    ) -> some View {
        background {
            LowThresholdPullToRefreshBridge(isEnabled: isEnabled, action: action)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

struct LowThresholdPullToRefreshBridge: UIViewRepresentable {
    let isEnabled: Bool
    let action: @MainActor () async -> Void

    func makeCoordinator() -> Coordinator { Coordinator(isEnabled: isEnabled, action: action) }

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
        context.coordinator.update(isEnabled: isEnabled, action: action, sourceView: uiView)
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

    @MainActor final class Coordinator: NSObject {
        private var isEnabled: Bool
        private var action: @MainActor () async -> Void
        private weak var attachedScrollView: UIScrollView?
        private weak var activeRefreshControl: UIRefreshControl?
        private var attachRetryTask: Task<Void, Never>?
        private var refreshTask: Task<Void, Never>?
        private var didTriggerForCurrentDrag = false

        init(isEnabled: Bool, action: @escaping @MainActor () async -> Void) {
            self.isEnabled = isEnabled
            self.action = action
        }

        func update(isEnabled: Bool, action: @escaping @MainActor () async -> Void, sourceView: UIView) {
            self.isEnabled = isEnabled
            self.action = action
            attachIfNeeded(from: sourceView)
        }

        func attachIfNeeded(from sourceView: UIView) {
            if let existing = attachedScrollView, existing.window != nil, existing.refreshControl != nil {
                return
            }
            guard sourceView.window != nil else { return }
            if let scrollView = findScrollView(from: sourceView) {
                attach(to: scrollView)
                if scrollView.refreshControl != nil {
                    attachRetryTask?.cancel()
                    attachRetryTask = nil
                    return
                }
            }
            scheduleAttachRetry(from: sourceView)
        }

        func detach() {
            attachRetryTask?.cancel()
            attachRetryTask = nil
            refreshTask?.cancel()
            refreshTask = nil
            activeRefreshControl?.endRefreshing()
            activeRefreshControl = nil
            attachedScrollView?.panGestureRecognizer.removeTarget(self, action: #selector(handlePan(_:)))
            attachedScrollView = nil
            didTriggerForCurrentDrag = false
        }

        private func scheduleAttachRetry(from sourceView: UIView) {
            guard attachRetryTask == nil else { return }
            attachRetryTask = Task { @MainActor [weak self, weak sourceView] in
                defer { self?.attachRetryTask = nil }
                for _ in 0..<6 {
                    try? await Task.sleep(for: .milliseconds(60))
                    guard !Task.isCancelled, let self, let sourceView, sourceView.window != nil else { return }
                    if let scrollView = self.findScrollView(from: sourceView) {
                        self.attach(to: scrollView)
                        if scrollView.refreshControl != nil { return }
                    }
                }
            }
        }

        private func attach(to scrollView: UIScrollView) {
            guard scrollView !== attachedScrollView else { return }
            attachedScrollView?.panGestureRecognizer.removeTarget(self, action: #selector(handlePan(_:)))
            attachedScrollView = scrollView
            scrollView.panGestureRecognizer.addTarget(self, action: #selector(handlePan(_:)))
        }

        @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
            guard let scrollView = attachedScrollView else { return }
            switch gesture.state {
            case .began:
                didTriggerForCurrentDrag = false
            case .changed:
                evaluatePull(in: scrollView)
            case .ended, .cancelled, .failed:
                didTriggerForCurrentDrag = false
            default:
                break
            }
        }

        private func evaluatePull(in scrollView: UIScrollView) {
            let panState = scrollView.panGestureRecognizer.state
            guard panState == .began || panState == .changed else {
                didTriggerForCurrentDrag = false
                return
            }
            guard isEnabled, !didTriggerForCurrentDrag, refreshTask == nil,
                let refreshControl = scrollView.refreshControl
            else { return }
            let topOverscroll = -(scrollView.contentOffset.y + scrollView.adjustedContentInset.top)
            guard topOverscroll >= LowThresholdPullToRefreshPolicy.triggerOverscrollDistance else { return }
            let translation = scrollView.panGestureRecognizer.translation(in: scrollView)
            guard LowThresholdPullToRefreshPolicy.shouldTrigger(
                topOverscroll: topOverscroll,
                verticalTranslation: translation.y,
                horizontalTranslation: translation.x,
                isAlreadyRefreshing: refreshControl.isRefreshing || refreshTask != nil)
            else { return }

            didTriggerForCurrentDrag = true
            Haptics.light()
            activeRefreshControl = refreshControl
            refreshControl.beginRefreshing()
            let refreshAction = action
            refreshTask = Task { @MainActor [weak self, weak refreshControl] in
                defer {
                    refreshControl?.endRefreshing()
                    if self?.activeRefreshControl === refreshControl { self?.activeRefreshControl = nil }
                    self?.refreshTask = nil
                }
                await refreshAction()
            }
        }

        private func findScrollView(from sourceView: UIView) -> UIScrollView? {
            if let direct = sourceView.enclosingScrollView { return direct }
            var ancestor = sourceView.superview
            var steps = 0
            var fallback: UIScrollView?
            while let view = ancestor, steps < 12 {
                if let withRefresh = descendantScrollView(in: view, requiringRefreshControl: true) {
                    return withRefresh
                }
                if fallback == nil {
                    fallback = descendantScrollView(in: view, requiringRefreshControl: false)
                }
                if view.next is UIViewController { break }
                ancestor = view.superview
                steps += 1
            }
            return fallback
        }

        private func descendantScrollView(in root: UIView, requiringRefreshControl: Bool) -> UIScrollView? {
            guard !root.isHidden, root.alpha > 0.01 else { return nil }
            if let scrollView = root as? UIScrollView {
                if requiringRefreshControl {
                    if scrollView.refreshControl != nil { return scrollView }
                } else if scrollView is UICollectionView || isVerticalScrollCandidate(scrollView) {
                    return scrollView
                }
            }
            for child in root.subviews {
                if let found = descendantScrollView(in: child, requiringRefreshControl: requiringRefreshControl) {
                    return found
                }
            }
            return nil
        }

        private func isVerticalScrollCandidate(_ scrollView: UIScrollView) -> Bool {
            if scrollView.alwaysBounceVertical || scrollView.refreshControl != nil { return true }
            if scrollView.alwaysBounceHorizontal && !scrollView.alwaysBounceVertical { return false }
            return scrollView.contentSize.height > scrollView.bounds.height + 1
                || scrollView.contentSize.width <= scrollView.bounds.width + 1
        }
    }
}

private struct HomeFeedBottomSafeAreaPadding: ViewModifier {
    let isRegularWidth: Bool
    @AppStorage(HomePadRefreshButtonPlacement.storageKey) private var padRefreshButtonPlacement: HomePadRefreshButtonPlacement = .defaultValue
    @ViewBuilder func body(content: Content) -> some View {
        if isRegularWidth {
            content.safeAreaPadding(
                .bottom,
                HomeFloatingRefreshPolicy.showsFloatingRefreshButton(
                    userInterfaceIdiom: UIDevice.current.userInterfaceIdiom,
                    placement: padRefreshButtonPlacement) ? 84 : 20)
        } else {
            content.rootFloatingTabBarContentPadding()
        }
    }
}

extension UIView {
    fileprivate var enclosingScrollView: UIScrollView? {
        var current = superview
        while let view = current {
            if let scrollView = view as? UIScrollView { return scrollView }
            current = view.superview
        }
        return nil
    }
}
