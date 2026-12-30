import Combine
import Foundation
import SwiftUI

/// Customizable options shown in the Home top-left switcher menu and selectable as the default launch page.
nonisolated enum HomePageOption: String, CaseIterable, Hashable, Identifiable, Codable, Sendable {
    case recommend
    case dailyPicks
    case popular
    case live
    case portraitStream

    static let defaultOrder: [Self] = [.recommend, .dailyPicks, .popular, .live, .portraitStream]
    static let legacyDefaultOrders: [[Self]] = [
        [.dailyPicks, .recommend, .popular, .live, .portraitStream],
        [.recommend, .popular, .dailyPicks, .live, .portraitStream],
    ]
    static let defaultDefaultPage: Self = .recommend

    var id: String { rawValue }
    var title: String {
        switch self {
        case .recommend: "推荐"
        case .dailyPicks: "每日必看"
        case .popular: "热门"
        case .live: "直播"
        case .portraitStream: "视频流"
        }
    }
    var systemImage: String {
        switch self {
        case .recommend: "wand.and.stars.inverse"
        case .dailyPicks: "sparkles"
        case .popular: "chart.line.uptrend.xyaxis"
        case .live: "dot.radiowaves.left.and.right"
        case .portraitStream: "play.square.stack"
        }
    }
    /// Base inline feed pages that back the Home tab itself; at least one must remain enabled.
    var isBaseFeedPage: Bool { self != .portraitStream }
    var asPageSelection: HomePageSelection? {
        switch self {
        case .recommend: .feed(.recommend)
        case .dailyPicks: .dailyPicks
        case .popular: .feed(.popular)
        case .live: .live
        case .portraitStream: nil
        }
    }

    static func normalizedVisibleOptions(_ rawValues: [String]?) -> [Self] {
        guard let rawValues else { return defaultOrder }
        var seen = Set<Self>()
        var result: [Self] = []
        for raw in rawValues {
            guard let option = Self(rawValue: raw), seen.insert(option).inserted else { continue }
            result.append(option)
        }
        if !result.contains(where: \.isBaseFeedPage) {
            result.insert(.recommend, at: 0)
        }
        return result
    }

    static func normalizedDefaultPage(_ rawValue: String?, visibleOptions: [Self]) -> Self {
        let normalizedVisible = normalizedVisibleOptions(visibleOptions.map(\.rawValue))
        if let rawValue, let option = Self(rawValue: rawValue), normalizedVisible.contains(option) {
            return option
        }
        if normalizedVisible.contains(defaultDefaultPage) {
            return defaultDefaultPage
        }
        return normalizedVisible.first(where: \.isBaseFeedPage) ?? normalizedVisible.first ?? defaultDefaultPage
    }

    static func fallbackBaseFeedPage(for visibleOptions: [Self], defaultPage: Self) -> HomePageSelection {
        if visibleOptions.contains(defaultPage), let selection = defaultPage.asPageSelection {
            return selection
        }
        if visibleOptions.contains(defaultDefaultPage), let selection = defaultDefaultPage.asPageSelection {
            return selection
        }
        return visibleOptions.compactMap(\.asPageSelection).first ?? .feed(.recommend)
    }

    static func homeMenuOptions(from visibleOptions: [Self], allowsPortraitStream: Bool) -> [Self] {
        let normalized = normalizedVisibleOptions(visibleOptions.map(\.rawValue))
        return allowsPortraitStream ? normalized : normalized.filter { $0 != .portraitStream }
    }

    static func pagerFeedModes(from visibleOptions: [Self]) -> [HomeFeedMode] {
        visibleOptions.compactMap { option in
            switch option {
            case .recommend: .recommend
            case .popular: .popular
            case .dailyPicks, .live, .portraitStream: nil
            }
        }
    }

    static func pagerPages(from visibleOptions: [Self]) -> [HomePagerPage] {
        visibleOptions.compactMap { option in
            switch option {
            case .recommend: .feed(.recommend)
            case .dailyPicks: .dailyPicks
            case .popular: .feed(.popular)
            case .live, .portraitStream: nil
            }
        }
    }

    init(pageSelection: HomePageSelection) {
        switch pageSelection {
        case .feed(.recommend): self = .recommend
        case .dailyPicks: self = .dailyPicks
        case .feed(.popular): self = .popular
        case .live: self = .live
        }
    }
}

nonisolated enum DefaultPortraitStreamLaunchDecision: Equatable, Sendable {
    case skipAndConsume
    case waitForActiveWindow
    case launchNow
}

nonisolated enum DefaultPortraitStreamLaunchPolicy {
    static func shouldShowColdLaunchCurtain(
        hasLaunchOverride: Bool,
        isPhoneIdiom: Bool,
        defaultPage: HomePageOption,
        visibleOptions: [HomePageOption]
    ) -> Bool {
        guard !hasLaunchOverride, isPhoneIdiom else { return false }
        return defaultPage == .portraitStream && visibleOptions.contains(.portraitStream)
    }

    static func decision(
        didConsume: Bool,
        hasLaunchOverride: Bool,
        isOnHomeRoot: Bool,
        defaultPage: HomePageOption,
        visibleOptions: [HomePageOption],
        isSceneActive: Bool,
        hasForegroundKeyWindow: Bool
    ) -> DefaultPortraitStreamLaunchDecision {
        guard !didConsume else { return .skipAndConsume }
        guard !hasLaunchOverride,
            defaultPage == .portraitStream,
            visibleOptions.contains(.portraitStream)
        else { return .skipAndConsume }
        guard isOnHomeRoot else { return .skipAndConsume }
        guard isSceneActive, hasForegroundKeyWindow else { return .waitForActiveWindow }
        return .launchNow
    }
}

nonisolated enum RootDefaultPortraitStreamTabPolicy {
    /// When the Home default page is set to 「视频流」 on iPhone, hide the bottom TabBar across all root pages
    /// and surface all root pages in the unified top-left switcher menu.
    static func hidesRootTabBar(
        defaultHomePage: HomePageOption,
        visibleHomeOptions: [HomePageOption],
        isPhoneIdiom: Bool
    ) -> Bool {
        isPhoneIdiom && defaultHomePage == .portraitStream && visibleHomeOptions.contains(.portraitStream)
    }

    static func effectiveVisibleRootTabs(
        storedVisibleTabs: [AppTab],
        defaultHomePage: HomePageOption,
        visibleHomeOptions: [HomePageOption],
        isPhoneIdiom: Bool
    ) -> [AppTab] {
        if hidesRootTabBar(
            defaultHomePage: defaultHomePage, visibleHomeOptions: visibleHomeOptions, isPhoneIdiom: isPhoneIdiom)
        {
            return [.home]
        }
        return storedVisibleTabs
    }

    /// Non-home root pages displayed in the top-left switcher menu (all default hidden root pages plus any extra
    /// tabs the user previously enabled on the bottom TabBar when suppressed).
    static func menuRootPages(storedVisibleTabs: [AppTab], effectiveVisibleTabs: [AppTab]) -> [AppTab] {
        var result = AppTab.hiddenDefaultRootPages(visibleTabs: effectiveVisibleTabs)
        if effectiveVisibleTabs == [.home] {
            for tab in AppTab.normalizedVisibleTabs(storedVisibleTabs)
            where tab.canHideFromRootTabBar && !effectiveVisibleTabs.contains(tab) && !result.contains(tab) {
                if let mineIndex = result.firstIndex(of: .mine) {
                    result.insert(tab, at: mineIndex)
                } else {
                    result.append(tab)
                }
            }
        }
        return result
    }
}

nonisolated enum HomePageSelection: Equatable {
    case feed(HomeFeedMode)
    case dailyPicks
    case live
    static var menuOrder: [Self] { [.feed(.recommend), .dailyPicks, .feed(.popular), .live] }
    var title: String {
        switch self {
        case .feed(let mode): mode.title
        case .dailyPicks: "每日必看"
        case .live: "直播"
        }
    }
    var menuSystemImage: String {
        switch self {
        case .feed(let mode): mode.systemImage
        case .dailyPicks: "sparkles"
        case .live: "dot.radiowaves.left.and.right"
        }
    }
    var toolbarSystemImage: String {
        switch self {
        case .feed(.recommend): "square.grid.2x2"
        case .dailyPicks: "sparkles"
        case .feed(.popular): "chart.line.uptrend.xyaxis"
        case .live: "dot.radiowaves.left.and.right"
        }
    }
}

nonisolated enum HomeTopBannerPresentationPolicy {
    static let minimumHitHeight: CGFloat = 44
    static func autoDismissSeconds(canUndo: Bool, isAssistiveTechnologyRunning: Bool) -> Double {
        if isAssistiveTechnologyRunning { return 7.0 }
        return canUndo ? 4.5 : 3.2
    }
}

nonisolated enum HomePadRefreshButtonPlacement: String, CaseIterable, Identifiable, Codable, Sendable {
    case topBar
    case floating

    static let storageKey = "cc.bili.home.padRefreshButtonPlacement.v1"
    static let defaultValue: Self = .topBar

    var id: String { rawValue }
    var title: String {
        switch self {
        case .topBar: "顶栏右侧"
        case .floating: "右下角悬浮"
        }
    }

    static func normalized(_ rawValue: String?) -> Self {
        rawValue.flatMap(Self.init(rawValue:)) ?? defaultValue
    }

    static func stored(in defaults: UserDefaults = .standard) -> Self {
        normalized(defaults.string(forKey: storageKey))
    }
}

nonisolated enum HomeFloatingRefreshPolicy {
    static func showsFloatingRefreshButton(
        userInterfaceIdiom: UIUserInterfaceIdiom,
        placement: HomePadRefreshButtonPlacement = .defaultValue
    ) -> Bool {
        userInterfaceIdiom == .pad && placement == .floating
    }
    static func showsTopBarRefreshButton(
        userInterfaceIdiom: UIUserInterfaceIdiom,
        placement: HomePadRefreshButtonPlacement = .defaultValue
    ) -> Bool {
        userInterfaceIdiom == .pad && placement == .topBar
    }
    static func hidesLastSeenMarkerCard(userInterfaceIdiom: UIUserInterfaceIdiom) -> Bool {
        userInterfaceIdiom == .pad || userInterfaceIdiom == .phone
    }
}

nonisolated enum HomePagerPage: Hashable, Identifiable, Sendable {
    case feed(HomeFeedMode)
    case dailyPicks
    var id: String {
        switch self {
        case .feed(let mode): "feed.\(mode.rawValue)"
        case .dailyPicks: "dailyPicks"
        }
    }
    var title: String {
        switch self {
        case .feed(let mode): mode.title
        case .dailyPicks: "每日必看"
        }
    }
    var asPageSelection: HomePageSelection {
        switch self {
        case .feed(let mode): .feed(mode)
        case .dailyPicks: .dailyPicks
        }
    }
}

struct HomeFeedLaunchConfiguration {
    let autoOpenDetail: Bool
    let startVideo: VideoItem?
    let onVideoSelect: ((VideoItem) -> Void)?
    /// Card taps only: lets the root honor the home video playback mode for the current feed (Issue #78).
    /// Startup auto-open keeps `onVideoSelect`.
    var onFeedVideoSelect: ((VideoItem, HomeFeedMode) -> Void)? = nil
    /// Card taps with the clicked page's view model so multi-page Home pagers validate against the tapped page.
    var onFeedVideoSelectWithViewModel: ((VideoItem, HomeFeedMode, HomeViewModel) -> Void)? = nil
    /// Opens the dedicated 「视频流」 vertical swipe-feed mode from the Home switcher menu.
    var onOpenPortraitStream: (() -> Void)? = nil
}

@MainActor final class HomeFeedModeSwitcher {
    private var switchTask: Task<Void, Never>?
    private var switchToken: UInt64 = 0
    private(set) var isSwitchInFlight = false
    var didAutoOpenDetail = false
    func switchMode(
        _ mode: HomeFeedMode, viewModel: HomeViewModel, scrollActions: HomeFeedScrollActions,
        nativeRefreshActionStore: HomeNativeRefreshActionStore
    ) {
        guard viewModel.mode != mode else { return }
        scrollActions.requestScrollToTop(animated: false)
        let nativeRefreshAction = nativeRefreshActionStore.action
        startSwitchTask { await viewModel.switchMode(mode, using: nativeRefreshAction) }
    }
    func startSwitchTask(_ operation: @escaping @MainActor () async -> Void) {
        switchTask?.cancel()
        switchToken &+= 1
        let token = switchToken
        isSwitchInFlight = true
        switchTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.switchToken == token {
                    self.isSwitchInFlight = false
                    self.switchTask = nil
                }
            }
            await operation()
        }
    }
    func cancelActiveSwitch() {
        switchTask?.cancel()
        switchTask = nil
        switchToken &+= 1
        isSwitchInFlight = false
    }
    func openDetail(for video: VideoItem, onVideoSelect: ((VideoItem) -> Void)?, appendDetailPath: (VideoItem) -> Void)
    { if let onVideoSelect { onVideoSelect(video) } else { appendDetailPath(video) } }
    func openFirstDetailIfNeeded(
        launch: HomeFeedLaunchConfiguration, detailPathIsEmpty: Bool, videos: [VideoItem],
        appendDetailPath: (VideoItem) -> Void
    ) {
        guard launch.autoOpenDetail, !didAutoOpenDetail, detailPathIsEmpty,
            let video = launch.startVideo ?? videos.first
        else { return }
        didAutoOpenDetail = true
        openDetail(for: video, onVideoSelect: launch.onVideoSelect, appendDetailPath: appendDetailPath)
    }
    deinit { switchTask?.cancel() }
}

@MainActor struct HomeFeedScreenActionStore {
    let preload: HomeFeedPreloadActions
    let mode = HomeFeedModeSwitcher()
    let scroll = HomeFeedScrollActions()
    let nativeRefresh = HomeNativeRefreshActionStore()
    init(preload: HomeFeedPreloadActions = HomeFeedPreloadActions()) {
        self.preload = preload
    }
}

struct HomeView: View {
    @EnvironmentObject private var dependencies: AppDependencies
    @Environment(\.homeTopBarActions) private var topBarActions
    @Environment(\.visibleRootTabs) private var visibleRootTabs
    @Environment(\.hiddenRootMenuPages) private var hiddenRootMenuPages
    @Environment(\.visibleHomePageOptions) private var visibleHomePageOptions
    @Environment(\.defaultHomePageOption) private var defaultHomePageOption
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.usesDuoVerticalBar) private var usesDuoVerticalBar
    @AppStorage(HomePadRefreshButtonPlacement.storageKey) private var padRefreshButtonPlacement: HomePadRefreshButtonPlacement = .defaultValue
    let launchConfiguration: HomeFeedLaunchConfiguration
    let actionStore: HomeFeedScreenActionStore
    private let viewModel: HomeViewModel
    @Binding var detailPath: NavigationPath
    @Binding var pageSelection: HomePageSelection
    @StateObject private var titleState = FeedChromeTitleState()
    @StateObject private var secondaryTitleState = FeedChromeTitleState()
    @StateObject private var dailyPicksTitleState = FeedChromeTitleState()
    @StateObject private var liveFeedHolder = LiveViewModelHolder()
    @StateObject private var dailyPicksHolder = DailyPicksViewModelHolder()
    @State private var secondaryActionStore = HomeFeedScreenActionStore()
    @State private var dailyPicksActionStore = HomeFeedScreenActionStore(
        preload: HomeFeedPreloadActions(sourcePrefix: "dailyPicks", startsPaused: true))
    @State private var observedPrimaryMode: HomeFeedMode
    @State private var channelMotion: PagerIndicatorMotion
    init(
        viewModel: HomeViewModel, detailPath: Binding<NavigationPath>, pageSelection: Binding<HomePageSelection>,
        actionStore: HomeFeedScreenActionStore, launchConfiguration: HomeFeedLaunchConfiguration
    ) {
        self.viewModel = viewModel
        _detailPath = detailPath
        _pageSelection = pageSelection
        self.actionStore = actionStore
        self.launchConfiguration = launchConfiguration
        _observedPrimaryMode = State(initialValue: viewModel.mode)
        let storedPages = HomePageOption.pagerPages(from: LibraryStore.storedVisibleHomePageOptions())
        let initialPage: HomePagerPage =
            switch pageSelection.wrappedValue {
            case .feed(let mode): .feed(mode)
            case .dailyPicks: .dailyPicks
            case .live: .feed(viewModel.mode)
            }
        let initialIndex = storedPages.firstIndex(of: initialPage) ?? 0
        _channelMotion = State(initialValue: PagerIndicatorMotion(initialIndex: initialIndex))
    }
    private var pagerPages: [HomePagerPage] {
        HomePageOption.pagerPages(from: visibleHomePageOptions)
    }
    private var isFeedPage: Bool {
        if case .feed = pageSelection { return true }
        return false
    }
    private var isPagerPage: Bool {
        switch pageSelection {
        case .feed, .dailyPicks: true
        case .live: false
        }
    }
    private var resolvedActivePagerPage: HomePagerPage {
        if case .feed(let mode) = pageSelection, pagerPages.contains(.feed(mode)) { return .feed(mode) }
        if pageSelection == .dailyPicks, pagerPages.contains(.dailyPicks) { return .dailyPicks }
        if pagerPages.contains(.feed(observedPrimaryMode)) { return .feed(observedPrimaryMode) }
        return pagerPages.first ?? .feed(observedPrimaryMode)
    }
    private var activePagerPageBinding: Binding<HomePagerPage> {
        Binding(
            get: { resolvedActivePagerPage },
            set: { next in pageSelection = next.asPageSelection })
    }
    private var resolvedActiveMode: HomeFeedMode {
        if case .feed(let mode) = resolvedActivePagerPage { return mode }
        return observedPrimaryMode
    }
    private func feedViewModel(for mode: HomeFeedMode) -> HomeViewModel {
        if mode == observedPrimaryMode { return viewModel }
        return dependencies.resolveHomeViewModel(for: mode)
    }
    private func screenActionStore(for mode: HomeFeedMode) -> HomeFeedScreenActionStore {
        mode == observedPrimaryMode ? actionStore : secondaryActionStore
    }
    private func chromeTitleState(for mode: HomeFeedMode) -> FeedChromeTitleState {
        mode == observedPrimaryMode ? titleState : secondaryTitleState
    }
    var body: some View {
        let pages = pagerPages
        let usesPager = isPagerPage && pages.count > 1
        let pagerTitles = usesPager ? pages.map(\.title) : []
        let activePagerPage = resolvedActivePagerPage
        let activeSelection: HomePageSelection =
            switch pageSelection {
            case .live: .live
            case .dailyPicks: usesPager ? activePagerPage.asPageSelection : .dailyPicks
            case .feed: usesPager ? activePagerPage.asPageSelection : .feed(observedPrimaryMode)
            }
        let activeTitleState: FeedChromeTitleState =
            switch activeSelection {
            case .feed(let mode): chromeTitleState(for: mode)
            case .dailyPicks: dailyPicksTitleState
            case .live: titleState
            }
        let activeViewModel = feedViewModel(for: usesPager ? resolvedActiveMode : observedPrimaryMode)
        let activeActionStore = screenActionStore(for: usesPager ? resolvedActiveMode : observedPrimaryMode)
        let hiddenTabs = hiddenRootMenuPages ?? AppTab.hiddenDefaultRootPages(visibleTabs: visibleRootTabs)
        let idiom = UIDevice.current.userInterfaceIdiom
        Group {
            switch pageSelection {
            case .live:
                LiveFeedScreenContent(holder: liveFeedHolder)
                    .environment(\.feedChromeTitleState, titleState)
            case .dailyPicks, .feed:
                if usesPager {
                    RetainedPagerDeck(
                        choices: pages,
                        selection: activePagerPageBinding,
                        onProgress: channelMotion.update
                    ) { page in
                        switch page {
                        case .feed(let mode):
                            HomeFeedScreenContent(
                                viewModel: feedViewModel(for: mode),
                                detailPath: $detailPath,
                                actionStore: screenActionStore(for: mode),
                                launchConfiguration: launchConfiguration,
                                onSelectPage: nil,
                                isAtHomeRoot: { detailPath.isEmpty && activeSelection == .feed(mode) },
                                showsFloatingRefreshButton: false
                            )
                            .environment(\.feedChromeTitleState, chromeTitleState(for: mode))
                        case .dailyPicks:
                            DailyPicksScreenContent(
                                holder: dailyPicksHolder,
                                detailPath: $detailPath,
                                actionStore: dailyPicksActionStore,
                                launchConfiguration: launchConfiguration
                            )
                            .environment(\.feedChromeTitleState, dailyPicksTitleState)
                        }
                    }
                    .background {
                        TabBarContentScrollViewBinder()
                            .frame(width: 0, height: 0)
                            .allowsHitTesting(false)
                    }
                } else {
                    switch pageSelection {
                    case .dailyPicks:
                        DailyPicksScreenContent(
                            holder: dailyPicksHolder, detailPath: $detailPath, actionStore: dailyPicksActionStore,
                            launchConfiguration: launchConfiguration)
                            .environment(\.feedChromeTitleState, dailyPicksTitleState)
                    case .feed, .live:
                        HomeFeedScreenContent(
                            viewModel: activeViewModel, detailPath: $detailPath, actionStore: activeActionStore,
                            launchConfiguration: launchConfiguration, onSelectPage: selectPage,
                            isAtHomeRoot: { isFeedPage && detailPath.isEmpty },
                            showsFloatingRefreshButton: false
                        )
                        .environment(\.feedChromeTitleState, activeTitleState)
                    }
                }
            }
        }.contentMargins(.top, idiom == .pad ? 4 : 12, for: .scrollContent)
            .safeAreaPadding(.top, usesDuoVerticalBar ? RootFloatingFeedTitleLayout.inlineTopSafeAreaPadding : 0)
            .overlay(alignment: .bottomTrailing) {
                if isFeedPage && HomeFloatingRefreshPolicy.showsFloatingRefreshButton(
                    userInterfaceIdiom: idiom, placement: padRefreshButtonPlacement)
                {
                    let isCompactWidth = horizontalSizeClass == .compact
                    HomeFloatingRefreshOverlayButton(
                        viewModel: activeViewModel,
                        scrollActions: activeActionStore.scroll
                    )
                    .id(ObjectIdentifier(activeViewModel))
                    .padding(.trailing, isCompactWidth ? 16 : 24)
                    .padding(.bottom, isCompactWidth ? 16 : 24)
                }
            }
            .overlay(alignment: .topLeading) {
                if usesDuoVerticalBar {
                    HomeTitleSwitcherMenu(
                        selection: activeSelection, titleState: activeTitleState, hiddenTabs: hiddenTabs,
                        visibleOptions: visibleHomePageOptions,
                        onSelect: selectPage, onOpenPortraitStream: launchConfiguration.onOpenPortraitStream,
                        onOpenRootPage: topBarActions.onOpenRootPage,
                        channelMotion: usesPager ? channelMotion : nil, pagerTitles: pagerTitles
                    )
                    .padding(.leading, 20)
                }
            }.toolbar {
                HomeTopBar(
                    selection: activeSelection, titleState: activeTitleState,
                    hiddenTabs: hiddenTabs, visibleOptions: visibleHomePageOptions,
                    actions: topBarActions, liveViewModel: activeSelection == .live ? liveFeedHolder.viewModel : nil,
                    dailyPicksViewModel: activeSelection == .dailyPicks ? dailyPicksHolder.viewModel : nil,
                    usesDuoVerticalBar: usesDuoVerticalBar,
                    showsFeedRefreshButton: isFeedPage && HomeFloatingRefreshPolicy.showsTopBarRefreshButton(
                        userInterfaceIdiom: idiom, placement: padRefreshButtonPlacement),
                    isRefreshingFeed: activeViewModel.isRefreshing || activeViewModel.isUserRefreshing,
                    feedRefreshAccessibilityLabel: activeViewModel.mode == .popular ? "刷新热门" : "刷新推荐",
                    onRefreshFeed: {
                        Task {
                            if !activeActionStore.scroll.isAtTop {
                                activeActionStore.scroll.requestScrollToTop(animated: true)
                            }
                            await activeViewModel.refreshFromUserPull()
                        }
                    },
                    onRefreshLive: { Task { await liveFeedHolder.refresh() } }, onSelect: selectPage,
                    onOpenPortraitStream: launchConfiguration.onOpenPortraitStream,
                    channelMotion: usesPager ? channelMotion : nil, pagerTitles: pagerTitles)
            }.toolbarVisibility(.visible, for: .navigationBar).onChange(of: pageSelection) { oldSelection, newSelection in
                let staysInPager =
                    pagerPages.count > 1
                    && oldSelection != .live
                    && newSelection != .live
                if !staysInPager {
                    titleState.reset()
                    secondaryTitleState.reset()
                    dailyPicksTitleState.reset()
                }
            }.onChange(of: visibleHomePageOptions) { _, nextOptions in
                let allowedSelections = nextOptions.compactMap(\.asPageSelection)
                if !allowedSelections.contains(pageSelection) {
                    selectPage(HomePageOption.fallbackBaseFeedPage(for: nextOptions, defaultPage: defaultHomePageOption))
                }
            }.onReceive(viewModel.$mode.removeDuplicates()) { nextMode in
                if observedPrimaryMode != nextMode {
                    observedPrimaryMode = nextMode
                }
            }
    }
    private func selectPage(_ selection: HomePageSelection) {
        pageSelection = selection
        if case .feed(let mode) = selection {
            if pagerPages.count > 1, pagerPages.contains(.feed(mode)) {
                return
            }
            actionStore.mode.switchMode(
                mode, viewModel: feedViewModel(for: mode), scrollActions: actionStore.scroll,
                nativeRefreshActionStore: actionStore.nativeRefresh)
        }
    }
}

struct HomeFeedScreenContent: View {
    @EnvironmentObject private var dependencies: AppDependencies
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appThemeTintColor) private var appTintColor
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.isPagerPageActive) private var isPagerPageActive
    @Environment(\.isPagerPagePrepared) private var isPagerPagePrepared
    @Environment(\.openVideoOwnerRouteAction) private var openVideoOwnerRoute
    @Environment(\.restrictsHomeFeedLayoutToAdaptiveGrid) private var restrictsHomeFeedLayoutToAdaptiveGrid
    @Environment(\.videoCoverAspectRatio) private var videoCoverAspectRatio
    @Environment(\.padGridColumnDensity) private var padGridColumnDensity
    @Environment(\.visibleHomePageOptions) private var visibleHomePageOptions
    @StateObject private var runtimeSettings = HomeRuntimeSettingsStore()
    @ObservedObject var viewModel: HomeViewModel
    @Binding var detailPath: NavigationPath
    let actionStore: HomeFeedScreenActionStore
    let launchConfiguration: HomeFeedLaunchConfiguration
    var onSelectPage: ((HomePageSelection) -> Void)? = nil
    var isAtHomeRoot: () -> Bool = { true }
    var showsFloatingRefreshButton = true
    @State private var viewportState = HomeFeedViewportState()
    private var effectiveLayout: HomeFeedLayout {
        let configuredLayout = runtimeSettings.currentSnapshot(fallback: dependencies.libraryStore).homeFeedLayout
        let base = AdaptiveLayoutPolicy.effectiveHomeFeedLayout(
            configuredLayout, restrictsToAdaptiveGrid: restrictsHomeFeedLayoutToAdaptiveGrid)
        return HomeFeedLayoutMetrics.cardLayout(base, dynamicTypeSize: dynamicTypeSize)
    }
    private func contentActions() -> HomeFeedContentActions {
        let dependencies = self.dependencies
        let feedVideoSelect: ((VideoItem) -> Void)? =
            launchConfiguration.onFeedVideoSelectWithViewModel.map { select in
                { [viewModel, actionStore] video in
                    let intent = StartupTapMeasurementLedger.shared.begin(
                        bvid: video.bvid, cid: video.cid, source: "homeCard")
                    actionStore.preload.pauseVisiblePreload(preserving: video.bvid)
                    StartupAcceptedActionContext.$intent.withValue(intent) {
                        select(video, viewModel.mode, viewModel)
                    }
                }
            }
            ?? launchConfiguration.onFeedVideoSelect.map { select in
                { [viewModel, actionStore] video in
                    let intent=StartupTapMeasurementLedger.shared.begin(bvid: video.bvid, cid: video.cid, source: "homeCard")
                    actionStore.preload.pauseVisiblePreload(preserving: video.bvid)
                    StartupAcceptedActionContext.$intent.withValue(intent){select(video,viewModel.mode)}
                }
            }
        let defaultVideoSelect: ((VideoItem) -> Void)? = launchConfiguration.onVideoSelect.map { select in
            { [actionStore] video in
                let intent=StartupTapMeasurementLedger.shared.begin(bvid: video.bvid, cid: video.cid, source: "homeCard")
                actionStore.preload.pauseVisiblePreload(preserving: video.bvid)
                StartupAcceptedActionContext.$intent.withValue(intent){select(video)}
            }
        }
        return HomeFeedContentActions(
            onVideoSelect: feedVideoSelect ?? defaultVideoSelect,
            onVideoTap: { video in
                let intent=StartupTapMeasurementLedger.shared.begin(bvid:video.bvid,cid:video.cid,source:"homeCard")
                actionStore.preload.pauseVisiblePreload(preserving: video.bvid)
                let liveContext = HomeFeedPreloadContext.current(from: dependencies)
                // The root callback already owns confirmed demand; standalone navigation admits locally.
                if launchConfiguration.onVideoSelect == nil {
                    actionStore.preload.beginPressedPreloadIfNeeded(for: video, context: liveContext,
                        intent: .confirmedDemand)
                }
                viewModel.recordRecommendClick(video)
                StartupAcceptedActionContext.$intent.withValue(intent) {
                    actionStore.mode.openDetail(
                        for: video,onVideoSelect:launchConfiguration.onVideoSelect,
                        appendDetailPath:{detailPath.append($0)})
                }
            }, onVideoPress: { video in
                let liveContext = HomeFeedPreloadContext.current(from: dependencies)
                actionStore.preload.beginPressedPreloadIfNeeded(for: video, context: liveContext)
            },
            onCardAppear: { video, index in
                viewModel.recordRecommendExposure(video, index: index)
                viewModel.scheduleImageLookahead(visibleIndex: index)
            }, onCardDisappear: { video in actionStore.preload.recordCardDisappearance(video) },
            onCardVisibilityChange:{video,index,visible in
                guard visible else{actionStore.preload.recordCardDisappearance(video);return}
                guard isPagerPageActive,detailPath.isEmpty,viewModel.videos.contains(where:{$0.bvid==video.bvid}) else{return}
                actionStore.preload.replaceVisibleFeedRoot(viewModel.videos.first?.bvid ?? "")
                actionStore.preload.recordVisibleCard(video,index:index,context:HomeFeedPreloadContext.current(from:dependencies))
            },
            onLoadMore: { _ in },
            onRetryLoadMore: { await viewModel.retryLoadMore() },
            onRefreshFromLastSeenMarker: { actionStore.scroll.requestProgrammaticRefresh() },
            cardMenuActions: HomeVideoCardMenuActions(
                canAddWatchLater: dependencies.sessionStore.isLoggedIn,
                addToWatchLater: { video in await viewModel.addVideoToWatchLater(video) },
                openOwnerSpace: { owner in
                    if let openVideoOwnerRoute {
                        openVideoOwnerRoute(owner)
                    } else {
                        detailPath.append(owner)
                    }
                },
                onCopyText: { text, toast in
                    UIPasteboard.general.string = text
                    Haptics.success()
                    viewModel.presentTransientSuccessNotice(toast)
                }),
            recommendationFeedback: HomeRecommendationFeedbackPolicy.isAvailable(mode: viewModel.mode)
                ? HomeRecommendationFeedbackActions(
                    canSubmit: viewModel.canSubmitRecommendationFeedback,
                    canSynchronizeBlock: viewModel.canSynchronizeRecommendationBlock,
                    isBusy: viewModel.isSubmittingRecommendationFeedback,
                    submit: viewModel.performRecommendationFeedback, block: viewModel.blockRecommendationUP) : nil)
    }
    var body: some View {
        let layout = effectiveLayout
        let metrics = viewportState.layoutMetrics(
            for: layout, horizontalSizeClass: horizontalSizeClass, coverAspectRatio: videoCoverAspectRatio,
            padGridColumnDensity: padGridColumnDensity, userInterfaceIdiom: UIDevice.current.userInterfaceIdiom)
        let prefetchProfile = metrics.coverPrefetchProfile(displayScale: displayScale)
        let prefetchIdentity = "\(metrics.mode.rawValue)|\(metrics.cardColumnCount)|\(prefetchProfile.cacheIdentity)"
        let idiom = UIDevice.current.userInterfaceIdiom
        let visibleLastSeenMarkerIndex =
            HomeFloatingRefreshPolicy.hidesLastSeenMarkerCard(userInterfaceIdiom: idiom)
            ? nil : viewModel.lastSeenMarkerIndex
        let swipeConfiguration: HomeFeedHorizontalSwipeConfiguration? = onSelectPage.map { onSelectPage in
            HomeFeedHorizontalSwipeConfiguration(
                currentMode: viewModel.mode,
                visibleOptions: visibleHomePageOptions,
                idiom: idiom,
                isDetailPathEmpty: detailPath.isEmpty,
                isBusy: {
                    actionStore.mode.isSwitchInFlight || viewModel.isUserRefreshing || viewModel.isRefreshing
                },
                liveMode: { viewModel.mode },
                isAtHomeRoot: { detailPath.isEmpty && isAtHomeRoot() },
                onCommitMode: { targetMode in
                    Haptics.light()
                    onSelectPage(.feed(targetMode))
                })
        }
        HomeFeedScrollView(
            viewModel: viewModel, viewportState: $viewportState, scrollActions: actionStore.scroll,
            nativeRefreshActionStore: actionStore.nativeRefresh, layout: layout,
            horizontalSwipeConfiguration: swipeConfiguration, allowsPagination: detailPath.isEmpty
        ) {
            HomeFeedContentSection(
                metrics: metrics, cells: viewModel.videoCells, lastSeenMarkerIndex: visibleLastSeenMarkerIndex,
                isLoadingMore: viewModel.state.isLoading && !viewModel.isRefreshing && !viewModel.isUserRefreshing,
                loadMoreErrorMessage: viewModel.loadMoreErrorMessage,
                actions: contentActions(), viewportHeight: viewportState.viewportHeight)
        }.frame(maxWidth: .infinity, maxHeight: .infinity).onChange(of: prefetchIdentity, initial: true) { _, _ in
            viewModel.updateImagePrefetchProfile(prefetchProfile)
        }.background(layout.homeFeedBackground).overlay(alignment: .top) { topBannerOverlay }
            .overlay(alignment: .bottomTrailing) {
                if showsFloatingRefreshButton
                    && HomeFloatingRefreshPolicy.showsFloatingRefreshButton(
                        userInterfaceIdiom: idiom, placement: HomePadRefreshButtonPlacement.stored())
                {
                    let isCompactWidth = horizontalSizeClass == .compact
                    HomeFloatingRefreshOverlayButton(
                        viewModel: viewModel,
                        scrollActions: actionStore.scroll
                    )
                    .padding(.trailing, isCompactWidth ? 16 : 24)
                    .padding(.bottom, isCompactWidth ? 16 : 24)
                }
            }.task(id: isPagerPagePrepared) {
                guard isPagerPagePrepared else { return }
                runtimeSettings.bind(dependencies.libraryStore)
                await viewModel.loadInitial()
                if isPagerPageActive {
                    actionStore.mode.openFirstDetailIfNeeded(
                        launch: launchConfiguration, detailPathIsEmpty: detailPath.isEmpty, videos: viewModel.videos,
                        appendDetailPath: { detailPath.append($0) })
                }
            }.onChange(of: viewModel.videos.first?.id) { _, _ in
                actionStore.preload.replaceVisibleFeedRoot(viewModel.videos.first?.bvid ?? "")
                guard isPagerPageActive else { return }
                actionStore.mode.openFirstDetailIfNeeded(
                    launch: launchConfiguration, detailPathIsEmpty: detailPath.isEmpty, videos: viewModel.videos,
                    appendDetailPath: { detailPath.append($0) })
            }.navigationBarTitleDisplayMode(.inline).onAppear {
                if isPagerPageActive {
                    StageOneBaselineMetricsStore.shared.markHomeFirstInteractive()
                    if detailPath.isEmpty {
                        actionStore.preload.resumeVisiblePreloadIfNeeded(
                            context: HomeFeedPreloadContext.current(from: dependencies))
                    } else {
                        actionStore.preload.pauseVisiblePreload()
                    }
                } else {
                    actionStore.preload.pauseVisiblePreload()
                }
            }.onDisappear {
                actionStore.preload.pauseVisiblePreload()
            }.onChange(of: isPagerPageActive) { _, isActive in
                if isActive {
                    StageOneBaselineMetricsStore.shared.markHomeFirstInteractive()
                    if detailPath.isEmpty {
                        actionStore.preload.resumeVisiblePreloadIfNeeded(
                            context: HomeFeedPreloadContext.current(from: dependencies))
                    } else {
                        actionStore.preload.pauseVisiblePreload()
                    }
                } else {
                    actionStore.preload.pauseVisiblePreload()
                }
            }.onChange(of: detailPath.isEmpty) { _, isEmpty in
                if isEmpty && isPagerPageActive {
                    actionStore.preload.resumeVisiblePreloadIfNeeded(
                        context: HomeFeedPreloadContext.current(from: dependencies))
                } else {
                    actionStore.preload.pauseVisiblePreload()
                }
            }
    }
    private var topBannerOverlay: some View {
        let bannerTransition: AnyTransition =
            reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity)
        return Group {
            if let notice = viewModel.recommendationFeedbackNotice {
                HomeRecommendationFeedbackNoticeView(
                    notice: notice, isUndoing: viewModel.isSubmittingRecommendationFeedback,
                    onUndo: viewModel.canUndoRecommendationFeedback
                        ? { Task { await viewModel.undoLastRecommendationFeedback() } } : nil,
                    onDismiss: {
                        Haptics.light()
                        viewModel.clearRecommendationFeedbackNotice()
                    }
                ).transition(bannerTransition).accessibilityIdentifier(
                    "home.recommendation.feedbackMessage")
            } else if viewModel.pendingColdStartFreshCount > 0 {
                let freshLabel = viewModel.mode == .popular ? "新热门" : "新推荐"
                Button {
                    Haptics.light()
                    viewModel.applyPendingColdStartFreshVideos()
                    actionStore.scroll.requestScrollToTop(animated: !reduceMotion)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.up").font(.caption.weight(.bold)).foregroundStyle(.primary)
                            .accessibilityHidden(true)
                        Text("有 \(viewModel.pendingColdStartFreshCount) 条\(freshLabel)")
                            .font(.subheadline.weight(.semibold)).monospacedDigit()
                    }.foregroundStyle(.primary).padding(.horizontal, 16)
                        .frame(minHeight: HomeTopBannerPresentationPolicy.minimumHitHeight)
                        .biliGlassEffect(interactive: true, in: Capsule())
                        .contentShape(Capsule())
                }.buttonStyle(.plain).padding(.top, 10).transition(bannerTransition)
                    .accessibilityIdentifier("home.coldStart.freshFeedBanner")
            }
        }.animation(reduceMotion ? nil : .smooth(duration: 0.24), value: viewModel.recommendationFeedbackNotice)
            .animation(reduceMotion ? nil : .smooth(duration: 0.24), value: viewModel.pendingColdStartFreshCount > 0)
            .onChange(of: viewModel.pendingColdStartFreshCount) { oldCount, newCount in
                if oldCount == 0, newCount > 0 {
                    let freshLabel = viewModel.mode == .popular ? "新热门" : "新推荐"
                    AccessibilityNotification.Announcement("有 \(newCount) 条\(freshLabel)，可轻点查看").post()
                }
            }
            .task(id: viewModel.recommendationFeedbackNotice) {
                guard let notice = viewModel.recommendationFeedbackNotice else { return }
                AccessibilityNotification.Announcement(notice.message).post()
                let isAssistive = UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning
                let delaySeconds = HomeTopBannerPresentationPolicy.autoDismissSeconds(
                    canUndo: viewModel.canUndoRecommendationFeedback, isAssistiveTechnologyRunning: isAssistive)
                try? await Task.sleep(for: .seconds(delaySeconds))
                if !Task.isCancelled {
                    viewModel.clearRecommendationFeedbackNotice()
                }
            }
    }
}

enum HomeRecommendationFeedbackNotice: Equatable {
    case success(String)
    case failure(String)
    var message: String {
        switch self {
        case .success(let message), .failure(let message): message
        }
    }
}

struct HomeRecommendationFeedbackNoticeView: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.appThemeTintColor) private var appTintColor
    @Environment(\.appThemeSoftBadgeTextColor) private var softBadgeTextColor
    let notice: HomeRecommendationFeedbackNotice
    var isUndoing = false
    var onUndo: (() -> Void)? = nil
    var onDismiss: (() -> Void)? = nil
    private var forcesOpaqueSurface: Bool { colorSchemeContrast == .increased || reduceTransparency }
    var body: some View {
        Group {
            switch notice {
            case .success(let message):
                HStack(spacing: 10) {
                    Button {
                        onDismiss?()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill").font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary).accessibilityHidden(true)
                            Text(message).font(.subheadline.weight(.medium)).foregroundStyle(.primary).lineLimit(2)
                            if onUndo == nil {
                                Image(systemName: "xmark").font(.caption2.weight(.bold)).foregroundStyle(.tertiary)
                                    .accessibilityHidden(true)
                            }
                        }.frame(minHeight: HomeTopBannerPresentationPolicy.minimumHitHeight).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    if let onUndo {
                        Divider().frame(height: 16)
                        Button(action: onUndo) {
                            Text("撤销").font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                                .padding(.horizontal, 12).frame(minHeight: 36).background(
                                    Color(.tertiarySystemFill), in: Capsule()
                                ).padding(.vertical, 4).contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(isUndoing).accessibilityIdentifier("home.recommendation.undo")
                    }
                }.padding(.leading, 14).padding(.trailing, onUndo == nil ? 14 : 6)
                    .frame(minHeight: HomeTopBannerPresentationPolicy.minimumHitHeight)
                    .background {
                        if forcesOpaqueSurface {
                            Capsule().fill(Color(.secondarySystemGroupedBackground))
                        }
                    }
                    .biliGlassEffect(interactive: true, in: Capsule())
                    .overlay {
                        if forcesOpaqueSurface {
                            Capsule().strokeBorder(Color(.separator).opacity(0.5), lineWidth: 1)
                        }
                    }
                    .accessibilityElement(children: .contain).accessibilityLabel(message)
                    .accessibilityAction(named: Text("关闭提示")) { onDismiss?() }
            case .failure(let message):
                Button {
                    onDismiss?()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill").font(.subheadline.weight(.semibold))
                            .foregroundStyle(.orange).accessibilityHidden(true)
                        Text(message).font(.subheadline.weight(.medium)).foregroundStyle(.primary).lineLimit(2)
                        Image(systemName: "xmark").font(.caption2.weight(.bold)).foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }.padding(.horizontal, 14).padding(.vertical, 10)
                        .frame(minHeight: HomeTopBannerPresentationPolicy.minimumHitHeight)
                        .background {
                            if forcesOpaqueSurface {
                                Capsule().fill(Color(.secondarySystemGroupedBackground))
                            }
                        }
                        .biliGlassEffect(interactive: true, in: Capsule())
                        .overlay {
                            if forcesOpaqueSurface {
                                Capsule().strokeBorder(Color(.separator).opacity(0.5), lineWidth: 1)
                            }
                        }
                        .contentShape(Capsule())
                }.buttonStyle(.plain).accessibilityLabel(message).accessibilityHint("轻点关闭提示")
                    .accessibilityAction(named: Text("关闭提示")) { onDismiss?() }
            }
        }.padding(.top, 10).padding(.horizontal, 16)
    }
}

private struct HomeFloatingRefreshOverlayButton: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var viewModel: HomeViewModel
    let scrollActions: HomeFeedScrollActions
    @State private var pendingRefreshTask: Task<Void, Never>?
    @State private var pendingRefreshToken: UInt64 = 0
    private func cancelPendingRefresh() {
        pendingRefreshTask?.cancel()
        pendingRefreshTask = nil
        pendingRefreshToken &+= 1
    }
    var body: some View {
        HomeFloatingRefreshButton(
            isRefreshing: viewModel.isRefreshing || viewModel.isUserRefreshing || pendingRefreshTask != nil,
            accessibilityLabel: viewModel.mode == .popular ? "刷新热门" : "刷新推荐"
        ) {
            guard pendingRefreshTask == nil else { return }
            pendingRefreshToken &+= 1
            let token = pendingRefreshToken
            pendingRefreshTask = Task {
                defer {
                    if pendingRefreshToken == token {
                        pendingRefreshTask = nil
                    }
                }
                if !scrollActions.isAtTop {
                    scrollActions.requestScrollToTop(animated: !reduceMotion)
                    if !reduceMotion {
                        for _ in 0..<16 {
                            if scrollActions.isAtTop || Task.isCancelled { break }
                            try? await Task.sleep(for: .milliseconds(25))
                        }
                    }
                }
                guard !Task.isCancelled else { return }
                await viewModel.refreshFromUserPull()
            }
        }
        .onChange(of: viewModel.mode) { _, _ in
            cancelPendingRefresh()
        }
        .onDisappear {
            cancelPendingRefresh()
        }
    }
}

private struct HomeFloatingRefreshButton: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appThemeTintColor) private var appTintColor
    let isRefreshing: Bool
    var accessibilityLabel: String = "刷新推荐"
    let action: () -> Void
    @State private var spinCount = 0
    var body: some View {
        Button {
            guard !isRefreshing else { return }
            Haptics.light()
            spinCount &+= 1
            action()
        } label: {
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(isRefreshing ? appTintColor : Color.primary)
                .rotationEffect(.degrees(reduceMotion ? 0 : Double(spinCount) * 360))
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.45), value: spinCount)
                .frame(width: 50, height: 50)
                .biliGlassEffect(interactive: true, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(isRefreshing)
        .opacity(isRefreshing ? 0.72 : 1)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier("home.feed.floatingRefreshButton")
    }
}
