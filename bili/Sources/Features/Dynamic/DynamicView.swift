import Combine
import SwiftUI
import UIKit

nonisolated enum DynamicTitleScrollPolicy {
    static func keepsTitleFixedOnScroll(
        userInterfaceIdiom: UIUserInterfaceIdiom,
        hasSelectedUP: Bool = false
    ) -> Bool {
        true
    }

    static func effectiveTitleProgress(
        rawProgress: CGFloat,
        userInterfaceIdiom: UIUserInterfaceIdiom,
        hasSelectedUP: Bool = false
    ) -> CGFloat {
        keepsTitleFixedOnScroll(userInterfaceIdiom: userInterfaceIdiom, hasSelectedUP: hasSelectedUP) ? 0 : rawProgress
    }

    @MainActor
    static func scrollDrivenTitleState(
        _ titleState: FeedChromeTitleState?,
        userInterfaceIdiom: UIUserInterfaceIdiom,
        hasSelectedUP: Bool = false
    ) -> FeedChromeTitleState? {
        keepsTitleFixedOnScroll(userInterfaceIdiom: userInterfaceIdiom, hasSelectedUP: hasSelectedUP) ? nil : titleState
    }

    @MainActor
    static func applyScrollSample(
        to titleState: FeedChromeTitleState?,
        scrollSum: CGFloat,
        insetsTop: CGFloat,
        isRefreshing: Bool,
        userInterfaceIdiom: UIUserInterfaceIdiom,
        hasSelectedUP: Bool = false
    ) {
        guard let titleState else { return }
        if keepsTitleFixedOnScroll(userInterfaceIdiom: userInterfaceIdiom, hasSelectedUP: hasSelectedUP) {
            titleState.reset()
        } else {
            titleState.update(scrollSum: scrollSum, insetsTop: insetsTop, isRefreshing: isRefreshing)
        }
    }
}

nonisolated enum DynamicUPPagerChoice: Hashable, Sendable {
    case all
    case uploader(mid: Int)

    var hostMID: Int? {
        switch self {
        case .all: nil
        case .uploader(let mid): mid
        }
    }
}

nonisolated enum DynamicUPPagerPolicy {
    static func enablesHorizontalUPPager(
        userInterfaceIdiom: UIUserInterfaceIdiom,
        isLoggedIn: Bool,
        choiceCount: Int
    ) -> Bool {
        userInterfaceIdiom != .pad && isLoggedIn && choiceCount > 1
    }

    static func choices(
        entries: [DynamicFollowingEntry],
        selectedUP: VideoOwner?
    ) -> [DynamicUPPagerChoice] {
        var result: [DynamicUPPagerChoice] = [.all]
        var seenMIDs = Set<Int>()
        for entry in entries where entry.mid > 0 {
            if seenMIDs.insert(entry.mid).inserted {
                result.append(.uploader(mid: entry.mid))
            }
        }
        if let selectedUP, selectedUP.mid > 0, !seenMIDs.contains(selectedUP.mid) {
            result.insert(.uploader(mid: selectedUP.mid), at: 1)
        }
        return result
    }
}

struct DynamicView: View {
    @EnvironmentObject private var dependencies: AppDependencies
    var body: some View {
        DynamicContentRoot(
            api: dependencies.api, libraryStore: dependencies.libraryStore, sessionStore: dependencies.sessionStore)
    }
}

struct DynamicContentRoot: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.padGridColumnDensity) private var padGridColumnDensity
    @Environment(\.isRootTabContent) private var isRootTabContent
    let api: BiliAPIClient
    let libraryStore: LibraryStore
    @ObservedObject var sessionStore: SessionStore
    @StateObject private var runtimeSettings: DynamicRuntimeSettingsStore
    @StateObject private var holder: DynamicViewModelHolder
    @StateObject private var titleState = FeedChromeTitleState()
    @State private var onlyVideoPosts = false
    @State private var selectedUP: VideoOwner?
    @State private var showsUPSelector = false
    @State private var sidebarSearchVisible = false

    init(api: BiliAPIClient, libraryStore: LibraryStore, sessionStore: SessionStore) {
        self.api = api
        self.libraryStore = libraryStore
        self.sessionStore = sessionStore
        _runtimeSettings = StateObject(wrappedValue: DynamicRuntimeSettingsStore(libraryStore: libraryStore))
        _holder = StateObject(
            wrappedValue: DynamicViewModelHolder(api: api, libraryStore: libraryStore, sessionStore: sessionStore))
    }

    private var activeFeedKind: DynamicFeedKind { onlyVideoPosts ? .video : .all }
    private var visibleLayoutModes: [DynamicFeedLayoutMode] { runtimeSettings.visibleDynamicFeedLayoutModes }
    private var usesRootNavigationToolbar: Bool { isRootTabContent }
    private var keepsTitleFixedOnScroll: Bool {
        DynamicTitleScrollPolicy.keepsTitleFixedOnScroll(
            userInterfaceIdiom: UIDevice.current.userInterfaceIdiom,
            hasSelectedUP: selectedUP != nil)
    }
    private var upChoices: [DynamicUPPagerChoice] {
        guard sessionStore.isLoggedIn else { return [.all] }
        return DynamicUPPagerPolicy.choices(
            entries: holder.followingListStore?.entries ?? [],
            selectedUP: selectedUP)
    }
    private var activeUPChoiceBinding: Binding<DynamicUPPagerChoice> {
        Binding(
            get: { selectedUP.map { .uploader(mid: $0.mid) } ?? .all },
            set: { next in
                switch next {
                case .all:
                    if selectedUP != nil {
                        clearSelectedUPFilter()
                    }
                case .uploader(let mid):
                    if selectedUP?.mid != mid {
                        filterFeedByUP(ownerForUPMID(mid))
                    }
                }
            })
    }

    var body: some View {
        let layoutMode = runtimeSettings.dynamicFeedLayoutMode
        let feedBackgroundColor = layoutMode == .list ? Color(.systemBackground) : Color(.systemGroupedBackground)
        let choices = upChoices
        let usesUPPager = DynamicUPPagerPolicy.enablesHorizontalUPPager(
            userInterfaceIdiom: UIDevice.current.userInterfaceIdiom,
            isLoggedIn: sessionStore.isLoggedIn,
            choiceCount: choices.count)

        GeometryReader { proxy in
            let safeSize = AdaptiveLayoutPolicy.gridViewportSize(for: proxy)
            let trailingChromeClearance = AdaptiveLayoutPolicy.duoFoldedTrailingChromeClearance(for: proxy)
            let usesSidebar =
                sessionStore.isLoggedIn && holder.followingListStore != nil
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
                if usesSidebar, let followingListStore = holder.followingListStore {
                    DynamicFollowingSidebar(
                        store: followingListStore,
                        selectedUPMID: selectedUP?.mid,
                        isAllSelected: selectedUP == nil,
                        layoutMode: layoutMode,
                        onSelectAll: clearSelectedUPFilter,
                        onSelectUP: { filterFeedByUP($0) },
                        onSearchUP: { showsUPSelector = true },
                        onlyVideoPosts: onlyVideoPosts,
                        onToggleOnlyVideo: toggleOnlyVideoPosts
                    )
                    .frame(width: sidebarWidth)
                    Divider()
                }

                VStack(spacing: 0) {
                    if !usesSidebar, sessionStore.isLoggedIn, let followingListStore = holder.followingListStore {
                        DynamicFollowingHorizontalBar(
                            store: followingListStore,
                            selectedUPMID: selectedUP?.mid,
                            isAllSelected: selectedUP == nil,
                            layoutMode: layoutMode,
                            onSelectAll: clearSelectedUPFilter,
                            onSelectUP: { filterFeedByUP($0) },
                            onlyVideoPosts: onlyVideoPosts,
                            onToggleOnlyVideo: toggleOnlyVideoPosts
                        )
                        .adaptiveCenteredFeedContainer(
                            maxWidth: nil, fixedWidth: metrics.contentWidth, horizontalInset: metrics.horizontalInset,
                            trailingChromeClearance: trailingChromeClearance
                        )
                        .padding(.top, 8)
                        .frame(maxWidth: .infinity)
                        .fixedSize(horizontal: false, vertical: true)
                        .oledPureBlackBackground(fallback: feedBackgroundColor)
                        .overlay(alignment: .bottom) { Divider().opacity(0.4) }
                    }

                    if usesUPPager {
                        RetainedPagerDeck(
                            choices: choices,
                            selection: activeUPChoiceBinding,
                            maxRetainedPages: 5,
                            usesLazyStack: true
                        ) { choice in
                            dynamicUPPagerPage(
                                for: choice,
                                metrics: metrics,
                                trailingChromeClearance: trailingChromeClearance,
                                layoutMode: layoutMode,
                                allowsIPadAuthorSwipe: false)
                        }
                        .background {
                            TabBarContentScrollViewBinder()
                                .frame(width: 0, height: 0)
                                .allowsHitTesting(false)
                        }
                    } else {
                        dynamicUPPagerPage(
                            for: selectedUP.map { .uploader(mid: $0.mid) } ?? .all,
                            metrics: metrics,
                            trailingChromeClearance: trailingChromeClearance,
                            layoutMode: layoutMode,
                            allowsIPadAuthorSwipe: UIDevice.current.userInterfaceIdiom == .pad && !usesSidebar)
                    }
                }
            }
            .onChange(of: usesSidebar, initial: true) { _, visible in
                sidebarSearchVisible = visible
            }
            .task(id: sessionStore.isLoggedIn) {
                if sessionStore.isLoggedIn {
                    holder.followingListStore?.triggerLoadInitialIfNeeded()
                }
            }
        }
        .environment(\.iPadDynamicCornerTreatment, UIDevice.current.userInterfaceIdiom == .pad)
        .duoCoverFullWidthContainer()
        .oledPureBlackBackground(fallback: feedBackgroundColor)
        .contentMargins(.top, 0, for: .scrollContent)
        .safeAreaInset(edge: .top, spacing: usesRootNavigationToolbar ? 0 : 12) {
            if !usesRootNavigationToolbar {
                DynamicTopBar(
                    titleState: titleState,
                    pageTitle: activeFeedKind.pageTitle,
                    hasSelectedUP: selectedUP != nil,
                    layoutMode: layoutMode,
                    visibleLayoutModes: sessionStore.isLoggedIn ? visibleLayoutModes : [],
                    showsUPSearch: sessionStore.isLoggedIn && !sidebarSearchVisible,
                    onSelectLayoutMode: { libraryStore.setDynamicFeedLayoutMode($0) },
                    onSetLayoutModeVisible: { libraryStore.setDynamicFeedLayoutMode($0, isVisible: $1) },
                    onSearchUP: { showsUPSelector = true })
            }
        }
        .toolbarVisibility(
            usesRootNavigationToolbar ? .visible : (isRootTabContent ? .hidden : .visible), for: .navigationBar
        )
        .toolbarTitleDisplayMode(.inline)
        .rootFloatingFeedTitle(
            activeFeedKind.pageTitle, state: titleState, accessibilityID: "dynamic.feed.title",
            isEnabled: usesRootNavigationToolbar
        )
        .toolbar {
            if usesRootNavigationToolbar && sessionStore.isLoggedIn && visibleLayoutModes.count > 1 {
                ToolbarItem(placement: .topBarTrailing) {
                    DynamicLayoutModeMenu(
                        layoutMode: layoutMode, visibleModes: visibleLayoutModes,
                        usesGlassCircle: false, onSelect: { libraryStore.setDynamicFeedLayoutMode($0) },
                        onSetModeVisible: { libraryStore.setDynamicFeedLayoutMode($0, isVisible: $1) })
                }
            }
            if usesRootNavigationToolbar && sessionStore.isLoggedIn && !sidebarSearchVisible {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Haptics.light()
                        showsUPSelector = true
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    .tint(.primary)
                    .foregroundStyle(.primary)
                    .accessibilityLabel("搜索已关注 UP 主")
                    .accessibilityIdentifier("dynamic.up.search")
                }
            }
        }
        .onChange(of: selectedUP?.mid) { _, _ in
            titleState.resetBaseline()
        }
        .onAppear {
            if keepsTitleFixedOnScroll { titleState.resetBaseline() }
        }
        .onDisappear {
            holder.cancelAdjacentAuthorPrefetch()
        }
        .onChange(
            of: DynamicFeedAccountContext(
                isLoggedIn: sessionStore.isLoggedIn,
                accountIdentityKey: sessionStore.accountCacheIdentityKey(
                    for: .dynamicFeed, multiAccountEnabled: libraryStore.multiAccountEnabled),
                mainCredentialVersion: sessionStore.playbackCredentialVersion,
                dynamicFeedCredentialVersion: sessionStore.dynamicFeedAccountCredentialVersion,
                multiAccountEnabled: libraryStore.multiAccountEnabled)
        ) { _, _ in
            showsUPSelector = false
            selectedUP = nil
            onlyVideoPosts = false
            holder.reconfigure(api: api, libraryStore: libraryStore, sessionStore: sessionStore)
        }
        .sheet(isPresented: $showsUPSelector) {
            DynamicUPSelector(
                api: api, recentOwners: holder.followingListStore?.entries.map(\.owner) ?? []
            ) { filterFeedByUP($0) }.softTopScrollEdgeContainer()
        }
    }

    private func dynamicUPPagerPage(
        for choice: DynamicUPPagerChoice,
        metrics: DynamicFeedLayoutGeometry.Metrics,
        trailingChromeClearance: CGFloat,
        layoutMode: DynamicFeedLayoutMode,
        allowsIPadAuthorSwipe: Bool
    ) -> some View {
        let pageViewModel = holder.viewModel(
            for: activeFeedKind,
            hostMID: choice.hostMID,
            api: api,
            libraryStore: libraryStore,
            sessionStore: sessionStore)
        return DynamicFeedScrollContent(
            api: api,
            viewModel: pageViewModel,
            followingListStore: holder.followingListStore,
            showsInlineFollowingBar: false,
            isLoggedIn: sessionStore.isLoggedIn,
            isAllFeedSelected: choice == .all,
            contentWidth: metrics.contentWidth,
            horizontalInset: metrics.horizontalInset,
            trailingChromeClearance: trailingChromeClearance,
            layoutMode: layoutMode,
            waterfallColumnCount: metrics.columnCount,
            selectedUP: ownerForChoice(choice),
            onChooseUP: { showsUPSelector = true },
            onFilterByUP: { filterFeedByUP($0) },
            onClearSelectedUP: clearSelectedUPFilter,
            showsInlineSelectedUPHeader: false,
            enablesLegacyAuthorSwipe: allowsIPadAuthorSwipe,
            allowsIPadAuthorSwipe: allowsIPadAuthorSwipe,
            titleState: DynamicTitleScrollPolicy.scrollDrivenTitleState(
                titleState,
                userInterfaceIdiom: UIDevice.current.userInterfaceIdiom,
                hasSelectedUP: choice != .all)
        )
    }

    private func ownerForUPMID(_ mid: Int) -> VideoOwner {
        if let entry = holder.followingListStore?.entries.first(where: { $0.mid == mid }) {
            return entry.owner
        }
        if let selectedUP, selectedUP.mid == mid {
            return selectedUP
        }
        return VideoOwner(mid: mid, name: "", face: nil)
    }

    private func ownerForChoice(_ choice: DynamicUPPagerChoice) -> VideoOwner? {
        switch choice {
        case .all: nil
        case .uploader(let mid): ownerForUPMID(mid)
        }
    }

    private func toggleOnlyVideoPosts() {
        onlyVideoPosts.toggle()
        titleState.resetBaseline()
        AccessibilityNotification.Announcement(
            onlyVideoPosts ? "已切换为仅看视频投稿" : "已切换为全部动态"
        ).post()
    }

    private func filterFeedByUP(_ owner: VideoOwner) {
        guard owner.mid > 0 else { return }
        selectedUP = owner
        titleState.resetBaseline()
        holder.followingListStore?.markUploaderReadOnTap(mid: owner.mid)
        holder.followingListStore?.loadMoreIfNeeded(currentMID: owner.mid)
        holder.recordPagerHostMID(owner.mid)
        let trimmedName = owner.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = trimmedName.isEmpty ? "该 UP 主" : trimmedName
        AccessibilityNotification.Announcement(
            "已切换为查看 \(displayName) 的\(onlyVideoPosts ? "投稿" : "动态")"
        ).post()
    }

    private func clearSelectedUPFilter() {
        selectedUP = nil
        titleState.resetBaseline()
        AccessibilityNotification.Announcement("已返回全部动态").post()
    }
}

private struct DynamicFeedAccountContext: Equatable {
    let isLoggedIn: Bool
    let accountIdentityKey: String
    let mainCredentialVersion, dynamicFeedCredentialVersion: Int
    let multiAccountEnabled: Bool
}

extension View {
    @ViewBuilder func dynamicLoadMoreTask<ID: Equatable>(if condition: Bool, id: ID, action: @escaping () async -> Void)
        -> some View
    { if condition { task(id: id) { await action() } } else { self } }
}

// MARK: - Top Bar & Menus

struct DynamicTopBar: View {
    private static let controlHeight: CGFloat = 44
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var titleState: FeedChromeTitleState
    var pageTitle: String = DynamicFeedKind.all.pageTitle
    var hasSelectedUP = false
    var layoutMode: DynamicFeedLayoutMode = LibraryStore.defaultDynamicFeedLayoutMode
    var visibleLayoutModes: [DynamicFeedLayoutMode] = DynamicFeedLayoutMode.defaultOrder
    var showsUPSearch = false
    var onSelectLayoutMode: ((DynamicFeedLayoutMode) -> Void)?
    var onSetLayoutModeVisible: ((DynamicFeedLayoutMode, Bool) -> Void)?
    var onSearchUP: (() -> Void)?
    var body: some View {
        let titleProgress = DynamicTitleScrollPolicy.effectiveTitleProgress(
            rawProgress: titleState.progress, userInterfaceIdiom: UIDevice.current.userInterfaceIdiom,
            hasSelectedUP: hasSelectedUP)
        HStack(spacing: 10) {
            if titleProgress <= 0.9 {
                Text(pageTitle).appTypography(.pageTitle, fallback: .largeTitle.bold()).foregroundStyle(
                    .primary
                ).lineLimit(1).minimumScaleFactor(0.75).fixedSize(horizontal: true, vertical: false).offset(
                    y: reduceMotion ? 0 : -titleProgress * FeedChromeTitleState.slideDistance
                ).opacity(1 - titleProgress).accessibilityIdentifier("dynamic.feed.title").accessibilityAddTraits(
                    .isHeader
                ).allowsHitTesting(false)
            }
            Spacer(minLength: 8)
            if let onSelectLayoutMode, visibleLayoutModes.count > 1 {
                DynamicLayoutModeMenu(
                    layoutMode: layoutMode, visibleModes: visibleLayoutModes, usesGlassCircle: true,
                    onSelect: onSelectLayoutMode, onSetModeVisible: onSetLayoutModeVisible)
            }
            if showsUPSearch, let onSearchUP {
                Button {
                    Haptics.light()
                    onSearchUP()
                } label: {
                    Image(systemName: "magnifyingglass").frame(width: 44, height: 44)
                }
                .tint(.primary)
                .foregroundStyle(.primary)
                .biliGlassEffect(interactive: true, in: Circle())
                .accessibilityLabel("搜索已关注 UP 主")
                .accessibilityIdentifier("dynamic.up.search")
            }
        }.padding(.horizontal, 16).frame(height: Self.controlHeight).frame(maxWidth: .infinity)
    }
}

private struct DynamicLayoutModeMenu: View {
    let layoutMode: DynamicFeedLayoutMode
    var visibleModes: [DynamicFeedLayoutMode] = DynamicFeedLayoutMode.defaultOrder
    let usesGlassCircle: Bool
    let onSelect: (DynamicFeedLayoutMode) -> Void
    var onSetModeVisible: ((DynamicFeedLayoutMode, Bool) -> Void)?
    @ViewBuilder var body: some View {
        let menu = Menu {
            Picker(
                "信息流布局",
                selection: Binding(
                    get: { layoutMode },
                    set: {
                        if $0 != layoutMode {
                            Haptics.light()
                            onSelect($0)
                        }
                    })
            ) {
                ForEach(visibleModes) { mode in
                    Label(mode.title, systemImage: mode.systemImage).tag(mode)
                }
            }
            if let onSetModeVisible {
                Divider()
                Menu("显示/隐藏样式", systemImage: "eye.slash") {
                    ForEach(DynamicFeedLayoutMode.defaultOrder) { mode in
                        let isVisible = visibleModes.contains(mode)
                        Button {
                            onSetModeVisible(mode, !isVisible)
                        } label: {
                            Label(mode.title, systemImage: isVisible ? "checkmark" : mode.systemImage)
                        }
                        .disabled(isVisible && visibleModes.count <= 1)
                    }
                }
            }
        } label: {
            if usesGlassCircle {
                Image(systemName: layoutMode.systemImage).frame(width: 44, height: 44)
            } else {
                Image(systemName: layoutMode.systemImage)
            }
        }.tint(.primary).foregroundStyle(.primary).accessibilityLabel("切换信息流布局").accessibilityValue(layoutMode.title)
            .accessibilityIdentifier("dynamic.layoutMode.toggle")
        if usesGlassCircle { menu.biliGlassEffect(interactive: true, in: Circle()) } else { menu }
    }
}

// MARK: - Followed Live Strip

nonisolated enum DynamicLiveStripPresentationPolicy {
    static let keepsTapNavigationWithContextFilter = true
    static let usesDotAndTextLiveBadge = true
    static let upSelectorRowMinimumHeight: CGFloat = 44

    static func itemWidth(isAccessibilitySize: Bool) -> CGFloat {
        isAccessibilitySize ? 86 : 64
    }

    static func nameLineLimit(isAccessibilitySize: Bool) -> Int {
        isAccessibilitySize ? 2 : 1
    }
}

struct DynamicTopUploaderStripItem: Identifiable, Hashable {
    let owner: VideoOwner
    let liveRoom: LiveRoom?
    var id: String {
        if owner.mid > 0 { return "up-\(owner.mid)" }
        if let liveRoom { return "live-\(liveRoom.roomID)" }
        return "up-\(owner.name)"
    }
    var isLive: Bool { liveRoom != nil }
}

struct FollowedLiveStrip: View {
    let items: [DynamicTopUploaderStripItem]
    let isLoading: Bool
    var title = "最常访问"
    var isLoadingMore = false
    var onLoadMore: (() -> Void)?
    var onFilterByUP: ((VideoOwner) -> Void)? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openLiveRoomAction) private var openLiveRoom
    @Environment(\.openVideoOwnerRouteAction) private var openVideoOwnerRoute
    var body: some View {
        let stripTransition: AnyTransition =
            reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top))
        if !items.isEmpty || isLoading {
            VStack(alignment: .leading, spacing: 8) {
                Text(title).appTypography(.homeCardAuthor, fallback: .footnote.weight(.semibold)).foregroundStyle(
                    CommentPalette.authorName
                ).accessibilityAddTraits(.isHeader).padding(.horizontal, 2)
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 10) {
                        if items.isEmpty {
                            SkeletonLoadingContainer {
                                HStack(spacing: 10) {
                                    ForEach(0..<10, id: \.self) { _ in
                                        VStack(spacing: 5) {
                                            SkeletonBlock(width: 48, height: 48, shape: .circle)
                                            SkeletonBlock(width: 42, height: 10, shape: .capsule)
                                        }.frame(width: 60)
                                    }
                                }
                            }.accessibilityElement(children: .ignore).accessibilityLabel("正在加载\(title)")
                        } else {
                            ForEach(items) { item in stripItemLink(item) }
                            if let onLoadMore {
                                Button(action: onLoadMore) {
                                    if isLoadingMore {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        Text("更多").font(.footnote.weight(.medium))
                                    }
                                }.frame(minWidth: 44, minHeight: 44).disabled(isLoadingMore).accessibilityLabel(
                                    "加载更多关注直播")
                            }
                        }
                    }.padding(.horizontal, 2)
                }.scrollIndicators(.hidden).scrollClipDisabled()
            }.padding(.bottom, 10).transition(stripTransition)
        }
    }
    @ViewBuilder private func stripItemLink(_ item: DynamicTopUploaderStripItem) -> some View {
        let avatar = FollowedLiveAvatar(item: item)
        let baseLink = Group {
            if let liveRoom = item.liveRoom {
                if let openLiveRoom {
                    Button {
                        Haptics.light()
                        openLiveRoom(liveRoom)
                    } label: {
                        avatar
                    }.buttonStyle(.plain)
                } else {
                    NavigationLink(value: liveRoom) { avatar }.buttonStyle(.plain)
                }
            } else if item.owner.mid > 0 {
                VideoOwnerRouteLink(owner: item.owner) { avatar }
            } else {
                avatar
            }
        }
        if item.owner.mid > 0 || item.liveRoom != nil {
            baseLink.contextMenu {
                if let onFilterByUP, item.owner.mid > 0 {
                    Button {
                        Haptics.light()
                        onFilterByUP(item.owner)
                    } label: {
                        Label("只看 TA 的动态", systemImage: "line.3.horizontal.decrease.circle")
                    }
                }
                if item.owner.mid > 0, let openVideoOwnerRoute {
                    Button {
                        Haptics.light()
                        openVideoOwnerRoute(item.owner)
                    } label: {
                        Label("进入个人空间", systemImage: "person.crop.rectangle")
                    }
                }
                if let liveRoom = item.liveRoom, let openLiveRoom {
                    Button {
                        Haptics.light()
                        openLiveRoom(liveRoom)
                    } label: {
                        Label("进入直播间", systemImage: "dot.radiowaves.left.and.right")
                    }
                }
            }.accessibilityActions {
                if let onFilterByUP, item.owner.mid > 0 {
                    Button("只看 \(item.owner.name) 的动态") { onFilterByUP(item.owner) }
                }
            }
        } else {
            baseLink
        }
    }
}

private struct FollowedLiveAvatar: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.appThemeTintFillColor) private var appTintFillColor
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let item: DynamicTopUploaderStripItem
    private var anchorName: String {
        let trimmed = item.owner.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "UP 主" : trimmed
    }
    private var forcesHighContrastBadge: Bool { colorSchemeContrast == .increased || reduceTransparency }
    var body: some View {
        let itemWidth = DynamicLiveStripPresentationPolicy.itemWidth(
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize)
        let lineLimit = DynamicLiveStripPresentationPolicy.nameLineLimit(
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize)
        VStack(spacing: 6) {
            ZStack(alignment: .bottom) {
                AvatarRemoteImage(urlString: item.owner.face, pixelSize: 96) {
                    Image(systemName: "person.crop.circle.fill").font(.system(size: 44)).foregroundStyle(.tertiary)
                }.frame(width: 48, height: 48).clipShape(Circle()).overlay {
                    Circle().stroke(
                        item.isLive ? appTintFillColor : Color(.separator).opacity(0.32),
                        lineWidth: item.isLive ? 2 : 0.75)
                }.mediaShadow(.regular)
                if item.isLive {
                    HStack(spacing: 3) {
                        Circle().fill(Color(uiColor: AccountMessagePresentationPolicy.unreadBadgeBackgroundUIColor()))
                            .frame(width: 5.5, height: 5.5).overlay {
                                Circle().stroke(.white.opacity(0.75), lineWidth: 0.75)
                            }
                        Text("直播中").font(.caption2.weight(.bold)).foregroundStyle(.white)
                    }.padding(.horizontal, 6).padding(.vertical, 2).background(
                        Color.black.opacity(
                            VideoCoverLegibilityPolicy.resolvedCapsuleBackingOpacity(
                                forcesHighContrast: forcesHighContrastBadge)),
                        in: Capsule()
                    ).overlay {
                        Capsule().strokeBorder(
                            Color.white.opacity(
                                VideoCoverLegibilityPolicy.resolvedCapsuleStrokeOpacity(
                                    forcesHighContrast: forcesHighContrastBadge)),
                            lineWidth: forcesHighContrastBadge ? 0.8 : 0.5)
                    }.offset(y: 6)
                }
            }.padding(.bottom, item.isLive ? 4 : 0)
            Text(anchorName).appTypography(.compactAuthor, fallback: .caption2.weight(.semibold)).foregroundStyle(
                .primary
            ).lineLimit(lineLimit).multilineTextAlignment(.center).frame(width: max(itemWidth - 2, 60))
        }.frame(width: itemWidth).accessibilityElement(children: .combine).accessibilityLabel(
            item.isLive ? "\(anchorName) 正在直播" : anchorName)
    }
}

// MARK: - UP Selector

struct DynamicUPSelector: View {
    @Environment(\.appThemeTintColor) private var appTintColor
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: DynamicUPSelectionModel
    @State private var searchText = ""
    let select: (VideoOwner) -> Void
    init(api: BiliAPIClient, recentOwners: [VideoOwner], select: @escaping (VideoOwner) -> Void) {
        _model = StateObject(wrappedValue: DynamicUPSelectionModel(api: api, recentOwners: recentOwners))
        self.select = select
    }
    var body: some View {
        let searching = !model.searchQuery.isEmpty
        let loading = searching ? model.isSearching : model.isLoading
        let error = searching ? model.searchErrorMessage : model.errorMessage
        let hasMore = searching ? model.searchHasMore : model.hasMore
        let displayedOwners = searching ? model.searchOwners : model.owners
        NavigationStack {
            List {
                ForEach(displayedOwners, id: \.mid) { owner in
                    Button {
                        Haptics.light()
                        select(owner)
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            AvatarRemoteImage(urlString: owner.face, pixelSize: 96) {
                                Image(systemName: "person.crop.circle.fill").resizable().foregroundStyle(.secondary)
                            }.frame(width: 40, height: 40).clipShape(Circle())
                            Text(owner.name).foregroundStyle(.primary).lineLimit(2)
                            Spacer(minLength: 0)
                        }.frame(minHeight: DynamicLiveStripPresentationPolicy.upSelectorRowMinimumHeight)
                            .contentShape(Rectangle())
                    }.accessibilityIdentifier("dynamic.up.select.\(owner.mid)")
                }
                if loading {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(searching ? "正在搜索已关注 UP 主" : "正在加载关注列表").font(.footnote).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, minHeight: 44)
                } else {
                    if let error {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                .accessibilityHidden(true)
                            Text(error).font(.footnote).foregroundStyle(.secondary).lineLimit(3)
                        }.padding(.vertical, 4)
                    }
                    if hasMore || error != nil {
                        Button {
                            Haptics.light()
                            Task { if searching { await model.loadSearch() } else { await model.loadMore() } }
                        } label: {
                            Label(
                                error != nil ? "重新加载" : (searching ? "加载更多搜索结果" : "加载更多关注的 UP"),
                                systemImage: error != nil ? "arrow.clockwise" : "chevron.down"
                            ).font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 36)
                        }.buttonStyle(.bordered).buttonBorderShape(.capsule).tint(appTintColor)
                            .frame(minHeight: 44).listRowSeparator(.hidden)
                    }
                }
            }.overlay {
                if !loading, error == nil, displayedOwners.isEmpty {
                    if searching {
                        ContentUnavailableView.search(text: model.searchQuery)
                    } else {
                        ContentUnavailableView(
                            "暂无关注的 UP 主", systemImage: "person.2",
                            description: Text("关注 UP 主后，可在这里快速筛选 TA 的动态。"))
                    }
                }
            }.searchable(
                text: Binding(
                    get: { searchText },
                    set: {
                        searchText = $0
                        model.updateSearchQuery($0)
                    }), prompt: "搜索全部已关注 UP 主"
            ).navigationTitle("选择 UP 主").navigationBarTitleDisplayMode(.inline).softTopScrollEdgeContainer()
                .nativeBottomScrollEdgeBlur(isEnabled: false).toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { dismiss() }.tint(.primary).foregroundStyle(.primary)
                    }
                }.toolbarVisibility(.hidden, for: .bottomBar).task { await model.loadInitial() }.task(id: model.searchQuery) {
                guard !model.searchQuery.isEmpty else { return }
                guard (try? await Task.sleep(for: .milliseconds(300))) != nil else { return }
                await model.loadSearch()
            }
        }.appNativeNonVideoSheetSizing(kind: .detailContent, wideSizing: .form)
    }
}

@MainActor final class DynamicUPSelectionModel: ObservableObject {
    @Published private(set) var owners: [VideoOwner]
    @Published private(set) var isLoading = false
    @Published private(set) var hasMore = true
    @Published private(set) var errorMessage: String?
    @Published private(set) var searchQuery = ""
    @Published private(set) var searchOwners: [VideoOwner] = []
    @Published private(set) var isSearching = false
    @Published private(set) var searchHasMore = true
    @Published private(set) var searchErrorMessage: String?
    private let api: BiliAPIClient
    private var identity: String?
    private var nextPage = 1
    private var nextSearchPage = 1
    private var searchRequestID: UUID?
    init(api: BiliAPIClient, recentOwners: [VideoOwner]) {
        self.api = api
        var seen = Set<Int>()
        owners = recentOwners.filter { $0.mid > 0 && seen.insert($0.mid).inserted }
    }
    func loadInitial() async {
        guard identity == nil else { return }
        let context = await api.dynamicFeedRequestContext()
        guard !Task.isCancelled else { return }
        identity = context.cookieHeader
        if let mid = context.currentUserMID, context.isLoggedIn { append([VideoOwner(mid: mid, name: "我", face: nil)]) }
        await loadMore()
    }
    func loadMore() async {
        guard !isLoading, hasMore else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let page = try await api.fetchDynamicFollowings(page: nextPage)
            try Task.checkCancellation()
            let context = await api.dynamicFeedRequestContext()
            guard context.cookieHeader == identity else { throw CancellationError() }
            append(page.list.map(\.owner))
            hasMore = !page.list.isEmpty && (page.total > 0 ? nextPage * 50 < page.total : page.list.count == 50)
            nextPage += 1
        } catch is CancellationError { return } catch { errorMessage = error.localizedDescription }
    }
    func updateSearchQuery(_ text: String) {
        let keyword = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard keyword != searchQuery else { return }
        searchRequestID = nil
        searchQuery = keyword
        searchOwners = []
        nextSearchPage = 1
        searchHasMore = true
        searchErrorMessage = nil
        isSearching = !keyword.isEmpty
    }
    func loadSearch() async {
        guard !searchQuery.isEmpty, searchHasMore, searchRequestID == nil, !Task.isCancelled else { return }
        let keyword = searchQuery
        let requestID = UUID()
        searchRequestID = requestID
        isSearching = true
        searchErrorMessage = nil
        defer {
            if searchRequestID == requestID {
                searchRequestID = nil
                isSearching = false
            }
        }
        do {
            let context = await api.dynamicFeedRequestContext()
            guard identity == nil || context.cookieHeader == identity else { throw CancellationError() }
            guard searchRequestID == requestID, !Task.isCancelled else { return }
            let page = try await api.fetchDynamicFollowings(page: nextSearchPage, name: keyword)
            try Task.checkCancellation()
            let currentContext = await api.dynamicFeedRequestContext()
            guard currentContext.cookieHeader == context.cookieHeader, searchRequestID == requestID,
                searchQuery == keyword
            else { return }
            var seen = Set(searchOwners.map(\.mid))
            searchOwners += page.list.map(\.owner).filter { $0.mid > 0 && seen.insert($0.mid).inserted }
            searchHasMore =
                !page.list.isEmpty && (page.total > 0 ? nextSearchPage * 50 < page.total : page.list.count == 50)
            nextSearchPage += 1
        } catch is CancellationError { return } catch {
            if searchRequestID == requestID { searchErrorMessage = error.localizedDescription }
        }
    }
    private func append(_ incoming: [VideoOwner]) {
        var seen = Set(owners.map(\.mid))
        owners += incoming.filter { $0.mid > 0 && seen.insert($0.mid).inserted }
    }
}
