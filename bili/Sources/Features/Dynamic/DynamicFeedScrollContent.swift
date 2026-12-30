import SwiftUI
import UIKit

nonisolated enum DynamicFeedLayoutGeometry {
    nonisolated struct Metrics: Equatable, Sendable {
        let horizontalInset, contentWidth: CGFloat
        let columnCount: Int
    }
    static func effectiveColumnCount(rawColumns: Int, dynamicTypeSize: DynamicTypeSize) -> Int {
        effectiveColumnCount(rawColumns: rawColumns, isAccessibilitySize: dynamicTypeSize.isAccessibilitySize)
    }
    static func effectiveColumnCount(rawColumns: Int, isAccessibilitySize: Bool) -> Int {
        isAccessibilitySize ? 1 : max(1, rawColumns)
    }
    static func resolve(
        containerSize: CGSize, horizontalSizeClass: UserInterfaceSizeClass?, layoutMode: DynamicFeedLayoutMode,
        padGridColumnDensity: PadGridColumnDensity = .defaultValue,
        userInterfaceIdiom: UIUserInterfaceIdiom = .unspecified
    ) -> Metrics {
        if userInterfaceIdiom == .pad {
            let inset = containerSize.width >= 600
                ? DynamicFollowingRailLayoutPolicy.regularFeedInset
                : DynamicFollowingRailLayoutPolicy.compactFeedInset
            let contentWidth = AdaptiveLayoutPolicy.centeredContentWidth(
                containerWidth: containerSize.width,
                maxContentWidth: layoutMode.usesMultiColumnFeed
                    ? AdaptiveLayoutPolicy.multiColumnFeedMaxWidth : AdaptiveLayoutPolicy.readingColumnMaxWidth,
                horizontalInset: inset)
            let rawColumns = AdaptiveLayoutPolicy.dynamicWaterfallColumnCount(
                containerWidth: containerSize.width, containerHeight: containerSize.height,
                horizontalSizeClass: horizontalSizeClass, horizontalInset: inset,
                columnSpacing: DynamicFollowingRailLayoutPolicy.feedColumnSpacing,
                padGridColumnDensity: padGridColumnDensity, userInterfaceIdiom: .pad)
            let spacing = DynamicFollowingRailLayoutPolicy.feedColumnSpacing
            let cap = max(1, Int((contentWidth + spacing)
                / (DynamicFollowingRailLayoutPolicy.minimumReadableCardWidth + spacing)))
            return Metrics(horizontalInset: inset, contentWidth: contentWidth,
                columnCount: layoutMode.usesMultiColumnFeed ? max(1, min(rawColumns, cap)) : 1)
        }
        let baseHorizontalInset = AdaptiveLayoutPolicy.horizontalInset(
            for: containerSize.width, horizontalSizeClass: horizontalSizeClass, containerHeight: containerSize.height,
            adaptiveEnabled: true)
        let usesRegularMultiColumn = layoutMode.usesMultiColumnFeed && horizontalSizeClass == .regular
        let isPadGrid = usesRegularMultiColumn && userInterfaceIdiom == .pad
        let horizontalInset =
            usesRegularMultiColumn
            ? max(baseHorizontalInset, min(max(containerSize.width * 0.06, 28), 56))
            : baseHorizontalInset
        let maxWidth =
            layoutMode.usesMultiColumnFeed
            ? (usesRegularMultiColumn && !isPadGrid
                ? min(AdaptiveLayoutPolicy.multiColumnFeedMaxWidth, 920)
                : AdaptiveLayoutPolicy.multiColumnFeedMaxWidth)
            : AdaptiveLayoutPolicy.readingColumnMaxWidth
        let contentWidth = AdaptiveLayoutPolicy.centeredContentWidth(
            containerWidth: containerSize.width, maxContentWidth: maxWidth, horizontalInset: horizontalInset)
        let rawColumnCount = AdaptiveLayoutPolicy.dynamicWaterfallColumnCount(
            containerWidth: containerSize.width, containerHeight: containerSize.height,
            horizontalSizeClass: horizontalSizeClass, horizontalInset: horizontalInset, columnSpacing: 12,
            padGridColumnDensity: padGridColumnDensity, userInterfaceIdiom: userInterfaceIdiom)
        // Count only the actual feed width after the sidebar and content margins.
        // Text-heavy cards need more space than video thumbnails to remain readable.
        let readableCap = max(2, Int((contentWidth + 12) / 202))
        let columnCount = isPadGrid ? min(rawColumnCount, readableCap)
            : (usesRegularMultiColumn ? min(rawColumnCount, 2) : rawColumnCount)
        return Metrics(horizontalInset: horizontalInset, contentWidth: contentWidth, columnCount: columnCount)
    }
}

struct DynamicInitialFeedContent: View {
    let isLoggedIn: Bool
    var layoutMode: DynamicFeedLayoutMode = LibraryStore.defaultDynamicFeedLayoutMode
    var body: some View {
        Group {
            if isLoggedIn { DynamicFeedSkeletonScrollContent(layoutMode: layoutMode) } else { DynamicLoginEmptyState() }
        }.rootFloatingTabBarContentPadding().background(
            layoutMode.usesMultiColumnFeed ? Color(.systemGroupedBackground) : Color(.systemBackground))
    }
}

struct DynamicFeedScreenContent: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.padGridColumnDensity) private var padGridColumnDensity
    let api: BiliAPIClient
    let viewModel: DynamicViewModel
    let followingListStore: DynamicFollowingListStore?
    let isLoggedIn: Bool
    var isAllFeedSelected = true
    var layoutMode: DynamicFeedLayoutMode = LibraryStore.defaultDynamicFeedLayoutMode
    var selectedUP: VideoOwner?
    var onChooseUP: (() -> Void)?
    var onFilterByUP: ((VideoOwner) -> Void)? = nil
    var onClearSelectedUP: (() -> Void)? = nil
    var titleState: FeedChromeTitleState?
    var body: some View {
        GeometryReader { proxy in
            let safeSize = AdaptiveLayoutPolicy.gridViewportSize(for: proxy)
            let trailingChromeClearance = AdaptiveLayoutPolicy.duoFoldedTrailingChromeClearance(for: proxy)
            let usesSidebar =
                isLoggedIn && followingListStore != nil
                && DynamicFollowingRailLayoutPolicy.usesSidebar(
                    containerWidth: safeSize.width,
                    horizontalSizeClass: horizontalSizeClass,
                    userInterfaceIdiom: UIDevice.current.userInterfaceIdiom,
                    isAccessibilitySize: dynamicTypeSize.isAccessibilitySize)
            let sidebarWidth = DynamicFollowingRailLayoutPolicy.sidebarWidth(
                isAccessibilitySize: dynamicTypeSize.isAccessibilitySize)
            let feedSize = DynamicFollowingRailLayoutPolicy.feedContainerSize(
                totalSize: safeSize, usesSidebar: usesSidebar, sidebarWidth: sidebarWidth)
            let metrics = DynamicFeedLayoutGeometry.resolve(
                containerSize: feedSize, horizontalSizeClass: horizontalSizeClass, layoutMode: layoutMode,
                padGridColumnDensity: padGridColumnDensity, userInterfaceIdiom: UIDevice.current.userInterfaceIdiom)
            HStack(spacing: 0) {
                if usesSidebar, let followingListStore {
                    DynamicFollowingSidebar(
                        store: followingListStore,
                        selectedUPMID: selectedUP?.mid,
                        isAllSelected: isAllFeedSelected,
                        layoutMode: layoutMode,
                        onSelectAll: { onClearSelectedUP?() },
                        onSelectUP: { onFilterByUP?($0) },
                        onSearchUP: onChooseUP
                    )
                    .frame(width: sidebarWidth)
                    Divider()
                }
                DynamicFeedScrollContent(
                    api: api, viewModel: viewModel, followingListStore: followingListStore,
                    showsInlineFollowingBar: !usesSidebar, isLoggedIn: isLoggedIn,
                    isAllFeedSelected: isAllFeedSelected, contentWidth: metrics.contentWidth,
                    horizontalInset: metrics.horizontalInset,
                    trailingChromeClearance: trailingChromeClearance, layoutMode: layoutMode,
                    waterfallColumnCount: metrics.columnCount, selectedUP: selectedUP, onChooseUP: onChooseUP,
                    onFilterByUP: onFilterByUP, onClearSelectedUP: onClearSelectedUP,
                    showsInlineSelectedUPHeader: false,
                    titleState: titleState
                )
            }
        }.duoCoverFullWidthContainer().background(
            layoutMode.usesMultiColumnFeed ? Color(.systemGroupedBackground) : Color(.systemBackground))
    }
}

struct DynamicFeedScrollContent: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.isPagerPageActive) private var isPagerPageActive
    @Environment(\.isPagerPagePrepared) private var isPagerPagePrepared
    @Environment(\.videoCoverAspectRatio) private var videoCoverAspectRatio
    @State private var refreshRequestID = 0
    @State private var adaptiveAnchor = DynamicIPadVisibleAnchor()
    let api: BiliAPIClient
    @ObservedObject var viewModel: DynamicViewModel
    var followingListStore: DynamicFollowingListStore? = nil
    var showsInlineFollowingBar = true
    let isLoggedIn: Bool
    var isAllFeedSelected = true
    let contentWidth, horizontalInset: CGFloat
    var trailingChromeClearance: CGFloat = 0
    var layoutMode: DynamicFeedLayoutMode = LibraryStore.defaultDynamicFeedLayoutMode
    var waterfallColumnCount: Int = 2
    var selectedUP: VideoOwner?
    var onChooseUP: (() -> Void)?
    var onFilterByUP: ((VideoOwner) -> Void)? = nil
    var onClearSelectedUP: (() -> Void)? = nil
    var showsInlineSelectedUPHeader = false
    var enablesLegacyAuthorSwipe = true
    var allowsIPadAuthorSwipe = false
    var titleState: FeedChromeTitleState?
    var body: some View {
        let effectiveColumnCount = DynamicFeedLayoutGeometry.effectiveColumnCount(
            rawColumns: waterfallColumnCount, dynamicTypeSize: dynamicTypeSize)
        let coverPrefetchProfile = DynamicCoverPrefetchProfile(
            layoutMode: layoutMode, contentWidth: contentWidth, columnCount: effectiveColumnCount,
            displayScale: displayScale, videoCoverAspectRatio: videoCoverAspectRatio,
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize)
        let anchorLayout = DynamicIPadAnchorLayout(
            model: ObjectIdentifier(viewModel), mode: layoutMode,
            width: Int(contentWidth.rounded()), columns: effectiveColumnCount)
        let reportAnchor = makeAnchorReporter(for: anchorLayout)
        ScrollViewReader { scrollProxy in
            feedScrollView(
                effectiveColumnCount: effectiveColumnCount,
                coverPrefetchProfile: coverPrefetchProfile,
                reportAnchor: reportAnchor
            )
            .task(id: anchorLayout) {
                await settleAdaptiveAnchor(for: anchorLayout, scrollProxy: scrollProxy)
            }
        }
    }
    private func makeAnchorReporter(
        for anchorLayout: DynamicIPadAnchorLayout
    ) -> (@MainActor (String, Bool) -> Void)? {
        guard UIDevice.current.userInterfaceIdiom == .pad else { return nil }
        let anchor = adaptiveAnchor
        return { id, visible in
            anchor.update(id: id, visible: visible, layout: anchorLayout)
        }
    }
    private func feedScrollView(
        effectiveColumnCount: Int,
        coverPrefetchProfile: DynamicCoverPrefetchProfile,
        reportAnchor: (@MainActor (String, Bool) -> Void)?
    ) -> some View {
        ScrollView {
            VStack(spacing: 0) {
                DynamicFeedBodyContent(
                    api: api, viewModel: viewModel, followingListStore: followingListStore,
                    showsInlineFollowingBar: showsInlineFollowingBar, isLoggedIn: isLoggedIn,
                    isAllFeedSelected: isAllFeedSelected, contentWidth: contentWidth, layoutMode: layoutMode,
                    waterfallColumnCount: effectiveColumnCount, selectedUP: selectedUP, onChooseUP: onChooseUP,
                    onFilterByUP: onFilterByUP, onClearSelectedUP: onClearSelectedUP,
                    showsInlineSelectedUPHeader: showsInlineSelectedUPHeader
                ).adaptiveCenteredFeedContainer(
                    maxWidth: nil, fixedWidth: contentWidth, horizontalInset: horizontalInset,
                    trailingChromeClearance: trailingChromeClearance
                ).padding(.bottom, 18)
            }.environment(\.dynamicIPadAnchorVisibility, reportAnchor)
            .background {
                NativeFeedRefreshControlTrigger(requestID: refreshRequestID, action: refreshFromNativePull).frame(
                    width: 0, height: 0)
            }.background {
                LowThresholdPullToRefreshBridge(
                    isEnabled: isPagerPageActive && isLoggedIn && !viewModel.isRefreshing,
                    action: refreshFromNativePull
                ).frame(width: 0, height: 0)
            }.background {
                PagerScrollsToTopBehavior(isEnabled: isPagerPageActive).frame(width: 0, height: 0)
            }.background {
                if enablesLegacyAuthorSwipe,
                    let authorSwipeConfiguration = DynamicFollowingHorizontalSwipeConfiguration.makeIfSupported(
                        viewModel: viewModel,
                        followingListStore: followingListStore,
                        isLoggedIn: isLoggedIn,
                        isAllFeedSelected: isAllFeedSelected,
                        selectedUP: selectedUP,
                        onFilterByUP: onFilterByUP,
                        onClearSelectedUP: onClearSelectedUP,
                        allowsIPadAuthorSwipe: allowsIPadAuthorSwipe)
                {
                    DynamicFollowingHorizontalSwipeBridge(configuration: authorSwipeConfiguration)
                        .frame(width: 0, height: 0)
                }
            }
        }.modifier(DynamicAdaptiveBottomPadding(isRegularWidth: horizontalSizeClass == .regular)).environment(
            \.dynamicArticleFeedContext, viewModel.feedKind == .article
        ).modifier(
            DynamicFeedScrollRestoration(
                viewModel: viewModel, canRefresh: isLoggedIn && !viewModel.isRefreshing,
                isRefreshing: viewModel.isRefreshing, titleState: titleState,
                hasSelectedUP: selectedUP != nil, isActive: isPagerPageActive, refresh: { refreshRequestID &+= 1 })
        ).contentMargins(.top, 0, for: .scrollContent).scrollBounceBehavior(.always, axes: .vertical)
            .duoCoverFullWidthContainer().defersRemoteImageLoadsDuringFastScroll().oledPureBlackBackground(
                fallback: layoutMode == .list ? Color(.systemBackground) : Color(.systemGroupedBackground)
            ).nativeTopScrollEdgeEffect(hidesRootNavigationTitle: false).task(id: coverPrefetchProfile) {
                viewModel.updateCoverPrefetchProfile(coverPrefetchProfile)
            }.task(
                id: DynamicFeedLoadIdentity(
                    model: ObjectIdentifier(viewModel), isLoggedIn: isLoggedIn, isPrepared: isPagerPagePrepared)
            ) {
                guard isPagerPagePrepared else { return }
                viewModel.setPageActive(isPagerPageActive)
                if isLoggedIn { followingListStore?.triggerLoadInitialIfNeeded() }
                await viewModel.loadInitial()
                guard !Task.isCancelled else { return }
                if isLoggedIn {
                    followingListStore?.observeDynamicItems(
                        viewModel.items, forHostMID: viewModel.query.hostMID, reordersIfUnreadChanged: false)
                }
            }.onAppear {
                viewModel.setPageActive(isPagerPageActive)
            }.onDisappear {
                viewModel.setPageActive(false)
            }.onChange(of: isPagerPageActive) { _, isActive in
                viewModel.setPageActive(isActive)
                guard isActive, isPagerPagePrepared, viewModel.shouldResumeInitialLoadOnActivation else { return }
                Task { @MainActor in
                    guard !Task.isCancelled else { return }
                    if isLoggedIn { followingListStore?.triggerLoadInitialIfNeeded() }
                    await viewModel.loadInitial()
                    guard !Task.isCancelled, isLoggedIn else { return }
                    followingListStore?.observeDynamicItems(
                        viewModel.items, forHostMID: viewModel.query.hostMID, reordersIfUnreadChanged: false)
                }
            }.onChange(of: viewModel.itemsRevision) { _, _ in
                guard isLoggedIn, !viewModel.isRefreshing else { return }
                followingListStore?.observeDynamicItems(
                    viewModel.items, forHostMID: viewModel.query.hostMID, reordersIfUnreadChanged: false)
            }.refreshable(action: refreshFromNativePull).overlay {
                DynamicFeedErrorOverlay(viewModel: viewModel, isLoggedIn: isLoggedIn)
            }.transaction { transaction in
                if reduceMotion {
                    transaction.animation = nil
                    transaction.disablesAnimations = true
                }
            }
    }
    private func settleAdaptiveAnchor(
        for anchorLayout: DynamicIPadAnchorLayout, scrollProxy: ScrollViewProxy
    ) async {
        guard UIDevice.current.userInterfaceIdiom == .pad else { return }
        // Resize can produce many intermediate layouts. Preserve the initial ID until
        // the resize settles instead of chasing intermediate visible cells.
        guard let candidate = adaptiveAnchor.beginLayout(
            anchorLayout, orderedIDs: viewModel.cells.map(\.id)) else { return }
        do { try await Task.sleep(for: .milliseconds(140)) } catch { return }
        guard !Task.isCancelled, adaptiveAnchor.pending(layout: anchorLayout) == candidate,
            viewModel.cells.contains(where: { $0.id == candidate }) else {
            adaptiveAnchor.finish(layout: anchorLayout)
            return
        }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { scrollProxy.scrollTo(candidate, anchor: .top) }
        adaptiveAnchor.finish(layout: anchorLayout)
    }
    private func refreshFromNativePull() async {
        guard isLoggedIn, !viewModel.isRefreshing else { return }
        await Self.performPullRefresh(viewModel: viewModel, followingListStore: followingListStore)
    }

    static func performPullRefresh(
        viewModel: DynamicViewModel, followingListStore: DynamicFollowingListStore?
    ) async {
        if let followingListStore {
            await followingListStore.performCoordinatedPullRefresh(
                feedRefresh: { await viewModel.refresh() },
                readItems: { viewModel.items },
                hostMID: viewModel.query.hostMID)
        } else {
            await viewModel.refresh()
        }
    }
}

struct DynamicSelectedUPHeaderBar: View {
    @Environment(\.appThemeTintColor) private var appTintColor
    @Environment(\.appThemeSoftBadgeTextColor) private var softBadgeTextColor
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let owner: VideoOwner
    let onChooseUP: () -> Void
    var onClearSelectedUP: (() -> Void)? = nil
    var body: some View {
        let isAX = dynamicTypeSize.isAccessibilitySize
        let cardShape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        Group {
            if isAX {
                VStack(alignment: .leading, spacing: 8) {
                    selectedUPLabel
                    selectedUPActionControls
                }
            } else {
                HStack(spacing: 8) {
                    selectedUPLabel
                    Spacer(minLength: 8)
                    selectedUPActionControls
                }
            }
        }.padding(.horizontal, 12).padding(.vertical, isAX ? 10 : 4).frame(minHeight: 44).background(
            Color(.secondarySystemFill), in: cardShape
        ).overlay {
            cardShape.strokeBorder(
                Color(.separator).opacity(colorSchemeContrast == .increased ? 0.5 : 0.20),
                lineWidth: colorSchemeContrast == .increased ? 1 : 0.5)
        }
    }
    private var selectedUPLabel: some View {
        HStack(spacing: 5) {
            Text("正在查看：").foregroundStyle(.secondary)
            Text(owner.name).fontWeight(.semibold).foregroundStyle(softBadgeTextColor)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
        }.font(.subheadline)
    }
    private var selectedUPActionControls: some View {
        HStack(spacing: 6) {
            Button {
                Haptics.light()
                onChooseUP()
            } label: {
                HStack(spacing: 4) {
                    Text("更换")
                    Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).accessibilityHidden(true)
                }.font(.footnote.weight(.semibold)).foregroundStyle(.primary).padding(.horizontal, 10)
                    .frame(minHeight: 36).background(Color(.secondarySystemGroupedBackground), in: Capsule())
                    .padding(.vertical, 4).contentShape(Rectangle())
            }.buttonStyle(.plain).frame(minHeight: 44).accessibilityLabel("更换 UP 主")
                .accessibilityIdentifier("dynamic.up.change")
            if let onClearSelectedUP {
                Button {
                    Haptics.light()
                    onClearSelectedUP()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "xmark").font(.caption2.weight(.bold)).accessibilityHidden(true)
                        Text("全部")
                    }.font(.footnote.weight(.semibold)).foregroundStyle(softBadgeTextColor).padding(.horizontal, 10)
                        .frame(minHeight: 36).background(appTintColor.opacity(0.12), in: Capsule())
                        .padding(.vertical, 4).contentShape(Rectangle())
                }.buttonStyle(.plain).frame(minHeight: 44).accessibilityLabel("返回全部动态")
                    .accessibilityIdentifier("dynamic.up.clearFilter")
            }
        }
    }
}

private struct DynamicFeedBodyContent: View {
    let api: BiliAPIClient
    @ObservedObject var viewModel: DynamicViewModel
    let followingListStore: DynamicFollowingListStore?
    let showsInlineFollowingBar: Bool
    let isLoggedIn: Bool
    let isAllFeedSelected: Bool
    let contentWidth: CGFloat
    let layoutMode: DynamicFeedLayoutMode
    let waterfallColumnCount: Int
    var selectedUP: VideoOwner?
    var onChooseUP: (() -> Void)?
    var onFilterByUP: ((VideoOwner) -> Void)? = nil
    var onClearSelectedUP: (() -> Void)? = nil
    var showsInlineSelectedUPHeader = true
    var body: some View {
        VStack(spacing: 0) {
            if showsInlineFollowingBar, isLoggedIn, let followingListStore {
                DynamicFollowingHorizontalBar(
                    store: followingListStore,
                    selectedUPMID: selectedUP?.mid,
                    isAllSelected: isAllFeedSelected,
                    layoutMode: layoutMode,
                    onSelectAll: { onClearSelectedUP?() },
                    onSelectUP: { onFilterByUP?($0) })
            }
            if !isLoggedIn {
                DynamicLoginEmptyState().frame(maxWidth: .infinity).padding(.top, 110)
            } else if viewModel.items.isEmpty && viewModel.state != .loaded {
                DynamicFeedSkeletonContent(
                    layoutMode: layoutMode, contentWidth: contentWidth, columnCount: waterfallColumnCount)
            } else if viewModel.items.isEmpty {
                DynamicFeedEmptyState(isVideoFeed: viewModel.feedKind == .video, feedKind: viewModel.feedKind).frame(
                    maxWidth: .infinity
                ).padding(.top, 110)
                if viewModel.hasMoreItems { DynamicFeedFooter(viewModel: viewModel) }
            } else {
                switch layoutMode {
                case .waterfall:
                    DynamicWaterfallFeedView(
                        api: api, viewModel: viewModel, cells: viewModel.cells, contentWidth: contentWidth,
                        columnCount: waterfallColumnCount)
                case .uniformGrid:
                    DynamicUniformGridFeedView(
                        api: api, viewModel: viewModel, cells: viewModel.cells, contentWidth: contentWidth,
                        columnCount: waterfallColumnCount)
                case .list:
                    DynamicFeedItemsList(
                        api: api, viewModel: viewModel, cells: viewModel.cells, contentWidth: contentWidth)
                }
                DynamicFeedFooter(viewModel: viewModel).padding(.top, 6)
            }
        }
    }
}

private struct DynamicFeedLoadIdentity: Hashable {
    let model: ObjectIdentifier
    let isLoggedIn: Bool
    let isPrepared: Bool
}

struct DynamicAdaptiveBottomPadding: ViewModifier {
    let isRegularWidth: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if isRegularWidth { content.safeAreaPadding(.bottom, 20) } else { content.rootFloatingTabBarContentPadding() }
    }
}

// MARK: - iPad adaptive anchor (separate from the existing per-author offset restoration)

private struct DynamicIPadAnchorLayout: Hashable {
    let model: ObjectIdentifier
    let mode: DynamicFeedLayoutMode
    let width, columns: Int
}

@MainActor private final class DynamicIPadVisibleAnchor {
    private var layout: DynamicIPadAnchorLayout?
    private var visibleByLayout: [DynamicIPadAnchorLayout: Set<String>] = [:]
    private var lastNonempty: [DynamicIPadAnchorLayout: Set<String>] = [:]
    private var pendingID: String?

    func update(id: String, visible isVisible: Bool, layout incoming: DynamicIPadAnchorLayout) {
        if layout == nil { layout = incoming }
        // New geometry may emit visibility before its task runs. Never overwrite old geometry.
        if isVisible { visibleByLayout[incoming, default: []].insert(id) }
        else { visibleByLayout[incoming]?.remove(id) }
        if let snapshot = visibleByLayout[incoming], !snapshot.isEmpty {
            lastNonempty[incoming] = snapshot
        }
        // Bound transient state under continuous window resize.
        if visibleByLayout.count > 6 {
            visibleByLayout = visibleByLayout.filter { $0.key == layout || $0.key == incoming }
            lastNonempty = lastNonempty.filter { $0.key == layout || $0.key == incoming }
        }
    }

    func beginLayout(_ next: DynamicIPadAnchorLayout, orderedIDs: [String]) -> String? {
        guard let old = layout, old != next else {
            layout = next
            return pendingID
        }
        if old.model != next.model || old.mode != next.mode {
            pendingID = nil
        } else if pendingID == nil {
            // If the old lazy cells disappeared during resize, use their last visible membership.
            let visible = visibleByLayout[old] ?? []
            let candidates = visible.isEmpty ? lastNonempty[old] ?? [] : visible
            pendingID = orderedIDs.first(where: { candidates.contains($0) })
        }
        layout = next
        visibleByLayout = visibleByLayout.filter { $0.key == next }
        lastNonempty = lastNonempty.filter { $0.key == next }
        return pendingID
    }

    func pending(layout incoming: DynamicIPadAnchorLayout) -> String? {
        layout == incoming ? pendingID : nil
    }
    func finish(layout incoming: DynamicIPadAnchorLayout) {
        if layout == incoming { pendingID = nil }
    }
}

private struct DynamicIPadAnchorVisibilityKey: EnvironmentKey {
    static let defaultValue: (@MainActor (String, Bool) -> Void)? = nil
}

extension EnvironmentValues {
    var dynamicIPadAnchorVisibility: (@MainActor (String, Bool) -> Void)? {
        get { self[DynamicIPadAnchorVisibilityKey.self] }
        set { self[DynamicIPadAnchorVisibilityKey.self] = newValue }
    }
}

private struct DynamicIPadAnchorCard: ViewModifier {
    @Environment(\.dynamicIPadAnchorVisibility) private var report
    let id: String
    @ViewBuilder func body(content: Content) -> some View {
        if let report {
            content.id(id).onScrollVisibilityChange(threshold: 0.01) { visible in
                report(id, visible)
            }.onDisappear { report(id, false) }
        } else {
            content
        }
    }
}

extension View {
    func dynamicIPadAnchorCard(_ id: String) -> some View {
        modifier(DynamicIPadAnchorCard(id: id))
    }
}

// MARK: - Scroll Restoration

struct DynamicFeedScrollRestoration: ViewModifier {
    let viewModel: DynamicViewModel
    let canRefresh: Bool
    var isRefreshing = false
    var titleState: FeedChromeTitleState?
    var hasSelectedUP = false
    var isActive = true
    let refresh: () -> Void
    @Environment(\.rootTabScrollRequest) private var rootTabScrollRequest
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var position = ScrollPosition()
    @State private var samples = DynamicFeedScrollState()
    func body(content: Content) -> some View {
        let base = content.scrollPosition($position)
        Group {
            if let titleState {
                base.onScrollGeometryChange(for: DynamicTitleScrollSample.self) { geometry in
                    let rawSum = geometry.contentOffset.y + geometry.contentInsets.top
                    return DynamicTitleScrollSample.quantized(sum: rawSum, insetsTop: geometry.contentInsets.top)
                } action: { _, sample in
                    samples.update(max(0, sample.sum), for: viewModel)
                    if isActive {
                        DynamicTitleScrollPolicy.applyScrollSample(
                            to: titleState, scrollSum: sample.sum, insetsTop: sample.insetsTop,
                            isRefreshing: isRefreshing,
                            userInterfaceIdiom: UIDevice.current.userInterfaceIdiom, hasSelectedUP: hasSelectedUP)
                    }
                }
            } else {
                base.onScrollGeometryChange(for: Bool.self) { geometry in
                    (geometry.contentOffset.y + geometry.contentInsets.top) <= 0.5
                } action: { _, isAtTop in
                    samples.updateIsAtTop(isAtTop, for: viewModel)
                }.onScrollPhaseChange { _, newPhase, context in
                    guard newPhase == .idle else { return }
                    let offset = max(0, context.geometry.contentOffset.y + context.geometry.contentInsets.top)
                    samples.update(offset, for: viewModel)
                    samples.save()
                }
            }
        }.onChange(of: ObjectIdentifier(viewModel)) { _, _ in restorePosition() }.onAppear { restorePosition() }
            .onDisappear { samples.save() }.onChange(of: rootTabScrollRequest) { _, request in
                guard request != nil, isActive else { return }
                if samples.isAtTop(of: viewModel) {
                    if canRefresh { refresh() }
                } else {
                    withAnimation(reduceMotion ? nil : .smooth(duration: 0.34)) { position.scrollTo(edge: .top) }
                }
            }
    }
    private func restorePosition() {
        let offset = samples.activate(viewModel)
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { position.scrollTo(y: offset) }
    }
}

@MainActor final class DynamicFeedScrollState {
    private weak var model: DynamicViewModel?
    private var current: CGFloat = 0
    private var atTop = true
    func isAtTop(of source: DynamicViewModel) -> Bool { model === source && atTop }
    func activate(_ next: DynamicViewModel) -> CGFloat {
        if model !== next {
            save()
            model = next
            current = next.savedScrollOffset
            atTop = current <= 0.5
        }
        return current
    }
    func update(_ offset: CGFloat, for source: DynamicViewModel) {
        guard model === source else { return }
        current = max(0, offset)
        atTop = current <= 0.5
    }
    func updateIsAtTop(_ isAtTop: Bool, for source: DynamicViewModel) {
        guard model === source else { return }
        atTop = isAtTop
        if isAtTop { current = 0 }
    }
    func save() { model?.savedScrollOffset = current }
}

struct DynamicTitleScrollSample: Equatable {
    let sum, insetsTop: CGFloat
    static func quantized(sum: CGFloat, insetsTop: CGFloat) -> Self {
        let clampedInsets = (insetsTop * 2).rounded() / 2
        let quantizedSum: CGFloat
        if sum <= FeedChromeTitleState.fadeDistance + 4 {
            quantizedSum = (sum * 2).rounded() / 2
        } else {
            quantizedSum = (sum / 8).rounded() * 8
        }
        return Self(sum: quantizedSum, insetsTop: clampedInsets)
    }
}

// MARK: - List, Pagination & Skeletons

private struct DynamicFeedListRow: View, Equatable {
    let api: BiliAPIClient
    let viewModel: DynamicViewModel
    let cell: DynamicFeedCellModel
    let contentWidth: CGFloat
    let isLast: Bool
    let isLoadMoreTrigger: Bool

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.cell == rhs.cell
            && lhs.contentWidth == rhs.contentWidth
            && lhs.isLast == rhs.isLast
            && lhs.isLoadMoreTrigger == rhs.isLoadMoreTrigger
            && lhs.api === rhs.api
            && lhs.viewModel === rhs.viewModel
    }

    var body: some View {
        VStack(spacing: 0) {
            DynamicFeedCard(item: cell.item, display: cell.display, api: api, contentWidth: contentWidth).frame(
                maxWidth: .infinity
            ).padding(.vertical, 16).dynamicLoadMoreTask(if: isLoadMoreTrigger, id: cell.id) {
                await viewModel.loadMoreIfNeeded(current: cell.item)
            }
            if !isLast { Divider().padding(.leading, 66) }
        }
    }
}

struct DynamicFeedItemsList: View {
    let api: BiliAPIClient
    let viewModel: DynamicViewModel
    let cells: [DynamicFeedCellModel]
    let contentWidth: CGFloat
    var body: some View {
        let lastID = cells.last?.id
        let triggerID = DynamicFeedPaginationSentinel.triggerID(in: cells)
        LazyVStack(spacing: 0) {
            ForEach(Array(cells.enumerated()), id: \.element.id) { index, cell in
                DynamicFeedListRow(
                    api: api,
                    viewModel: viewModel,
                    cell: cell,
                    contentWidth: contentWidth,
                    isLast: cell.id == lastID,
                    isLoadMoreTrigger: cell.id == triggerID || cell.id == lastID
                )
                .equatable()
                .dynamicIPadAnchorCard(cell.id)
                .onAppear { viewModel.scheduleImageLookahead(visibleIndex: index) }
                        .onScrollVisibilityChange(threshold:StableVisiblePreloadWindow.minimumVisibleRatio){visible in
                            if visible{viewModel.recordVisiblePlayback(cell.item)}else{viewModel.removeVisiblePlayback(cell.item)}
                        }
                        .onDisappear{viewModel.removeVisiblePlayback(cell.item)}
            }
        }
    }
}

enum DynamicFeedPaginationSentinel {
    static func triggerID(in cells: [DynamicFeedCellModel], window: Int = 4) -> String? {
        guard !cells.isEmpty else { return nil }
        return cells[max(0, cells.count - max(1, window))].id
    }
}

struct DynamicFeedFooter: View {
    @Environment(\.appThemeTintColor) private var appTintColor
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @ObservedObject var viewModel: DynamicViewModel
    var body: some View {
        if viewModel.state.isLoading {
            InlineLoadingStateView(title: "正在加载更多").padding(.vertical, 10).allowsHitTesting(false)
        } else if case .failed(let message) = viewModel.state {
            Button {
                Haptics.light()
                Task { await viewModel.loadMore() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.subheadline.weight(.semibold))
                        .foregroundStyle(.orange).accessibilityHidden(true)
                    Text("更多动态加载失败，点按重试").font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                        .lineLimit(2).multilineTextAlignment(.center)
                    Image(systemName: "arrow.clockwise").font(.caption.weight(.bold)).foregroundStyle(appTintColor)
                        .accessibilityHidden(true)
                }.padding(.horizontal, 16).padding(.vertical, 10).frame(maxWidth: .infinity, minHeight: 44)
                    .background(Color(.secondarySystemGroupedBackground), in: Capsule()).overlay {
                        Capsule().strokeBorder(
                            Color(.separator).opacity(colorSchemeContrast == .increased ? 0.5 : 0.22),
                            lineWidth: colorSchemeContrast == .increased ? 1 : 0.5)
                    }.contentShape(Capsule())
            }.buttonStyle(.plain).padding(.top, 10).accessibilityLabel("更多动态加载失败，点按重试")
                .accessibilityHint(message).accessibilityIdentifier("dynamic.feed.loadMoreRetry")
                .onAppear { AccessibilityNotification.Announcement("更多动态加载失败，可点按重试").post() }
        } else if viewModel.hasMoreItems {
            Button {
                Haptics.light()
                Task { await viewModel.loadMore() }
            } label: {
                Label("加载更多", systemImage: "chevron.down").font(.subheadline.weight(.semibold)).frame(
                    maxWidth: .infinity, minHeight: 36
                ).foregroundStyle(.primary)
            }.buttonStyle(.bordered).buttonBorderShape(.capsule).tint(appTintColor).frame(minHeight: 44).padding(
                .top, 10)
        } else {
            Text("没有更多动态了").font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 14)
        }
    }
}

struct DynamicFeedSkeletonScrollContent: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.padGridColumnDensity) private var padGridColumnDensity
    var layoutMode: DynamicFeedLayoutMode = LibraryStore.defaultDynamicFeedLayoutMode
    var body: some View {
        GeometryReader { proxy in
            let viewportSize = AdaptiveLayoutPolicy.gridViewportSize(for: proxy)
            let trailingChromeClearance = AdaptiveLayoutPolicy.duoFoldedTrailingChromeClearance(for: proxy)
            let metrics = DynamicFeedLayoutGeometry.resolve(
                containerSize: viewportSize, horizontalSizeClass: horizontalSizeClass, layoutMode: layoutMode,
                padGridColumnDensity: padGridColumnDensity, userInterfaceIdiom: UIDevice.current.userInterfaceIdiom)
            ScrollView {
                DynamicFeedSkeletonContent(
                    layoutMode: layoutMode, contentWidth: metrics.contentWidth, columnCount: metrics.columnCount
                ).adaptiveCenteredFeedContainer(
                    maxWidth: nil, fixedWidth: metrics.contentWidth, horizontalInset: metrics.horizontalInset,
                    trailingChromeClearance: trailingChromeClearance)
            }.nativeTopScrollEdgeEffect().duoCoverFullWidthContainer()
        }
    }
}

struct DynamicFeedSkeletonContent: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.videoCoverAspectRatio) private var videoCoverAspectRatio
    private static let aspectPatterns: [[CGFloat?]] = [
        [0.85, nil, 1.05], [nil, 0.90, 1.20], [1.05, nil, 0.88], [1.20, 0.95, nil],
    ]
    let layoutMode: DynamicFeedLayoutMode
    let contentWidth: CGFloat
    let columnCount: Int
    private var safeColumns: Int {
        DynamicFeedLayoutGeometry.effectiveColumnCount(rawColumns: columnCount, dynamicTypeSize: dynamicTypeSize)
    }
    private var cardWidth: CGFloat {
        DynamicGridCardMetrics.cardWidth(contentWidth: contentWidth, columnCount: safeColumns)
    }
    var body: some View {
        switch layoutMode {
        case .list: DynamicFeedSkeletonList()
        case .uniformGrid:
            let columns = Array(
                repeating: GridItem(.fixed(cardWidth), spacing: DynamicGridCardMetrics.columnSpacing, alignment: .top),
                count: safeColumns)
            SkeletonLoadingContainer {
                LazyVGrid(columns: columns, alignment: .center, spacing: DynamicGridCardMetrics.rowSpacing) {
                    ForEach(0..<(safeColumns * 3), id: \.self) { _ in
                        DynamicGridSkeletonCard(
                            cardWidth: cardWidth,
                            mediaHeight: DynamicGridCardMetrics.mediaHeight(
                                forCardWidth: cardWidth, videoAspectRatio: videoCoverAspectRatio.ratio))
                    }
                }.padding(.top, 8)
            }.allowsHitTesting(false).accessibilityIdentifier("dynamic.skeleton.uniformGrid")
        case .waterfall:
            SkeletonLoadingContainer {
                HStack(alignment: .top, spacing: DynamicGridCardMetrics.columnSpacing) {
                    ForEach(0..<safeColumns, id: \.self) { columnIndex in
                        let ratios = Self.aspectPatterns[columnIndex % Self.aspectPatterns.count]
                        LazyVStack(spacing: DynamicGridCardMetrics.rowSpacing) {
                            ForEach(0..<ratios.count, id: \.self) { rowIndex in
                                let resolvedRatio = ratios[rowIndex] ?? videoCoverAspectRatio.ratio
                                DynamicGridSkeletonCard(
                                    cardWidth: cardWidth, mediaHeight: (cardWidth / resolvedRatio).rounded())
                            }
                        }.frame(width: cardWidth)
                    }
                }.frame(width: contentWidth, alignment: .top).padding(.top, 8)
            }.allowsHitTesting(false).accessibilityIdentifier("dynamic.skeleton.waterfall")
        }
    }
}

struct DynamicFeedSkeletonList: View {
    var body: some View {
        SkeletonLoadingContainer {
            LazyVStack(spacing: 0) {
                ForEach(0..<3, id: \.self) { index in
                    DynamicFeedSkeletonCard()
                    if index != 2 { Divider().padding(.leading, 46) }
                }
            }
        }.allowsHitTesting(false)
    }
}

struct DynamicFeedErrorOverlay: View {
    @ObservedObject var viewModel: DynamicViewModel
    let isLoggedIn: Bool
    var body: some View {
        if isLoggedIn, case .failed(let message) = viewModel.state, viewModel.items.isEmpty {
            ErrorStateView(title: "动态加载失败", message: message) { Task { await viewModel.refresh() } }.background(
                .background.opacity(0.96))
        }
    }
}

struct DynamicLoginEmptyState: View {
    @Environment(\.appThemeTintFillColor) private var appTintFillColor
    var body: some View {
        ContentUnavailableView {
            Label("登录后查看动态", systemImage: "person.2.wave.2")
        } description: {
            Text("登录账号后，你关注的 UP 主新动态会显示在这里。")
        } actions: {
            NavigationLink(value: MineOverlayRoute.accountManagement) {
                Label("立即登录", systemImage: "person.crop.circle").padding(.horizontal, 12).frame(minHeight: 36)
            }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).tint(appTintFillColor).frame(minHeight: 44)
        }.frame(maxWidth: .infinity).padding(.top, 72)
    }
}

struct DynamicFeedEmptyState: View {
    var isVideoFeed = false
    var feedKind: DynamicFeedKind = .all
    var body: some View {
        let (title, message): (String, String) =
            switch feedKind {
            case .pgc: ("暂无番剧动态", "关注的番剧更新会显示在这里。")
            case .article: ("暂无专栏动态", "关注用户的专栏会显示在这里。")
            case .up: ("该 UP 暂无动态", "可更换 UP 主或下拉刷新。")
            default: isVideoFeed ? ("暂无投稿视频", "关注用户的投稿视频会显示在这里。") : ("暂无动态", "关注 UP 主的新动态会显示在这里，下拉可刷新。")
            }
        EmptyStateView(title: title, systemImage: "rectangle.stack.badge.person.crop", message: message)
    }
}
