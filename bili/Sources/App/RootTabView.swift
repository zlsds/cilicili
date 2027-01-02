import Combine
import CoreSpotlight
import Foundation
import SwiftUI

nonisolated private struct RootDisplayLayoutTraits: Equatable, Sendable {
    let isDuoUnfoldedInnerDisplay, isDuoFoldedCoverDisplay, isDuoVerticalBarSupported,
        restrictsHomeFeedLayoutToAdaptiveGrid, isLandscape: Bool
}

/// Light/dark decisions for the root window. On a video page in light appearance the window is forced dark, so the
/// status bar draws white over the black player, while pages keep rendering in light appearance.
enum RootAppearancePolicy {
    /// The appearance pages render in: the choice in settings, else the device setting.
    static func contentColorScheme(appearanceMode: AppAppearanceMode, systemColorScheme: ColorScheme) -> ColorScheme {
        appearanceMode.preferredColorScheme ?? systemColorScheme
    }
    static func usesVideoStatusBarContrast(
        isRequested: Bool, contentColorScheme: ColorScheme, isDuoInnerDisplay: Bool, isDuoFoldedCoverDisplay: Bool,
        hasKnownSystemAppearance: Bool = true
    ) -> Bool {
        hasKnownSystemAppearance && isRequested && contentColorScheme != .dark && !isDuoInnerDisplay
            && !isDuoFoldedCoverDisplay
    }
    /// The color scheme the root asks of its window; `nil` lets the window follow the device.
    static func windowColorScheme(usesVideoStatusBarContrast: Bool, appearanceMode: AppAppearanceMode) -> ColorScheme? {
        usesVideoStatusBarContrast ? .dark : appearanceMode.preferredColorScheme
    }
}

/// Reads the device's light/dark setting from the screen, which window and view overrides do not reach. The root view's
/// own `@Environment(\.colorScheme)` cannot serve: its `.preferredColorScheme(.dark)` on video pages turns that value
/// dark as well, and taking it for the device setting switched pages to dark appearance.
enum RootSystemAppearance {
    static func colorScheme(for style: UIUserInterfaceStyle) -> ColorScheme? {
        switch style {
        case .dark: .dark
        case .light: .light
        default: nil
        }
    }
    static func colorScheme(in windowScene: UIWindowScene?) -> ColorScheme? {
        guard let windowScene else { return nil }
        return colorScheme(for: windowScene.screen.traitCollection.userInterfaceStyle)
            ?? colorScheme(for: windowScene.traitCollection.userInterfaceStyle)
    }
}

/// Reports the device's light/dark setting when the view joins a window and whenever the window scene's style changes,
/// which still happens while the window itself is overridden.
private struct RootSystemAppearanceObserver: UIViewRepresentable {
    let onChange: (ColorScheme) -> Void
    func makeUIView(context _: Context) -> ObserverView { ObserverView(onChange: onChange) }
    func updateUIView(_ uiView: ObserverView, context _: Context) { uiView.onChange = onChange }
    final class ObserverView: UIView {
        var onChange: (ColorScheme) -> Void
        private weak var observedScene: UIWindowScene?
        private var sceneTraitRegistration: (any UITraitChangeRegistration)?
        init(onChange: @escaping (ColorScheme) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
            backgroundColor = .clear
            isUserInteractionEnabled = false
        }
        @available(*, unavailable) required init?(coder _: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            observe(window?.windowScene)
            scheduleReport()
        }
        private func observe(_ scene: UIWindowScene?) {
            guard observedScene !== scene else { return }
            if let sceneTraitRegistration {
                observedScene?.unregisterForTraitChanges(sceneTraitRegistration)
                self.sceneTraitRegistration = nil
            }
            observedScene = scene
            sceneTraitRegistration = scene?.registerForTraitChanges([UITraitUserInterfaceStyle.self]) {
                [weak self] (_: UIWindowScene, _: UITraitCollection) in self?.scheduleReport()
            }
        }
        /// Reports on the next turn of the main queue so SwiftUI state never changes inside a view update.
        private func scheduleReport() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let scheme = RootSystemAppearance.colorScheme(in: self.window?.windowScene)
                else { return }
                self.onChange(scheme)
            }
        }
    }
}

struct RootTabView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var environmentColorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var isVideoStatusBarContrastRequested = false
    @State private var isPortraitFeedDarkChromeRequested = false
    @State private var hidesPlaybackStatusBar = false
    @State private var videoStatusBarContrastClearTask: Task<Void, Never>?
    @State private var videoStatusBarContrastClearID: UUID?
    @State private var observedSystemColorScheme: ColorScheme? = RootTabView.initialObservedSystemColorScheme()
    @State private var isDuoInnerFullscreenActive = RootTabView.initialDuoDisplayState().isInner
    @State private var isDuoFoldedCoverActive = RootTabView.initialDuoDisplayState().isCover
    @State private var isDuoVerticalBarSupported = RootTabView.initialDuoDisplayState().isVerticalBarSupported
    @State private var restrictsHomeFeedLayoutToAdaptiveGrid = UIDevice.current.userInterfaceIdiom == .pad
    @EnvironmentObject var dependencies: AppDependencies
    @StateObject var runtimeSettings = RootRuntimeSettingsStore()
    @StateObject var homeViewModelHolder = RootHomeViewModelHolder()
    @StateObject var mineViewModelHolder = MineViewModelHolder()
    @StateObject var searchViewModelHolder = SearchViewModelHolder()
    @StateObject var searchBottomAccessoryStore = SearchBottomAccessoryStore()
    @State var hostedRootTabs: [AppTab]?
    @State var openedHiddenRootPage = false
    @State var selectedTab = Self.initialTab == .live ? .home : Self.initialTab.appTab
    @State var homePageSelection: HomePageSelection =
        Self.initialTab == .live
        ? .live
        : (Self.initialTab.appTab == .home ? Self.initialBaseHomeSelection() : .feed(.recommend))
    @State var rootTabScrollRequests: [AppTab: RootTabScrollRequest] = [:]
    @State var homeNavigationPath = NavigationPath()
    @State var searchNavigationPath = NavigationPath()
    @State var dynamicNavigationPath = NavigationPath()
    @State var favoritesNavigationPath = NavigationPath()
    @State var messagesNavigationPath = NavigationPath()
    @State var watchLaterNavigationPath = NavigationPath()
    @State var historyNavigationPath = NavigationPath()
    @State var liveNavigationPath = NavigationPath()
    @State var mineNavigationPath = NavigationPath()
    @State private var padMineSplitColumnVisibility: NavigationSplitViewVisibility = .all
    @State private var padMineSplitPreferredCompactColumn: NavigationSplitViewColumn = .detail
    @State var rootSearchQueryBuffer = ""
    @State var rootSearchActivationRequestID = 0
    @FocusState private var isRootSearchFocused: Bool
    @State var mineSearchQuery = ""
    @FocusState var isMineSearchFocused: Bool
    @State var homeActionStore = HomeFeedScreenActionStore()
    @State var didConsumeStartupVideo = false
    @State var didConsumeStartupLiveRoom = false
    @State var didConsumeStartupUploader = false
    @State var didConsumeDefaultPortraitStreamLaunch = false
    @State private var showsColdLaunchPortraitCurtain = Self.shouldShowColdLaunchPortraitCurtain()
    @State private var defaultPortraitStreamRetryTask: Task<Void, Never>?
    @State var inAppBrowserItem: InAppBrowserItem?
    @State private var playbackLinkResolutionTask:Task<Void,Never>?
    @State private var playbackLinkResolutionID=UUID()
    @State private var startupRouteMeasurementOwner=UUID()
    @State private var playbackLinkIssue:String?
    @State var recentPlaybackPreloadGate = RecentPlaybackPreloadGate()
    @State var homePortraitFeedOpenGate = HomePortraitFeedOpenGate()
    let shouldStartDetail = ProcessInfo.processInfo.arguments.contains("--start-detail")
    let startBVID = Self.argumentValue(after: "--start-bvid")
    let startLiveRoomID = Self.argumentInt(after: "--start-live-room")
    let startUploaderMID = Self.argumentInt(after: "--start-uploader-mid")
    private static func initialBaseHomeSelection() -> HomePageSelection {
        HomePageOption.fallbackBaseFeedPage(
            for: LibraryStore.storedVisibleHomePageOptions(),
            defaultPage: LibraryStore.storedDefaultHomePageOption())
    }
    private static func shouldShowColdLaunchPortraitCurtain() -> Bool {
        let args = ProcessInfo.processInfo.arguments
        let hasLaunchOverride =
            args.contains("--start-detail")
            || argumentValue(after: "--start-bvid") != nil
            || argumentInt(after: "--start-live-room") != nil
            || argumentInt(after: "--start-uploader-mid") != nil
            || initialTab == .live || initialTab.appTab != .home
        return DefaultPortraitStreamLaunchPolicy.shouldShowColdLaunchCurtain(
            hasLaunchOverride: hasLaunchOverride,
            isPhoneIdiom: UIDevice.current.userInterfaceIdiom == .phone,
            defaultPage: LibraryStore.storedDefaultHomePageOption(),
            visibleOptions: LibraryStore.storedVisibleHomePageOptions())
    }
    private static func initialObservedSystemColorScheme() -> ColorScheme? {
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            if let scheme = RootSystemAppearance.colorScheme(in: windowScene) {
                return scheme
            }
        }
        return nil
    }
    private func cancelVideoStatusBarContrastClear() {
        videoStatusBarContrastClearID = nil
        videoStatusBarContrastClearTask?.cancel()
        videoStatusBarContrastClearTask = nil
    }
    private func handleVideoStatusBarContrastPreferenceChange(_ requested: Bool) {
        if requested {
            cancelVideoStatusBarContrastClear()
            if !isVideoStatusBarContrastRequested { isVideoStatusBarContrastRequested = true }
            return
        }
        guard isVideoStatusBarContrastRequested else { return }
        if activeRootNavigationPathIsEmpty,
           let coordinator = Self.activeRootNavigationTransitionCoordinator(
               in: UIApplication.shared.playbackDetailForegroundKeyWindow) {
            scheduleVideoStatusBarContrastClearIfNeeded(coordinator: coordinator)
        } else {
            cancelVideoStatusBarContrastClear()
            isVideoStatusBarContrastRequested = false
        }
    }
    private func scheduleVideoStatusBarContrastClearIfNeeded(
        coordinator: UIViewControllerTransitionCoordinator? = nil
    ) {
        guard isVideoStatusBarContrastRequested, activeRootNavigationPathIsEmpty else { return }
        let transition = coordinator ?? Self.activeRootNavigationTransitionCoordinator(
            in: UIApplication.shared.playbackDetailForegroundKeyWindow)
        if videoStatusBarContrastClearID != nil,
           videoStatusBarContrastClearTask == nil || transition == nil { return }
        let clearID = videoStatusBarContrastClearID ?? UUID()
        videoStatusBarContrastClearID = clearID

        func finish(cancelled: Bool) {
            guard videoStatusBarContrastClearID == clearID else { return }
            cancelVideoStatusBarContrastClear()
            if !cancelled, activeRootNavigationPathIsEmpty {
                isVideoStatusBarContrastRequested = false
            }
        }
        func waitForTransition(_ coordinator: UIViewControllerTransitionCoordinator?) -> Bool {
            guard let coordinator else { return false }
            return coordinator.animate(alongsideTransition: nil) { context in
                let cancelled = context.isCancelled
                Task { @MainActor in finish(cancelled: cancelled) }
            }
        }
        if waitForTransition(transition) {
            videoStatusBarContrastClearTask?.cancel()
            videoStatusBarContrastClearTask = nil
            return
        }
        guard videoStatusBarContrastClearTask == nil else { return }
        videoStatusBarContrastClearTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(350))
            } catch {
                return
            }
            guard !Task.isCancelled, videoStatusBarContrastClearID == clearID else { return }
            videoStatusBarContrastClearTask = nil
            let transition = Self.activeRootNavigationTransitionCoordinator(
                in: UIApplication.shared.playbackDetailForegroundKeyWindow)
            if !waitForTransition(transition) { finish(cancelled: false) }
        }
    }
    private static func activeRootNavigationTransitionCoordinator(in window: UIWindow?)
        -> UIViewControllerTransitionCoordinator?
    {
        guard let root = window?.rootViewController else { return nil }
        func findNavigationController(in vc: UIViewController) -> UINavigationController? {
            if let nav = vc as? UINavigationController { return nav }
            if let tab = vc as? UITabBarController, let selected = tab.selectedViewController {
                return findNavigationController(in: selected)
            }
            if let split = vc as? UISplitViewController {
                let ordered = [
                    split.viewController(for: .secondary),
                    split.viewController(for: .compact),
                    split.viewController(for: .primary),
                ].compactMap { $0 } + split.viewControllers.reversed()
                var fallback: UINavigationController?
                for candidate in ordered {
                    if let found = findNavigationController(in: candidate) {
                        if found.transitionCoordinator != nil { return found }
                        if fallback == nil { fallback = found }
                    }
                }
                return fallback
            }
            for child in vc.children {
                if let found = findNavigationController(in: child) { return found }
            }
            return nil
        }
        return findNavigationController(in: root)?.transitionCoordinator
    }
    private static func initialDuoDisplayState() -> (isInner: Bool, isCover: Bool, isVerticalBarSupported: Bool) {
        let window = UIApplication.shared.playbackDetailForegroundKeyWindow
        let size =
            window?.bounds.size
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.screen.bounds.size
            ?? .zero
        let idiom = window?.traitCollection.userInterfaceIdiom ?? UIDevice.current.userInterfaceIdiom
        let isInner = AdaptiveLayoutPolicy.isDuoUnfoldedInnerDisplay(containerSize: size, userInterfaceIdiom: idiom)
        let isCover = !isInner && AdaptiveLayoutPolicy.isDuoFoldedCoverDisplay(containerSize: size, userInterfaceIdiom: idiom)
        let isVerticalBarSupported = AdaptiveLayoutPolicy.supportsDuoNativeVerticalBar(
            containerSize: size, userInterfaceIdiom: idiom)
        return (isInner, isCover, isVerticalBarSupported)
    }
    /// The device's light/dark setting. `environmentColorScheme` is only a fallback until the observer reports: on
    /// video pages it carries this view's own dark window override.
    private var systemColorScheme: ColorScheme { observedSystemColorScheme ?? environmentColorScheme }
    private func refreshSystemColorScheme() {
        guard
            let scheme = RootSystemAppearance.colorScheme(
                in: UIApplication.shared.playbackDetailForegroundKeyWindow?.windowScene)
        else { return }
        if observedSystemColorScheme != scheme { observedSystemColorScheme = scheme }
    }
    var body: some View {
        let rootSettings = runtimeSettings.currentSnapshot(fallback: dependencies.libraryStore)
        let resolvedContentScheme = RootAppearancePolicy.contentColorScheme(
            appearanceMode: rootSettings.appearanceMode, systemColorScheme: systemColorScheme)
        let hasKnownSystemAppearance =
            rootSettings.appearanceMode != .system || observedSystemColorScheme != nil
        let hasActiveDetailRoute = !activeRootNavigationPathIsEmpty
        let effectivePortraitFeedDarkChrome = hasActiveDetailRoute && isPortraitFeedDarkChromeRequested
        let usesVideoStatusBarContrast = RootAppearancePolicy.usesVideoStatusBarContrast(
            isRequested: isVideoStatusBarContrastRequested || showsColdLaunchPortraitCurtain,
            contentColorScheme: resolvedContentScheme,
            isDuoInnerDisplay: isDuoInnerFullscreenActive, isDuoFoldedCoverDisplay: isDuoFoldedCoverActive,
            hasKnownSystemAppearance: hasKnownSystemAppearance)
        let disablesDuoVerticalBar =
            (isDuoInnerFullscreenActive || isDuoFoldedCoverActive)
            ? rootSettings.duoBarAxis.disablesVerticalBar : false
        let hidesGlobalStatusBar = AdaptiveLayoutPolicy.shouldHideRootBrowsingStatusBar(
            isDuoInnerDisplay: isDuoInnerFullscreenActive, isDuoFoldedCoverDisplay: isDuoFoldedCoverActive,
            hidesPlaybackStatusBar: hidesPlaybackStatusBar)
        let hidesGlobalHomeIndicator = AdaptiveLayoutPolicy.shouldHideRootBrowsingHomeIndicator(
            hidesPlaybackStatusBar: hidesPlaybackStatusBar)
        return rootTabBar.nativeBottomScrollEdgeBlur().overlay {
            InAppMiniPlayerOverlayView(
                coordinator: InAppMiniPlayerCoordinator.shared,
                isTabBarVisible: !hasActiveDetailRoute && visibleRootTabs.count > 1,
                onRestore: { restoreFromInAppMiniPlayer($0) }
            )
            if showsColdLaunchPortraitCurtain {
                PortraitFeedColdLaunchCurtain()
            }
        }.onGeometryChange(for: RootDisplayLayoutTraits.self) { proxy in
            let idiom = UIDevice.current.userInterfaceIdiom
            let window = UIApplication.shared.playbackDetailForegroundKeyWindow
            let isDuoUnfolded =
                AdaptiveLayoutPolicy.isDuoUnfoldedInnerDisplay(containerSize: proxy.size, userInterfaceIdiom: idiom)
                || (window.map {
                    AdaptiveLayoutPolicy.isDuoUnfoldedInnerDisplay(
                        containerSize: $0.bounds.size, userInterfaceIdiom: $0.traitCollection.userInterfaceIdiom)
                } ?? false)
            let isDuoFolded =
                !isDuoUnfolded
                && (AdaptiveLayoutPolicy.isDuoFoldedCoverDisplay(containerSize: proxy.size, userInterfaceIdiom: idiom)
                    || AdaptiveLayoutPolicy.isDuoFoldedCoverDisplay(for: window))
            let restrictsHomeLayout =
                AdaptiveLayoutPolicy.restrictsHomeFeedLayoutToAdaptiveGrid(
                    containerSize: proxy.size, safeAreaInsets: proxy.safeAreaInsets, userInterfaceIdiom: idiom)
                || AdaptiveLayoutPolicy.restrictsHomeFeedLayoutToAdaptiveGrid(for: window)
            let activeSize = (window?.bounds.size).flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil } ?? proxy.size
            let activeIdiom = window?.traitCollection.userInterfaceIdiom ?? idiom
            let supportsVerticalBar = AdaptiveLayoutPolicy.supportsDuoNativeVerticalBar(
                containerSize: activeSize, userInterfaceIdiom: activeIdiom)
            return RootDisplayLayoutTraits(
                isDuoUnfoldedInnerDisplay: isDuoUnfolded, isDuoFoldedCoverDisplay: isDuoFolded,
                isDuoVerticalBarSupported: supportsVerticalBar,
                restrictsHomeFeedLayoutToAdaptiveGrid: restrictsHomeLayout,
                isLandscape: activeSize.width > activeSize.height)
        } action: { nextValue in
            let didChangeDuoDisplayMode = isDuoInnerFullscreenActive != nextValue.isDuoUnfoldedInnerDisplay
            if didChangeDuoDisplayMode { isDuoInnerFullscreenActive = nextValue.isDuoUnfoldedInnerDisplay }
            let didChangeDuoCoverMode = isDuoFoldedCoverActive != nextValue.isDuoFoldedCoverDisplay
            if didChangeDuoCoverMode { isDuoFoldedCoverActive = nextValue.isDuoFoldedCoverDisplay }
            if isDuoVerticalBarSupported != nextValue.isDuoVerticalBarSupported {
                isDuoVerticalBarSupported = nextValue.isDuoVerticalBarSupported
            }
            if restrictsHomeFeedLayoutToAdaptiveGrid != nextValue.restrictsHomeFeedLayoutToAdaptiveGrid {
                restrictsHomeFeedLayoutToAdaptiveGrid = nextValue.restrictsHomeFeedLayoutToAdaptiveGrid
            }
            if didChangeDuoDisplayMode || didChangeDuoCoverMode
                || (!nextValue.isDuoUnfoldedInnerDisplay && nextValue.isLandscape
                    && AppOrientationLock.supportedOrientations == .portrait)
            {
                AppOrientationLock.reconcileDisplayOrientation(
                    in: UIApplication.shared.playbackDetailForegroundKeyWindow?.windowScene)
            }
        }.environment(\.isDuoUnfoldedInnerDisplay, isDuoInnerFullscreenActive).environment(
            \.isDuoFoldedCoverDisplay, isDuoFoldedCoverActive
        ).environment(\.disablesDuoVerticalBar, disablesDuoVerticalBar).environment(
            \.isDuoVerticalBarSupported, isDuoVerticalBarSupported
        ).environment(\.restrictsHomeFeedLayoutToAdaptiveGrid, restrictsHomeFeedLayoutToAdaptiveGrid).adaptiveDuoFullscreenChrome(
            isHidden: disablesDuoVerticalBar, statusBarHidden: hidesGlobalStatusBar,
            persistentOverlaysHidden: hidesGlobalHomeIndicator
        ).background {
            if isDuoInnerFullscreenActive || isDuoFoldedCoverActive || hidesPlaybackStatusBar {
                StatusBarStyleBridge(
                    style: .default, isHidden: hidesGlobalStatusBar, disablesVerticalBar: disablesDuoVerticalBar,
                    hidesHomeIndicator: hidesGlobalHomeIndicator
                ).frame(width: 0, height: 0).allowsHitTesting(false)
            }
        }.environment(\.openVideoAction, openVideo)
            .environment(\.openOfflineVideoRouteAction,openOfflineVideo)
            .environment(\.openReferenceHistoryRouteAction,openReferenceHistory)
            .environment(\.openLiveRoomAction, openLiveRoom).environment(
            \.prewarmVideoRouteAction, beginPlaybackPreload
        ).environment(\.speculateVideoRouteAction, beginSpeculativePlaybackPreload).environment(\.openPgcSeasonRouteAction, openPgcSeasonRoute).environment(
            \.openVideoOwnerRouteAction, openVideoOwnerRoute
        ).environment(\.openAppURLAction, openAppURL).environment(\.appThemeTintColor, rootSettings.appTintColor)
            .environment(\.appThemeTintFillColor, rootSettings.appTintFillColor).environment(
                \.appThemeSoftBadgeTextColor, rootSettings.appSoftBadgeTextColor
            )
            .environment(\.commentBodyCollapseLineLimit, rootSettings.commentBodyCollapseLineLimit).environment(
                \.commentInlineReplyExpandThreshold, rootSettings.commentInlineReplyExpandThreshold
            ).environment(\.videoDetailActionButtonStyle, rootSettings.videoDetailActionButtonStyle).environment(
                \.showsVideoDetailActionCounts, rootSettings.showsVideoDetailActionCounts
            ).environment(
                \.showsVideoCoverDurationBadges, rootSettings.showsVideoCoverDurationBadges
            ).environment(\.showsVideoCoverStats, rootSettings.showsVideoCoverStats).environment(
                \.videoCoverAspectRatio, rootSettings.videoCoverAspectRatio
            ).environment(\.padGridColumnDensity, rootSettings.padGridColumnDensity).environment(
                \.bottomScrollEdgeBlurEnabled, rootSettings.bottomScrollEdgeBlurEnabled
            ).environment(\.oledPureBlackEnabled, rootSettings.oledPureBlackEnabled).environment(
                \.liquidGlassStylePreference, rootSettings.liquidGlassStylePreference
            ).environment(
                \.darkModeCoverDimmingEnabled, rootSettings.darkModeCoverDimmingEnabled
            ).environment(
                \.visibleRootTabs, visibleRootTabs
            ).environment(\.hiddenRootMenuPages, hiddenRootPages).environment(
                \.visibleHomePageOptions, rootSettings.visibleHomePageOptions
            ).environment(
                \.defaultHomePageOption, rootSettings.defaultHomePageOption
            ).environment(
                \.homeTopBarActions, resolvedHomeTopBarActions
            ).environment(
                \.portraitFeedHomeSwitcherActions,
                PortraitFeedHomeSwitcherActions(
                    onSelectHomePage: selectHomePageFromPortraitFeed,
                    onOpenRootPage: selectRootPageFromPortraitFeed,
                    onOpenVideoDetail: openVideoDetailFromPortraitFeed)
            ).environment(
                \.openURL,
                OpenURLAction { url in
                    guard AppLinkRouter.canHandle(url) else { return .systemAction }
                    openAppURL(url)
                    return .handled
                }
            ).environment(
                \.colorScheme, effectivePortraitFeedDarkChrome ? .dark : resolvedContentScheme
            ).preferredColorScheme(
                RootAppearancePolicy.windowColorScheme(
                    usesVideoStatusBarContrast: usesVideoStatusBarContrast,
                    appearanceMode: rootSettings.appearanceMode)
            ).onPreferenceChange(VideoDetailStatusBarContrastPreferenceKey.self) { requested in
                handleVideoStatusBarContrastPreferenceChange(requested)
            }.onPreferenceChange(PortraitFeedDarkNavigationChromePreferenceKey.self) { requested in
                if isPortraitFeedDarkChromeRequested != requested { isPortraitFeedDarkChromeRequested = requested }
            }.onPreferenceChange(PlaybackDetailStatusBarHiddenPreferenceKey.self) { hidden in
                let effectiveHidden = (isDuoInnerFullscreenActive || isDuoFoldedCoverActive) ? false : hidden
                if hidesPlaybackStatusBar != effectiveHidden { hidesPlaybackStatusBar = effectiveHidden }
            }.onChange(of: environmentColorScheme) { _, _ in refreshSystemColorScheme() }.background {
                RootSystemAppearanceObserver { scheme in
                    if observedSystemColorScheme != scheme { observedSystemColorScheme = scheme }
                }.frame(width: 0, height: 0).allowsHitTesting(false).accessibilityHidden(true)
            }.environment(
                \.appContentColorScheme,
                resolvedContentScheme
            ).sheet(item: $inAppBrowserItem) { item in
                InAppBrowserView(url: item.url).ignoresSafeArea().presentationSizing(.page)
                    .appSynchronizedSheetAppearance(colorScheme: resolvedContentScheme)
            }.alert("无法打开播放链接",isPresented:Binding(get:{playbackLinkIssue != nil},set:{if !$0{playbackLinkIssue=nil}})){
                Button("好",role:.cancel){playbackLinkIssue=nil}
            } message:{Text(playbackLinkIssue ?? "")}
            .onOpenURL { url in
                if ["bilibili","cilicili"].contains(url.scheme?.lowercased() ?? ""){openAppURL(url)}
            }.presentsAppUpdateSheet(updateStore: dependencies.appUpdateStore).onAppear {
                refreshSystemColorScheme()
                runtimeSettings.bind(dependencies.libraryStore)
                if AppOrientationLock.supportedOrientations == .portrait {
                    AppOrientationLock.reconcileDisplayOrientation(
                        in: UIApplication.shared.playbackDetailForegroundKeyWindow?.windowScene)
                }
            }.task {
                await Task.yield()
                guard !Task.isCancelled else { return }
                runtimeSettings.bind(dependencies.libraryStore)
                PictureInPictureRestoreCoordinator.shared.restoreHandler = {
                    await restoreVideoPlaybackUIForPictureInPicture($0)
                }
                PictureInPictureRestoreCoordinator.shared.restoreLiveRoomHandler = {
                    await restoreLiveRoomPlaybackUIForPictureInPicture($0)
                }
                hostedRootTabs = visibleRootTabs
                repairSelectedTabIfNeeded(visibleTabs: visibleRootTabs)
                if selectedTab == .search {
                    configureSearchViewModelIfNeeded()
                } else if selectedTab == .mine || selectedTab == .messages {
                    mineViewModelHolder.configure(
                        api: dependencies.api, sessionStore: dependencies.sessionStore,
                        accountMessageService: dependencies.accountMessageService)
                }
                openStartupVideoIfNeeded()
                openStartupLiveRoomIfNeeded()
                openStartupUploaderIfNeeded()
                openDefaultPortraitStreamIfNeeded()
                dependencies.scheduleStartupWorkIfNeeded()
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled else { return }
                AppIconController.apply(dependencies.libraryStore.appIconStyle)
            }.task(id: dependencies.sessionStore.playbackCredentialVersion) {
                await refreshHomeMessageUnreadIfNeeded(deferDuringHomeStartup: true)
            }
            .onChange(of: visibleRootTabs) { _, tabs in
                guard activeRootNavigationPathIsEmpty else { return }
                repairSelectedTabIfNeeded(visibleTabs: tabs)
                hostedRootTabs = tabs
            }.onChange(of: activeRootNavigationPathCount) { oldCount, count in
                if count == 0 || count < oldCount {
                    PrecreatedVideoDetailRouteStore.shared.discardUnclaimed()
                }
                if homePortraitFeedOpenGate.cancel() || count == 0 {
                    recentPlaybackPreloadGate.cancelAdmission()
                }
                if count == 0 {
                    repairSelectedTabIfNeeded(visibleTabs: visibleRootTabs)
                    hostedRootTabs = visibleRootTabs
                    scheduleVideoStatusBarContrastClearIfNeeded()
                } else if oldCount == 0 {
                    cancelVideoStatusBarContrastClear()
                }
            }.onChange(of: selectedTab) { oldTab, tab in
                if activeRootNavigationPathIsEmpty {
                    cancelVideoStatusBarContrastClear()
                    if isVideoStatusBarContrastRequested { isVideoStatusBarContrastRequested = false }
                }
                PrecreatedVideoDetailRouteStore.shared.discardUnclaimed()
                cancelPlaybackLinkResolution()
                homePortraitFeedOpenGate.cancel()
                recentPlaybackPreloadGate.cancelAdmission()
                if tab == .search {
                    configureSearchViewModelIfNeeded()
                } else {
                    isRootSearchFocused = false
                }
                if tab == .mine || tab == .messages {
                    mineViewModelHolder.configure(
                        api: dependencies.api, sessionStore: dependencies.sessionStore,
                        accountMessageService: dependencies.accountMessageService)
                }
                if tab != .mine { isMineSearchFocused = false }
                dependencies.libraryStore.syncDynamicFeedLayoutModeOnTabSelectionChange(
                    from: oldTab, to: tab, isDynamicDetailPresented: !dynamicNavigationPath.isEmpty)
            }.onChange(of: homePageSelection) { _, _ in
                if homePortraitFeedOpenGate.cancel() { recentPlaybackPreloadGate.cancelAdmission() }
            }.onChange(of: rootSearchActivationRequestID) { _, _ in
                if selectedTab == .search, searchNavigationPath.isEmpty { isRootSearchFocused = true }
            }.onChange(of: searchNavigationPath.count) { _, count in if count > 0 { isRootSearchFocused = false } }
            .onChange(of: mineNavigationPath.count) { _, count in
                if count > 0 {
                    isMineSearchFocused = false
                    if UIDevice.current.userInterfaceIdiom == .pad {
                        padMineSplitPreferredCompactColumn = .detail
                    }
                }
            }
            .onChange(of: isRootSearchFocused) { _, isFocused in searchBottomAccessoryStore.isSearchFocused = isFocused
            }.onChange(of: searchViewModelHolder.viewModel?.query) { _, query in rootSearchQueryBuffer = query ?? "" }
            .onChange(of: runtimeSettings.appIconStyle) { _, style in AppIconController.apply(style) }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active {
                    homePortraitFeedOpenGate.cancel()
                    recentPlaybackPreloadGate.cancelAdmission()
                }
                switch phase {
                case .active:
                    refreshSystemColorScheme()
                    openDefaultPortraitStreamIfNeeded()
                    Task { await refreshHomeMessageUnreadIfNeeded(deferDuringHomeStartup: true) }
                case .background:
                    InAppMiniPlayerCoordinator.shared.handleSceneBackground()
                    Task { await VideoPreloadCenter.shared.cancelMediaWarmups(clearCache: false) }
                default: break
                }
            }.onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)) { _ in
                cancelMediaWarmupsIfEnvironmentConstrained()
            }.onReceive(NotificationCenter.default.publisher(for: Notification.Name.NSProcessInfoPowerStateDidChange)) {
                _ in cancelMediaWarmupsIfEnvironmentConstrained()
            }.onReceive(NotificationCenter.default.publisher(for: .biliPlaybackNetworkClassDidChange)) { _ in
                cancelMediaWarmupsIfEnvironmentConstrained()
            }.onReceive(
                NotificationCenter.default.publisher(for: .ciliciliAppIntentNavigation).receive(on: DispatchQueue.main)
            ) { notification in
                guard let destination = CiliciliAppIntentDestination.from(notification: notification) else { return }
                switch destination {
                case .search:
                    let canFocusSearch = isAvailableRootTab(.search)
                    selectAvailableRootTab(.search)
                    if canFocusSearch {
                        rootSearchActivationRequestID &+= 1
                    }
                case .watchLater:
                    if visibleRootTabs.contains(.watchLater) {
                        selectAvailableRootTab(.watchLater)
                    } else {
                        selectRootPageFromMenu(.watchLater)
                    }
                case .dynamics:
                    if visibleRootTabs.contains(.dynamic) {
                        selectAvailableRootTab(.dynamic)
                    } else {
                        selectRootPageFromMenu(.dynamic)
                    }
                }
            }.onContinueUserActivity(CSSearchableItemActionType) { activity in
                if let bvid = CiliciliSpotlightIndexer.bvid(from: activity) {
                    openVideo(Self.seedVideo(bvid: bvid))
                }
            }
    }
    private var rootTabBar: some View {
        let rootSettings = runtimeSettings.currentSnapshot(fallback: dependencies.libraryStore)
        let appTintColor = rootSettings.appTintColor
        let showsTabBarLabels = rootSettings.showsTabBarLabels
        return Group {
            if displayedRootTabs == [.home] {
                rootTabSlot(.home).tint(appTintColor)
            } else {
                TabView(selection: tabSelection) {
                    ForEach(displayedRootTabs.filter { $0 != .search }) { tab in
                        let tabIcon = tab.tabBarIconImage(isSelected: selectedTab == tab, showsLabel: showsTabBarLabels)
                        if tab == .messages {
                            Tab(value: tab) {
                                rootTabSlot(tab).tint(appTintColor)
                            } label: {
                                if showsTabBarLabels {
                                    Label {
                                        Text(tab.title)
                                    } icon: {
                                        Image(uiImage: tabIcon)
                                    }
                                    .accessibilityIdentifier(tab.tabBarIdentity)
                                } else {
                                    Image(uiImage: tabIcon)
                                        .accessibilityLabel(tab.title)
                                        .accessibilityIdentifier(tab.tabBarIdentity)
                                }
                            }.badge(
                                dependencies.sessionStore.isLoggedIn ? mineViewModelHolder.totalUnreadMessageCount : 0)
                        } else {
                            Tab(value: tab) {
                                rootTabSlot(tab).tint(appTintColor)
                            } label: {
                                if showsTabBarLabels {
                                    Label {
                                        Text(tab.title)
                                    } icon: {
                                        Image(uiImage: tabIcon)
                                    }
                                    .accessibilityIdentifier(tab.tabBarIdentity)
                                } else {
                                    Image(uiImage: tabIcon)
                                        .accessibilityLabel(tab.title)
                                        .accessibilityIdentifier(tab.tabBarIdentity)
                                }
                            }
                        }
                    }
                    if displayedRootTabs.contains(.search) {
                        Tab(value: AppTab.search, role: .search) {
                            searchRootTabNavigationStack(detailPath: rootNavigationPathBinding(for: .search))
                                .tint(appTintColor)
                        }
                    }
                }.tabViewSearchActivation(.searchTabSelection).adaptiveRootTabViewStyle()
                    .tint(appTintColor)
            }
        }.toolbarVisibility(visibleRootTabs.count == 1 ? .hidden : .automatic, for: .tabBar)
            .tabBarMinimizeBehavior(runtimeSettings.minimizesTabBarOnScroll ? .onScrollDown : .never)
    }
    private func rootTabSlot(_ tab: AppTab) -> some View {
        let page = tab == .home && isShowingHiddenRootPage ? selectedTab : tab
        return Group {
            if UIDevice.current.userInterfaceIdiom == .pad, page == .mine {
                padMineSplitRootTab(
                    detailPath: rootNavigationPathBinding(for: .mine), showsPageSwitcher: page != tab
                )
            } else {
                rootTabNavigationStack(
                    for: page, detailPath: rootNavigationPathBinding(for: page), showsPageSwitcher: page != tab
                )
            }
        }.id(page)
    }
    @ViewBuilder private func padMineSplitRootTab(
        detailPath: Binding<NavigationPath>, showsPageSwitcher: Bool
    ) -> some View {
        let rootSettings = runtimeSettings.currentSnapshot(fallback: dependencies.libraryStore)
        let disablesDuoVerticalBar =
            (isDuoInnerFullscreenActive || isDuoFoldedCoverActive)
            ? rootSettings.duoBarAxis.disablesVerticalBar : false
        let hidesGlobalStatusBar = AdaptiveLayoutPolicy.shouldHideRootBrowsingStatusBar(
            isDuoInnerDisplay: isDuoInnerFullscreenActive, isDuoFoldedCoverDisplay: isDuoFoldedCoverActive,
            hidesPlaybackStatusBar: hidesPlaybackStatusBar)
        let navigationBarColorScheme = RootAppearancePolicy.contentColorScheme(
            appearanceMode: rootSettings.appearanceMode, systemColorScheme: systemColorScheme)
        let effectiveRoute = MineSplitPaneLayout.resolvedWideRoute(
            selected: mineViewModelHolder.selectedWideRoute,
            isWideSplit: horizontalSizeClass == .regular,
            isLoggedIn: dependencies.sessionStore.isLoggedIn)
        let hiddenSwitcher: RootHiddenPageSwitcher? =
            showsPageSwitcher
            ? RootHiddenPageSwitcher(
                currentPage: .mine,
                pages: [.home] + hiddenRootPages,
                homeOptions: HomePageOption.homeMenuOptions(
                    from: rootSettings.visibleHomePageOptions, allowsPortraitStream: true),
                onSelect: { selectRootPageFromMenu($0) },
                onSelectHomeOption: { selectHomeOptionFromHiddenPage($0) }
            ) : nil
        NavigationSplitView(
            columnVisibility: $padMineSplitColumnVisibility,
            preferredCompactColumn: $padMineSplitPreferredCompactColumn
        ) {
            MinePadSidebarView(
                holder: mineViewModelHolder,
                searchText: $mineSearchQuery,
                isSearchFocused: $isMineSearchFocused,
                selectedRoute: effectiveRoute,
                onSelectRoute: { next in
                    isMineSearchFocused = false
                    if !detailPath.wrappedValue.isEmpty {
                        detailPath.wrappedValue.removeLast(detailPath.wrappedValue.count)
                    }
                    mineViewModelHolder.selectedWideRoute = next
                    padMineSplitPreferredCompactColumn = .detail
                }
            )
            .environment(\.isRootTabContent, true)
            .environment(\.rootTabScrollRequest, rootTabScrollRequests[.mine])
            .environment(\.padGridColumnDensity, rootSettings.padGridColumnDensity)
            .environment(\.bottomScrollEdgeBlurEnabled, rootSettings.bottomScrollEdgeBlurEnabled)
            .toolbarColorScheme(navigationBarColorScheme, for: .navigationBar)
            .toolbar {
                if let switcher = hiddenSwitcher {
                    ToolbarItem(placement: .topBarLeading) {
                        Menu {
                            if let onSelectHomeOption = switcher.onSelectHomeOption, !switcher.homeOptions.isEmpty {
                                Section {
                                    ForEach(switcher.homeOptions) { option in
                                        Button {
                                            Haptics.light()
                                            onSelectHomeOption(option)
                                        } label: {
                                            Label(option.title, systemImage: option.systemImage)
                                        }
                                    }
                                }
                            }
                            let rootPages = switcher.pages.filter { $0 != .home }
                            if !rootPages.isEmpty {
                                Section {
                                    ForEach(rootPages) { page in
                                        Button {
                                            if page != switcher.currentPage { Haptics.light() }
                                            switcher.onSelect(page)
                                        } label: {
                                            Label(
                                                page.title,
                                                systemImage: page == switcher.currentPage
                                                    ? "checkmark"
                                                    : (page == .mine ? "slider.horizontal.3" : page.systemImage))
                                        }
                                    }
                                }
                            }
                        } label: {
                            Label("切换页面", systemImage: "line.3.horizontal")
                        }
                        .tint(.primary)
                        .accessibilityIdentifier("root.hiddenPageSwitcher")
                    }
                }
            }
        } detail: {
            NavigationStack(path: detailPath) {
                attachRootDestinations(
                    to: padMineSplitDetailContent(
                        route: effectiveRoute,
                        rootSettings: rootSettings,
                        navigationBarColorScheme: navigationBarColorScheme,
                        disablesDuoVerticalBar: disablesDuoVerticalBar,
                        hidesGlobalStatusBar: hidesGlobalStatusBar
                    ),
                    detailPath: detailPath,
                    usesTransparentPlaybackNavigationBar: true,
                    navigationBarColorScheme: navigationBarColorScheme,
                    disablesDuoVerticalBar: disablesDuoVerticalBar,
                    hidesGlobalStatusBar: hidesGlobalStatusBar
                )
            }
            .navigationHistoryStack(
                path: detailPath, rootTitle: effectiveRoute?.navigationDisplayTitle ?? AppTab.mine.title
            )
        }
        .navigationSplitViewStyle(.balanced)
        .onAppear {
            if mineViewModelHolder.selectedWideRoute == nil {
                mineViewModelHolder.selectedWideRoute = MineSplitPaneLayout.defaultWideRoute(
                    isLoggedIn: dependencies.sessionStore.isLoggedIn)
            }
        }
        .onChange(of: horizontalSizeClass) { _, nextSizeClass in
            if nextSizeClass == .regular, mineViewModelHolder.selectedWideRoute == nil {
                mineViewModelHolder.selectedWideRoute = MineSplitPaneLayout.defaultWideRoute(
                    isLoggedIn: dependencies.sessionStore.isLoggedIn)
            }
        }
        .coordinatesRootTabBarTransitions(
            isDetailPresented: !detailPath.wrappedValue.isEmpty, hidesRootTabBar: visibleRootTabs.count == 1,
            tabBarColorScheme: navigationBarColorScheme,
            displayedTabs: displayedRootTabs, showsTabBarLabels: rootSettings.showsTabBarLabels,
            onRootTabTap: selectedTab == .mine ? { tabSelection.wrappedValue = showsPageSwitcher ? .home : .mine } : nil,
            capturesSelectedTabTap: showsPageSwitcher, isSearchTab: false
        )
    }
    @ViewBuilder private func padMineSplitDetailContent(
        route: MineOverlayRoute?,
        rootSettings: RootRuntimeSettingsSnapshot,
        navigationBarColorScheme: ColorScheme?,
        disablesDuoVerticalBar: Bool,
        hidesGlobalStatusBar: Bool
    ) -> some View {
        Group {
            if let route {
                let ownsLibraryNativeTitle = route == .history || route == .favorites || route == .watchLater
                RootMineNavigationDestination(
                    route: route, holder: mineViewModelHolder, libraryStore: dependencies.libraryStore,
                    sessionStore: dependencies.sessionStore, api: dependencies.api, embedded: true
                )
                .id(route)
                .environment(\.mineSplitPaneHorizontalInset, 16)
                .navigationTitle(route.navigationDisplayTitle)
                .navigationBarTitleDisplayMode(.inline)
                .toolbarBackground(.automatic, for: .navigationBar)
                .toolbarVisibility(.visible, for: .navigationBar)
                .toolbar {
                    if !ownsLibraryNativeTitle {
                        ToolbarItem(placement: .principal) {
                            Text(route.navigationDisplayTitle)
                                .font(.headline)
                                .foregroundStyle(.primary)
                                .accessibilityAddTraits(.isHeader)
                                .accessibilityIdentifier("mine.split.detailTitle")
                        }
                    }
                }
            } else {
                ContentUnavailableView("请选择项目", systemImage: "sidebar.right")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(.systemGroupedBackground))
            }
        }
        .adaptiveDuoFullscreenChrome(
            isHidden: disablesDuoVerticalBar, statusBarHidden: hidesGlobalStatusBar,
            persistentOverlaysHidden: hidesPlaybackStatusBar
        )
        .environment(\.padGridColumnDensity, rootSettings.padGridColumnDensity)
        .environment(\.bottomScrollEdgeBlurEnabled, rootSettings.bottomScrollEdgeBlurEnabled)
        .environment(\.rootTabScrollRequest, nil)
        .toolbarColorScheme(navigationBarColorScheme, for: .navigationBar)
    }
    private func attachRootDestinations<Content: View>(
        to content: Content, detailPath: Binding<NavigationPath>, usesTransparentPlaybackNavigationBar: Bool,
        navigationBarColorScheme: ColorScheme?, disablesDuoVerticalBar: Bool, hidesGlobalStatusBar: Bool
    ) -> some View {
        content.navigationDestination(for: MineOverlayRoute.self) { route in
            RootMineNavigationDestination(
                route: route, holder: mineViewModelHolder, libraryStore: dependencies.libraryStore,
                sessionStore: dependencies.sessionStore, api: dependencies.api
            ).adaptiveDuoFullscreenChrome(
                isHidden: disablesDuoVerticalBar, statusBarHidden: hidesGlobalStatusBar,
                persistentOverlaysHidden: hidesPlaybackStatusBar
            ).toolbarColorScheme(
                navigationBarColorScheme, for: .navigationBar
            ).navigationHistoryTitle(route.navigationDisplayTitle)
        }.navigationDestination(for: FavoriteFolderRoute.self) { route in
            Group {
                if let viewModel = mineViewModelHolder.viewModel {
                    FavoriteFolderContentPage(folder: route.folder, viewModel: viewModel)
                } else {
                    ProgressView().bottomBarBackButton()
                }
            }.environment(\.isRootTabContent, false).adaptiveDuoFullscreenChrome(
                isHidden: disablesDuoVerticalBar, statusBarHidden: hidesGlobalStatusBar,
                persistentOverlaysHidden: hidesPlaybackStatusBar
            ).toolbarColorScheme(navigationBarColorScheme, for: .navigationBar).navigationHistoryTitle(
                route.folder.displayTitle)
        }.navigationDestination(for: UploaderFavoriteFolderRoute.self) { route in
            UploaderFavoriteFolderContentPage(folder: route.folder).bottomBarBackButton()
                .environment(\.isRootTabContent, false).adaptiveDuoFullscreenChrome(
                    isHidden: disablesDuoVerticalBar, statusBarHidden: hidesGlobalStatusBar,
                    persistentOverlaysHidden: hidesPlaybackStatusBar
                ).toolbarColorScheme(navigationBarColorScheme, for: .navigationBar).navigationHistoryTitle(
                    route.folder.displayTitle)
        }.navigationDestination(for: UploaderSpaceLibraryRoute.self) { route in
            UploaderSpaceLibraryPage(owner: route.owner, kind: route.kind).bottomBarBackButton()
                .environment(\.isRootTabContent, false).adaptiveDuoFullscreenChrome(
                    isHidden: disablesDuoVerticalBar, statusBarHidden: hidesGlobalStatusBar,
                    persistentOverlaysHidden: hidesPlaybackStatusBar
                ).toolbarColorScheme(navigationBarColorScheme, for: .navigationBar).navigationHistoryTitle(
                    route.kind.title)
        }.navigationDestination(for: AccountMessageCenterRoute.self) { route in
            Group {
                if let viewModel = mineViewModelHolder.accountMessageViewModel {
                    route.destinationView(viewModel: viewModel)
                } else {
                    ProgressView().bottomBarBackButton()
                }
            }.environment(\.isRootTabContent, false).adaptiveDuoFullscreenChrome(
                isHidden: disablesDuoVerticalBar, statusBarHidden: hidesGlobalStatusBar,
                persistentOverlaysHidden: hidesPlaybackStatusBar
            ).toolbarColorScheme(navigationBarColorScheme, for: .navigationBar).navigationHistoryTitle(
                route.navigationTitle)
        }.videoDestinations(
            usesTransparentNavigationBar: usesTransparentPlaybackNavigationBar,
            navigationBarColorScheme: navigationBarColorScheme
        ).dynamicDetailDestinations(path: detailPath, api: dependencies.api)
    }
    @ViewBuilder private func rootTabNavigationStack(
        for tab: AppTab, detailPath: Binding<NavigationPath>, showsPageSwitcher: Bool
    ) -> some View {
        let rootSettings = runtimeSettings.currentSnapshot(fallback: dependencies.libraryStore)
        let disablesDuoVerticalBar =
            (isDuoInnerFullscreenActive || isDuoFoldedCoverActive)
            ? rootSettings.duoBarAxis.disablesVerticalBar : false
        let hidesGlobalStatusBar = AdaptiveLayoutPolicy.shouldHideRootBrowsingStatusBar(
            isDuoInnerDisplay: isDuoInnerFullscreenActive, isDuoFoldedCoverDisplay: isDuoFoldedCoverActive,
            hidesPlaybackStatusBar: hidesPlaybackStatusBar)
        let usesTransparentPlaybackNavigationBar =
            [.home, .mine, .search, .live, .favorites, .messages, .watchLater, .history].contains(tab)
            || (tab == .dynamic
                && (rootSettings.visibleDynamicFeedKinds.count > 1
                    || rootSettings.visibleDynamicFeedLayoutModes.count > 1 || showsPageSwitcher))
        let navigationBarColorScheme = RootAppearancePolicy.contentColorScheme(
            appearanceMode: rootSettings.appearanceMode, systemColorScheme: systemColorScheme)
        let usesPadNativeRootChrome =
            UIDevice.current.userInterfaceIdiom == .pad
            && !showsPageSwitcher
            && (tab == .history || tab == .dynamic)
        NavigationStack(path: detailPath) {
            attachRootDestinations(
                to: rootTabContentWithChrome(for: tab, detailPath: detailPath).adaptiveDuoFullscreenChrome(
                    isHidden: disablesDuoVerticalBar, statusBarHidden: hidesGlobalStatusBar,
                    persistentOverlaysHidden: hidesPlaybackStatusBar
                ).environment(\.padGridColumnDensity, rootSettings.padGridColumnDensity)
                    .environment(\.bottomScrollEdgeBlurEnabled, rootSettings.bottomScrollEdgeBlurEnabled)
                    .environment(\.rootTabScrollRequest, rootTabScrollRequests[tab]).environment(
                    \.showsHiddenRootPageSwitcher, showsPageSwitcher
                ).environment(
                    \.rootHiddenPageSwitcher,
                    showsPageSwitcher
                        ? RootHiddenPageSwitcher(
                            currentPage: tab,
                            pages: [.home] + hiddenRootPages,
                            homeOptions: HomePageOption.homeMenuOptions(
                                from: rootSettings.visibleHomePageOptions, allowsPortraitStream: true),
                            onSelect: { selectRootPageFromMenu($0) },
                            onSelectHomeOption: { selectHomeOptionFromHiddenPage($0) }
                        ) : nil
                ).toolbarBackground(usesPadNativeRootChrome ? .automatic : .hidden, for: .navigationBar)
                    .toolbarColorScheme(
                        navigationBarColorScheme, for: .navigationBar
                    ).navigationTitle(usesPadNativeRootChrome ? tab.title : "").navigationHistoryTitle(tab.title)
                    .toolbarTitleDisplayMode(.inline),
                detailPath: detailPath, usesTransparentPlaybackNavigationBar: usesTransparentPlaybackNavigationBar,
                navigationBarColorScheme: navigationBarColorScheme, disablesDuoVerticalBar: disablesDuoVerticalBar,
                hidesGlobalStatusBar: hidesGlobalStatusBar)
        }.coordinatesRootTabBarTransitions(
            isDetailPresented: !detailPath.wrappedValue.isEmpty, hidesRootTabBar: visibleRootTabs.count == 1,
            tabBarColorScheme: navigationBarColorScheme,
            displayedTabs: displayedRootTabs, showsTabBarLabels: rootSettings.showsTabBarLabels,
            onRootTabTap: selectedTab == tab ? { tabSelection.wrappedValue = showsPageSwitcher ? .home : tab } : nil,
            capturesSelectedTabTap: showsPageSwitcher, isSearchTab: false
        ).navigationHistoryStack(path: detailPath, rootTitle: tab.title)
    }
    private func searchRootTabNavigationStack(detailPath: Binding<NavigationPath>) -> some View {
        let rootSettings = runtimeSettings.currentSnapshot(fallback: dependencies.libraryStore)
        let disablesDuoVerticalBar =
            (isDuoInnerFullscreenActive || isDuoFoldedCoverActive)
            ? rootSettings.duoBarAxis.disablesVerticalBar : false
        let hidesGlobalStatusBar = AdaptiveLayoutPolicy.shouldHideRootBrowsingStatusBar(
            isDuoInnerDisplay: isDuoInnerFullscreenActive, isDuoFoldedCoverDisplay: isDuoFoldedCoverActive,
            hidesPlaybackStatusBar: hidesPlaybackStatusBar)
        let navigationBarColorScheme = RootAppearancePolicy.contentColorScheme(
            appearanceMode: rootSettings.appearanceMode, systemColorScheme: systemColorScheme)
        let isPadIdiom = UIDevice.current.userInterfaceIdiom == .pad
        return NavigationStack(path: detailPath) {
            attachRootDestinations(
                to: SearchView(
                    holder: searchViewModelHolder, accessoryStore: searchBottomAccessoryStore,
                    searchText: rootSearchQueryBinding, isSearchFocused: $isRootSearchFocused,
                    activationRequestID: rootSearchActivationRequestID, usesTabBarSearchIntegration: true,
                    onSubmit: submitRootSearch
                ).environment(\.isRootTabContent, true).adaptiveDuoFullscreenChrome(
                    isHidden: disablesDuoVerticalBar, statusBarHidden: hidesGlobalStatusBar,
                    persistentOverlaysHidden: hidesPlaybackStatusBar
                ).environment(\.padGridColumnDensity, rootSettings.padGridColumnDensity)
                    .environment(\.bottomScrollEdgeBlurEnabled, rootSettings.bottomScrollEdgeBlurEnabled)
                    .environment(\.rootTabScrollRequest, rootTabScrollRequests[.search]).environment(
                    \.showsHiddenRootPageSwitcher, false
                ).environment(\.rootHiddenPageSwitcher, nil)
                    .toolbarBackground(isPadIdiom ? .automatic : .hidden, for: .navigationBar)
                    .toolbarColorScheme(navigationBarColorScheme, for: .navigationBar)
                    .navigationTitle(isPadIdiom ? AppTab.search.title : "")
                    .navigationHistoryTitle(AppTab.search.title).toolbarTitleDisplayMode(.inline).searchable(
                        text: rootSearchQueryBinding,
                        placement: .automatic,
                        prompt: searchViewModelHolder.viewModel?.searchPrompt ?? "搜索"
                    ).searchPresentationToolbarBehavior(.avoidHidingContent).searchFocused($isRootSearchFocused)
                    .onSubmit(of: .search) {
                        isRootSearchFocused = false
                        submitRootSearch()
                    }, detailPath: detailPath, usesTransparentPlaybackNavigationBar: true,
                navigationBarColorScheme: navigationBarColorScheme, disablesDuoVerticalBar: disablesDuoVerticalBar,
                hidesGlobalStatusBar: hidesGlobalStatusBar
            ).coordinatesRootTabBarTransitions(
                isDetailPresented: !detailPath.wrappedValue.isEmpty, hidesRootTabBar: visibleRootTabs.count == 1,
                tabBarColorScheme: navigationBarColorScheme,
                displayedTabs: displayedRootTabs, showsTabBarLabels: rootSettings.showsTabBarLabels,
                onRootTabTap: selectedTab == .search ? { tabSelection.wrappedValue = .search } : nil,
                capturesSelectedTabTap: false, isSearchTab: false)
        }.navigationHistoryStack(path: detailPath, rootTitle: AppTab.search.title)
    }
    private var resolvedHomeTopBarActions: HomeTopBarActions {
        HomeTopBarActions(
            accountMessageViewModel: mineViewModelHolder.accountMessageViewModel,
            onOpenProfile: {
                if dependencies.sessionStore.isLoggedIn, let user = dependencies.sessionStore.user,
                    let mid = user.mid, mid > 0
                {
                    openVideoOwnerRoute(VideoOwner(mid: mid, name: user.uname ?? "", face: user.face))
                } else {
                    openMineOverlayRoute(.accountManagement)
                }
            },
            onOpenMessages: { openMineOverlayRoute(.accountMessages) },
            onOpenRootPage: selectRootPageFromMenu)
    }
    @ViewBuilder private func rootTabContentWithChrome(for tab: AppTab, detailPath: Binding<NavigationPath>)
        -> some View
    {
        Group {
            if tab == .home {
                rootTabContent(for: tab, detailPath: detailPath).environment(
                    \.homeTopBarActions, resolvedHomeTopBarActions)
            } else {
                rootTabContent(for: tab, detailPath: detailPath)
            }
        }.environment(\.isRootTabContent, true)
    }
    @ViewBuilder private func rootTabContent(for tab: AppTab, detailPath: Binding<NavigationPath>) -> some View {
        switch tab {
        case .home:
            let initialMode: HomeFeedMode =
                Self.initialBaseHomeSelection() == .feed(.popular) ? .popular : .recommend
            let viewModel =
                homeViewModelHolder.viewModel
                ?? dependencies.resolveHomeViewModel(for: initialMode)
            HomeView(
                viewModel: viewModel, detailPath: detailPath, pageSelection: $homePageSelection,
                actionStore: homeActionStore,
                launchConfiguration: HomeFeedLaunchConfiguration(
                    autoOpenDetail: shouldAutoOpenDetail, startVideo: startBVID.map(Self.seedVideo),
                    onVideoSelect: openVideo,
                    onFeedVideoSelectWithViewModel: { video, mode, sourceViewModel in
                        openHomeFeedVideo(video, mode: mode, sourceViewModel: sourceViewModel)
                    },
                    onOpenPortraitStream: { openPortraitSwipeFeed() })
            ).onAppear {
                if homeViewModelHolder.viewModel == nil {
                    homeViewModelHolder.viewModel = viewModel
                }
            }
        case .dynamic: DynamicView()
        case .favorites: rootAccountLibraryTabContent(kind: .favorites)
        case .messages: rootAccountMessagesTabContent()
        case .watchLater: rootAccountLibraryTabContent(kind: .watchLater)
        case .history: rootAccountLibraryTabContent(kind: .history)
        case .live: LiveView()
        case .mine:
            MineView(
                holder: mineViewModelHolder, searchText: $mineSearchQuery, isSearchFocused: $isMineSearchFocused,
                hasBackButton: !detailPath.wrappedValue.isEmpty, onOpenRoute: openMineOverlayRoute)
        case .search:
            SearchView(
                holder: searchViewModelHolder, accessoryStore: searchBottomAccessoryStore,
                searchText: rootSearchQueryBinding, isSearchFocused: $isRootSearchFocused,
                activationRequestID: rootSearchActivationRequestID,
                usesTabBarSearchIntegration: displayedRootTabs.contains(.search), onSubmit: submitRootSearch)
        }
    }
    @ViewBuilder private func rootAccountLibraryTabContent(kind: AccountLibraryKind) -> some View {
        if let viewModel = mineViewModelHolder.viewModel {
            AccountLibraryListPage(kind: kind, viewModel: viewModel)
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(.systemBackground)).task {
                mineViewModelHolder.configure(
                    api: dependencies.api, sessionStore: dependencies.sessionStore,
                    accountMessageService: dependencies.accountMessageService)
            }
        }
    }
    @ViewBuilder private func rootAccountMessagesTabContent() -> some View {
        if let viewModel = mineViewModelHolder.accountMessageViewModel {
            AccountMessageCenterView(viewModel: viewModel)
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(.systemBackground)).task {
                mineViewModelHolder.configure(
                    api: dependencies.api, sessionStore: dependencies.sessionStore,
                    accountMessageService: dependencies.accountMessageService)
            }
        }
    }
    private func cancelMediaWarmupsIfEnvironmentConstrained() {
        let environment = PlaybackEnvironment.current
        guard environment.shouldPreferConservativePlayback || environment.isThermallyElevated else { return }
        Task { await VideoPreloadCenter.shared.cancelMediaWarmups(clearCache: false) }
    }
    private var rootSearchQueryBinding: Binding<String> {
        Binding(
            get: { rootSearchQueryBuffer },
            set: { query in
                if rootSearchQueryBuffer != query{cancelPlaybackLinkResolution()}
                rootSearchQueryBuffer = query
                guard let viewModel = searchViewModelHolder.viewModel, viewModel.query != query else { return }
                viewModel.query = query
                viewModel.queryChanged()
            })
    }
    private func configureSearchViewModelIfNeeded() {
        searchViewModelHolder.configure(api: dependencies.api)
        guard let viewModel = searchViewModelHolder.viewModel else { return }
        if !rootSearchQueryBuffer.isEmpty, viewModel.query != rootSearchQueryBuffer {
            viewModel.query = rootSearchQueryBuffer
            viewModel.queryChanged()
        } else {
            rootSearchQueryBuffer = viewModel.query
        }
    }
    private func submitRootSearch() {
        guard let viewModel = searchViewModelHolder.viewModel else { return }
        let keyword = viewModel.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return }
        isRootSearchFocused = false
        let classified=BiliSearchSubmission.classifyInput(keyword)
        let explicitURL=URL(string:keyword).map(AppLinkRouter.unwrappedExternalURL)
        let typedScheme=explicitURL.flatMap(BiliSearchSubmission.classifyURL)
        let submission=typedScheme ?? classified.submission
        let sourceURL=typedScheme != nil ? explicitURL:classified.sourceURL
        if submission == .keyword {
            cancelPlaybackLinkResolution()
            Task { await viewModel.search(keyword) }
        } else {
            startPlaybackLinkResolution(searchQuery:keyword){api in
                await AppLinkRouter.playbackDestination(for:submission,sourceURL:sourceURL,api:api)
            }
        }
    }
    var activeRootNavigationPathIsEmpty: Bool { activeRootNavigationPath.wrappedValue.isEmpty }
    var activeRootNavigationPathCount: Int { activeRootNavigationPath.wrappedValue.count }
    func appendActiveRootRoute<Route: Hashable>(_ route: Route) { activeRootNavigationPath.wrappedValue.append(route) }
    private var activeRootNavigationPath: Binding<NavigationPath> { rootNavigationPathBinding(for: selectedTab) }
    private func rootNavigationPathBinding(for tab: AppTab) -> Binding<NavigationPath> {
        switch tab {
        case .home: $homeNavigationPath
        case .search: $searchNavigationPath
        case .dynamic: $dynamicNavigationPath
        case .favorites: $favoritesNavigationPath
        case .messages: $messagesNavigationPath
        case .watchLater: $watchLaterNavigationPath
        case .history: $historyNavigationPath
        case .live: $liveNavigationPath
        case .mine: $mineNavigationPath
        }
    }
    private func refreshHomeMessageUnreadIfNeeded(deferDuringHomeStartup: Bool = false) async {
        if deferDuringHomeStartup, selectedTab == .home {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            let foregroundDelay = await ResourceLoadingForegroundPriorityGate.shared.backgroundDelayNanoseconds(
                for: .home)
            if foregroundDelay > 0 { try? await Task.sleep(nanoseconds: foregroundDelay) }
            guard !Task.isCancelled else { return }
        }
        mineViewModelHolder.configure(
            api: dependencies.api, sessionStore: dependencies.sessionStore,
            accountMessageService: dependencies.accountMessageService)
        guard dependencies.sessionStore.isLoggedIn,
            let accountMessageViewModel = mineViewModelHolder.accountMessageViewModel
        else { return }
        await accountMessageViewModel.refreshUnread()
    }
    var shouldAutoOpenDetail: Bool { !didConsumeStartupVideo && shouldStartDetail && startBVID == nil }
    func openStartupVideoIfNeeded() {
        if !didConsumeStartupVideo, let startBVID { openVideo(Self.seedVideo(bvid: startBVID)) }
    }
    func openStartupLiveRoomIfNeeded() {
        guard !didConsumeStartupLiveRoom, let startLiveRoomID else { return }
        didConsumeStartupLiveRoom = true
        DispatchQueue.main.async { openLiveRoomFromLink(Self.seedLiveRoom(roomID: startLiveRoomID)) }
    }
    func openStartupUploaderIfNeeded() {
        guard !didConsumeStartupUploader, let startUploaderMID, startUploaderMID > 0 else { return }
        didConsumeStartupUploader = true
        selectAvailableRootTab(.home)
        DispatchQueue.main.async { openVideoOwnerRoute(Self.seedUploader(mid: startUploaderMID)) }
    }
    func openDefaultPortraitStreamIfNeeded() {
        let hasLaunchOverride =
            shouldStartDetail || startBVID != nil || startLiveRoomID != nil || startUploaderMID != nil
            || Self.initialTab == .live || Self.initialTab.appTab != .home
        let isOnHomeRoot = selectedTab == .home && homeNavigationPath.isEmpty && activeRootNavigationPathIsEmpty
        let decision = DefaultPortraitStreamLaunchPolicy.decision(
            didConsume: didConsumeDefaultPortraitStreamLaunch,
            hasLaunchOverride: hasLaunchOverride,
            isOnHomeRoot: isOnHomeRoot,
            defaultPage: dependencies.libraryStore.defaultHomePageOption,
            visibleOptions: dependencies.libraryStore.visibleHomePageOptions,
            isSceneActive: scenePhase == .active,
            hasForegroundKeyWindow: UIApplication.shared.playbackDetailForegroundKeyWindow != nil)
        switch decision {
        case .skipAndConsume:
            defaultPortraitStreamRetryTask?.cancel()
            defaultPortraitStreamRetryTask = nil
            didConsumeDefaultPortraitStreamLaunch = true
            dismissColdLaunchPortraitCurtain(afterNextFrame: false)
        case .waitForActiveWindow:
            guard defaultPortraitStreamRetryTask == nil else { return }
            defaultPortraitStreamRetryTask = Task { @MainActor in
                defer { defaultPortraitStreamRetryTask = nil }
                for _ in 0..<20 {
                    try? await Task.sleep(for: .milliseconds(50))
                    guard !Task.isCancelled, !didConsumeDefaultPortraitStreamLaunch else { return }
                    if scenePhase == .active, UIApplication.shared.playbackDetailForegroundKeyWindow != nil {
                        openDefaultPortraitStreamIfNeeded()
                        return
                    }
                }
                dismissColdLaunchPortraitCurtain(afterNextFrame: false)
            }
        case .launchNow:
            defaultPortraitStreamRetryTask?.cancel()
            defaultPortraitStreamRetryTask = nil
            didConsumeDefaultPortraitStreamLaunch = true
            openPortraitSwipeFeed(suppressPushAnimation: true) {
                dismissColdLaunchPortraitCurtain(afterNextFrame: true)
            }
        }
    }
    private func dismissColdLaunchPortraitCurtain(afterNextFrame: Bool) {
        guard showsColdLaunchPortraitCurtain else { return }
        if afterNextFrame {
            DispatchQueue.main.async {
                if showsColdLaunchPortraitCurtain {
                    showsColdLaunchPortraitCurtain = false
                }
            }
        } else {
            showsColdLaunchPortraitCurtain = false
        }
    }
    func selectHomePageFromPortraitFeed(_ selection: HomePageSelection) {
        homePageSelection = selection
        if case .feed(let mode) = selection {
            if let viewModel = homeViewModelHolder.viewModel {
                let pagerPages = HomePageOption.pagerPages(from: dependencies.libraryStore.visibleHomePageOptions)
                if pagerPages.count <= 1 || !pagerPages.contains(.feed(mode)) {
                    homeActionStore.mode.switchMode(
                        mode, viewModel: viewModel, scrollActions: homeActionStore.scroll,
                        nativeRefreshActionStore: homeActionStore.nativeRefresh)
                }
            } else {
                homeViewModelHolder.viewModel = dependencies.resolveHomeViewModel(for: mode)
            }
        }
        if selectedTab != .home {
            selectAvailableRootTab(.home)
        }
    }
    func selectRootPageFromPortraitFeed(_ tab: AppTab) {
        homePortraitFeedOpenGate.cancel()
        recentPlaybackPreloadGate.cancelAdmission()
        AppOrientationLock.restorePortrait()
        ActivePlaybackCoordinator.shared.stopActivePlayback()
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if !homeNavigationPath.isEmpty {
                homeNavigationPath.removeLast(homeNavigationPath.count)
            }
            selectRootPageFromMenu(tab)
        }
    }
    func selectHomeOptionFromHiddenPage(_ option: HomePageOption) {
        if option == .portraitStream {
            showsColdLaunchPortraitCurtain = true
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                openedHiddenRootPage = false
                selectedTab = .home
            }
            DispatchQueue.main.async {
                openPortraitSwipeFeed(suppressPushAnimation: true) {
                    dismissColdLaunchPortraitCurtain(afterNextFrame: true)
                }
            }
            return
        }
        if let selection = option.asPageSelection {
            selectHomePageFromPortraitFeed(selection)
        }
        selectRootPageFromMenu(.home)
    }
    func openVideoDetailFromPortraitFeed(_ video: VideoItem, resumeTime: TimeInterval?) {
        openVideoPayload(
            video: video, route: .portraitDetail(PortraitFeedDetailRoute(video: video, initialResumeTime: resumeTime)),
            traceSource: "openVideoDetailFromPortraitFeed")
    }
    func openAppURL(_ url: URL) {
        if AppLinkRouter.isHomeDeepLink(url) {
            returnToHomeFromDeepLink()
            return
        }
        guard AppLinkRouter.canHandle(url) else { return }
        startPlaybackLinkResolution{api in await AppLinkRouter.destination(for:url,api:api)}
    }
    private func returnToHomeFromDeepLink() {
        PrecreatedVideoDetailRouteStore.shared.discardUnclaimed()
        cancelPlaybackLinkResolution()
        homePortraitFeedOpenGate.cancel()
        recentPlaybackPreloadGate.cancelAdmission()
        AppOrientationLock.restorePortrait()
        if InAppMiniPlayerCoordinator.shared.activeSession != nil {
            InAppMiniPlayerCoordinator.shared.close(flushHistory: true)
        }
        if SystemMiniPlayerCoordinator.shared.activeSession != nil {
            SystemMiniPlayerCoordinator.shared.stopActiveMiniPlayer(flushHistory: true)
        }
        ActivePlaybackCoordinator.shared.flushActivePlaybackHistory()
        ActivePlaybackCoordinator.shared.stopActivePlayback()
        let poppedCount = activeRootNavigationPathCount
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if !homeNavigationPath.isEmpty { homeNavigationPath.removeLast(homeNavigationPath.count) }
            if !searchNavigationPath.isEmpty { searchNavigationPath.removeLast(searchNavigationPath.count) }
            if !dynamicNavigationPath.isEmpty { dynamicNavigationPath.removeLast(dynamicNavigationPath.count) }
            if !favoritesNavigationPath.isEmpty { favoritesNavigationPath.removeLast(favoritesNavigationPath.count) }
            if !messagesNavigationPath.isEmpty { messagesNavigationPath.removeLast(messagesNavigationPath.count) }
            if !watchLaterNavigationPath.isEmpty { watchLaterNavigationPath.removeLast(watchLaterNavigationPath.count) }
            if !historyNavigationPath.isEmpty { historyNavigationPath.removeLast(historyNavigationPath.count) }
            if !liveNavigationPath.isEmpty { liveNavigationPath.removeLast(liveNavigationPath.count) }
            if !mineNavigationPath.isEmpty { mineNavigationPath.removeLast(mineNavigationPath.count) }
            inAppBrowserItem = nil
            playbackLinkIssue = nil
            selectAvailableRootTab(.home)
        }
        PlayerMetricsLog.record(.manifestStage, metricsID: "home",
            message: "deepLinkHomeReturn poppedCount=\(poppedCount) remainingDepth=\(activeRootNavigationPathCount)")
    }
    private func cancelPlaybackLinkResolution(){
        playbackLinkResolutionTask?.cancel();playbackLinkResolutionTask=nil;playbackLinkResolutionID=UUID()
    }
    private func startPlaybackLinkResolution(searchQuery:String?=nil,
        resolve:@escaping @MainActor(BiliAPIClient) async -> AppLinkDestination){
        cancelPlaybackLinkResolution()
        let id=playbackLinkResolutionID,tab=selectedTab,pathCount=activeRootNavigationPathCount,api=dependencies.api
        let identity=UploaderSpaceRequestIdentity(api.requestSnapshot(purpose:.playback))
        playbackLinkResolutionTask=Task{@MainActor in
            let destination=await resolve(api)
            guard !Task.isCancelled,playbackLinkResolutionID==id,selectedTab==tab,activeRootNavigationPathCount==pathCount,
                  identity==UploaderSpaceRequestIdentity(api.requestSnapshot(purpose:.playback)),
                  searchQuery==nil || searchViewModelHolder.viewModel?.query.trimmingCharacters(in:.whitespacesAndNewlines)==searchQuery else{
                if case .videoPart(let route)=destination {route.macReferenceReceipt?.retire()}
                if case .referencePending(_,let pending,_)=destination {pending.retire()}
                return
            }
            playbackLinkResolutionTask=nil
            routeAppLinkDestination(destination)
        }
    }
    func routeAppLinkDestination(_ destination: AppLinkDestination) {
        switch destination {
        case .video(let video): openVideoPayload(video:video,route:.video(video),traceSource:"directVideo",acceptsAction:false)
        case .referencePending(let video,let pending,let anchor):
            guard pending.ownerAuthority.isLive else{pending.retire();return}
            openVideoPayload(video:video,route:.referenceCard(video,pending,anchor),traceSource:"macReferenceShared",
                prewarmsStartup:false,acceptsAction:false,confirmedAdmissionOverride:pending.confirmedAt)
        case .videoPart(let route):
            if let reference=route.macReferenceReceipt {
                guard reference.isCurrent(),
                      !InAppMiniPlayerCoordinator.shared.hasRetainedSession(for:route.video),
                      !SystemMiniPlayerCoordinator.shared.hasRetainedSession(for:route.video) else{
                    reference.retire()
                    playbackLinkIssue="Mac 参考后端要求新的冷播放窗口"
                    return
                }
                openVideoPayload(video:route.video,route:.part(route),traceSource:"macReferenceShared",
                    prewarmsStartup:false,acceptsAction:reference.isCardDemand,confirmedAdmissionOverride:reference.confirmedAt)
            }else{
                openVideoPayload(video:route.video,route:.part(route),traceSource:"directVideoPart",prewarmsStartup:false,acceptsAction:false)
            }
        case .videoComment(let route): openVideoPayload(video:route.video,route:.comment(route),traceSource:"directVideoComment",acceptsAction:false)
        case .pgc(let route):openPgcSeasonRoute(route)
        case .playbackUnavailable(let message):playbackLinkIssue=message
        case .liveRoom(let room): openLiveRoomFromLink(room)
        case .user(let owner): openVideoOwnerRoute(owner)
        case .article(let route): pushRootRoute(route)
        case .browser(let url): inAppBrowserItem = InAppBrowserItem(url: url)
        }
    }
    func openPgcSeasonRoute(_ route:PgcSeasonRoute) {
        if MacReferencePlaybackMode.isEnabled {
            startPlaybackLinkResolution{api in await AppLinkRouter.referencePGCDestination(route,api:api)}
            return
        }
        pushRootRoute(route)
    }
    func openVideoOwnerRoute(_ owner: VideoOwner) { if owner.mid > 0 { pushRootRoute(owner) } }
    private func pushRootRoute<Route: Hashable>(_ route: Route) {
        AppOrientationLock.restorePortrait()
        withAnimation(.smooth(duration: 0.30)) { appendActiveRootRoute(route) }
    }
    func openLiveRoomFromLink(_ room: LiveRoom) {
        AppOrientationLock.restorePortrait()
        InAppMiniPlayerCoordinator.shared.prepareForOpeningLiveRoom(room)
        SystemMiniPlayerCoordinator.shared.prepareForOpeningLiveRoom(room)
        if room.roomID > 0, LiveRoomStartupAvailability.from(room.liveStatus).allowsSpeculativeStreamRequest,
            !SystemMiniPlayerCoordinator.shared.hasRetainedLiveSession(for: room.roomID) {
            LiveRoomPreloadCenter.shared.beginPreload(
                roomID: room.roomID,
                quality: dependencies.libraryStore.effectivePreferredLiveQuality,
                api: dependencies.api
            )
        }
        if !activeRootNavigationPathIsEmpty { ActivePlaybackCoordinator.shared.stopActivePlayback() }
        withAnimation(.smooth(duration: 0.30)) {
            if homePageSelection != .live { homePageSelection = .live }
            selectAvailableRootTab(.home)
            appendActiveRootRoute(room)
        }
    }
    func openLiveRoom(_ room: LiveRoom) {
        AppOrientationLock.restorePortrait()
        InAppMiniPlayerCoordinator.shared.prepareForOpeningLiveRoom(room)
        SystemMiniPlayerCoordinator.shared.prepareForOpeningLiveRoom(room)
        if room.roomID > 0, LiveRoomStartupAvailability.from(room.liveStatus).allowsSpeculativeStreamRequest,
            !SystemMiniPlayerCoordinator.shared.hasRetainedLiveSession(for: room.roomID) {
            LiveRoomPreloadCenter.shared.beginPreload(
                roomID: room.roomID,
                quality: dependencies.libraryStore.effectivePreferredLiveQuality,
                api: dependencies.api
            )
        }
        if !activeRootNavigationPathIsEmpty { ActivePlaybackCoordinator.shared.stopActivePlayback() }
        withAnimation(.smooth(duration: 0.30)) { appendActiveRootRoute(room) }
    }
    func openMineOverlayRoute(_ route: MineOverlayRoute) {
        withAnimation(.smooth(duration: 0.30)) { appendActiveRootRoute(route) }
    }
    func openVideo(_ video: VideoItem) { openVideoPayload(video: video, route: .video(video), traceSource: "openVideo") }
    func openReferenceHistory(_ video:VideoItem,_ cid:Int,_ target:Double,_ sourceRequest:CloudHistoryReadRequest) {
        guard MacReferencePlaybackMode.isEnabled else{openVideo(video);return}
        cancelPlaybackLinkResolution()
        recentPlaybackPreloadGate.cancelAdmission()
        do{
            let pending=try SystemMiniPlayerCoordinator.beginReferenceHistorySuccessor(
                coordinator:dependencies.api.macReferenceCoordinator,video:video,cid:cid,target:target,sourceRequest:sourceRequest)
            openVideoPayload(video:video,route:.referenceCard(video,pending,nil),traceSource:"macReferenceHistory",
                prewarmsStartup:false,acceptsAction:true,confirmedAdmissionOverride:pending.confirmedAt)
        }catch{
            playbackLinkIssue="参考后端历史续播请求失败：\(error.localizedDescription)"
        }
    }
    /// Taps in the home feed (Issue #78). Only "推荐" honors the home video playback mode; every other entry
    /// point, including "热门", deep links, startup restore and picture-in-picture restore, keeps `openVideo`.
    func openHomeFeedVideo(_ video: VideoItem, mode: HomeFeedMode, sourceViewModel: HomeViewModel? = nil) {
        let playbackMode = dependencies.libraryStore.homeVideoPlaybackMode
        let resolvedHomeViewModel: HomeViewModel? =
            sourceViewModel
            ?? (homeViewModelHolder.viewModel?.mode == mode
                ? homeViewModelHolder.viewModel
                : (homeViewModelHolder.viewModel != nil ? dependencies.resolveHomeViewModel(for: mode) : nil))
        guard mode == .recommend, playbackMode != .classic, HomePortraitPlaybackPolicy.isEligible(video),
            HomePortraitPlaybackPolicy.isEligibleEnvironment(
                window: UIApplication.shared.playbackDetailForegroundKeyWindow),
            let homeViewModel = resolvedHomeViewModel,
            homeViewModel.mode == .recommend
        else {
            openVideo(video)
            return
        }
        let metadataRatio = HomePortraitPlaybackPolicy.metadataAspectRatio(for: video)
        if playbackMode == .portrait || metadataRatio != nil {
            if HomePortraitPlaybackPolicy.opensPortraitFeed(mode: playbackMode, aspectRatio: metadataRatio) {
                openPortraitFeed(startingAt: video, source: homeViewModel, allowsVerticalPaging: false)
            } else {
                openVideo(video)
            }
            return
        }
        let gate = homePortraitFeedOpenGate
        guard let token = gate.begin(video.bvid) else { return }
        let preferredQuality = dependencies.libraryStore.effectivePreferredVideoQuality
        // At this point the card action has committed, not merely been pressed.
        // Existing 1.2s gate coalesces the later openVideoPayload admission.
        let admission = InAppMiniPlayerCoordinator.shared.hasRetainedSession(for: video)
            || SystemMiniPlayerCoordinator.shared.hasRetainedSession(for: video)
            ? nil : schedulePlaybackPreload(for: video)
        // Retained B (or an ineligible target) opens no new demand: invalidate any stale A lease
        // now so it cannot enqueue during the ratio wait. Retained playback itself is untouched.
        if admission == nil { recentPlaybackPreloadGate.cancelAdmission() }
        Task { @MainActor in
            // Wait only until the actor enqueues the chosen target. No network result is awaited here.
            await admission?.value
            let ratio = await HomePortraitPlaybackPolicy.resolvedAspectRatio(
                for: video, preferredQuality: preferredQuality)
            guard gate.consume(token), selectedTab == .home, homeNavigationPath.isEmpty,
                homePageSelection == .feed(.recommend),
                homeViewModel.mode == .recommend, dependencies.libraryStore.homeVideoPlaybackMode == .automatic
            else { return }
            if HomePortraitPlaybackPolicy.opensPortraitFeed(mode: .automatic, aspectRatio: ratio),
                HomePortraitPlaybackPolicy.isEligibleEnvironment(
                    window: UIApplication.shared.playbackDetailForegroundKeyWindow)
            {
                openPortraitFeed(startingAt: video, source: homeViewModel, allowsVerticalPaging: false)
            } else {
                openVideo(video)
            }
        }
    }
    /// Opens the dedicated 「视频流」 mode from the Home switcher menu: plays Bilibili's official Story
    /// recommendation stream (`/x/v2/feed/index/story`) with continuous up/down swiping and falls back to the
    /// portrait recommend stream if Story fails or returns empty.
    func openPortraitSwipeFeed(suppressPushAnimation: Bool = false, onComplete: (() -> Void)? = nil) {
        guard HomePortraitPlaybackPolicy.isPortraitSwipeFeedEligibleEnvironment(
            window: UIApplication.shared.playbackDetailForegroundKeyWindow)
        else {
            onComplete?()
            return
        }
        let homeViewModel = homeViewModelHolder.viewModel
        let libraryStore = dependencies.libraryStore
        let verticalOnly = libraryStore.portraitFeedVerticalOnlyEnabled
        let gate = homePortraitFeedOpenGate
        guard let token = gate.begin("__portrait_swipe_feed__") else {
            onComplete?()
            return
        }
        recentPlaybackPreloadGate.cancelAdmission()
        let blockedMIDs = libraryStore.blockedHomeRecommendationUPMIDs
        let filterConfiguration = libraryStore.videoRecommendationFilterConfiguration
        let api = dependencies.api
        Task { @MainActor in
            defer { onComplete?() }
            func filterStoryPage(_ raw: [VideoItem]) -> [VideoItem] {
                let filtered = VideoRecommendationFilter.filtered(
                    HomeRecommendationFeedbackPolicy.filtered(raw, blockedMIDs: blockedMIDs),
                    configuration: filterConfiguration, context: .feed)
                return PortraitFeedPagingPolicy.eligibleItems(filtered, verticalOnly: verticalOnly)
            }

            let usesStoryStream = PortraitFeedStreamSourcePreference.usesStoryStream(
                preference: libraryStore.portraitFeedStreamSourcePreference,
                isLoggedIn: dependencies.sessionStore.isLoggedIn,
                guestModeEnabled: libraryStore.guestModeEnabled)
            var storyPool: [VideoItem] = []
            var nextStoryDisplayID = 2
            var didFetchStorySuccessfully = false
            if usesStoryStream {
                if let page1 = try? await api.fetchStoryRecommendFeed(displayID: 1) {
                    didFetchStorySuccessfully = true
                    storyPool = filterStoryPage(page1)
                }
                if didFetchStorySuccessfully, storyPool.isEmpty,
                    let page2 = try? await api.fetchStoryRecommendFeed(displayID: 2)
                {
                    storyPool = filterStoryPage(page2)
                    nextStoryDisplayID = 3
                }
            }

            var pool = storyPool
            var streamKind: PortraitFeedStreamKind = .story(initialDisplayID: nextStoryDisplayID, seedAID: nil)
            var didFallbackFromStory = false
            var candidateSource: HomeViewModel? = nil
            if pool.isEmpty {
                if usesStoryStream {
                    didFallbackFromStory = true
                    dependencies.homeRecommendDiagnosticsStore.recordStoryFallback(
                        reason: didFetchStorySuccessfully ? "过滤后无可用视频（已切换普通推荐）" : "Story 接口请求失败（已切换普通推荐）")
                }
                var existingCandidates = PortraitFeedPagingPolicy.eligibleItems(homeViewModel?.portraitFeedVideos ?? [])
                if existingCandidates.isEmpty {
                    let snapshotContext = HomeFeedSnapshotContext(
                        mode: .recommend,
                        guestModeEnabled: libraryStore.guestModeEnabled,
                        recommendSource: libraryStore.homeRecommendFeedSourcePreference,
                        accountIdentityKey: dependencies.sessionStore.recommendCacheIdentityKey(
                            guestModeEnabled: libraryStore.guestModeEnabled))
                    if let cachedSnapshot = await HomeFeedSnapshotStorage.shared.load(context: snapshotContext) {
                        existingCandidates = PortraitFeedPagingPolicy.eligibleItems(cachedSnapshot.videos)
                    }
                }
                pool = existingCandidates
                if pool.isEmpty {
                    let coordinator = HomeFeedPageCoordinator(
                        api: api, libraryStore: libraryStore, recommendCursorScope: .portraitFeed)
                    coordinator.resetCursor(for: .recommend)
                    pool = (try? await coordinator.fetchCurrentPage(for: .recommend, existingIDs: [])) ?? []
                    pool = PortraitFeedPagingPolicy.eligibleItems(pool)
                }
                if verticalOnly {
                    pool = await PortraitFeedRecommendProvider.hydrateMissingDimensionsIfNeeded(pool, api: api)
                    let verticalPool = pool.filter { PortraitFeedPagingPolicy.isVerticalVideo($0) }
                    if !verticalPool.isEmpty { pool = verticalPool }
                }
                streamKind = .recommend
                candidateSource = homeViewModelHolder.viewModel ?? homeViewModel
            }

            guard gate.consume(token), selectedTab == .home, homeNavigationPath.isEmpty,
                HomePortraitPlaybackPolicy.isPortraitSwipeFeedEligibleEnvironment(
                    window: UIApplication.shared.playbackDetailForegroundKeyWindow),
                let first = pool.first
            else { return }
            openPortraitFeed(
                startingAt: first, candidates: pool, source: candidateSource,
                allowsVerticalPaging: true, verticalOnlyFilter: verticalOnly,
                streamKind: streamKind, didFallbackFromStory: didFallbackFromStory,
                suppressTransitionAnimation: suppressPushAnimation)
        }
    }
    private func openPortraitFeed(
        startingAt video: VideoItem, candidates: [VideoItem]? = nil, source: HomeViewModel?,
        allowsVerticalPaging: Bool, verticalOnlyFilter: Bool = false,
        streamKind: PortraitFeedStreamKind = .recommend,
        didFallbackFromStory: Bool = false,
        suppressTransitionAnimation: Bool = false
    ) {
        let initialCandidates = allowsVerticalPaging ? (candidates ?? source?.portraitFeedVideos ?? [video]) : [video]
        let session = PortraitFeedSession(
            startVideo: video, candidates: initialCandidates, source: allowsVerticalPaging ? source : nil,
            allowsVerticalPaging: allowsVerticalPaging, verticalOnlyFilter: verticalOnlyFilter,
            streamKind: streamKind, didFallbackFromStory: didFallbackFromStory)
        openVideoPayload(
            video: video, route: .portraitFeed(PortraitFeedRoute(startVideo: video, session: session)),
            traceSource: allowsVerticalPaging ? "openPortraitSwipeFeed" : "openPortraitSingleVideo",
            suppressTransitionAnimation: suppressTransitionAnimation)
    }
    func openOfflineVideo(_ video:VideoItem,_ cid:Int) {
        guard OfflineVideoCacheStore.shared.verifiedExplicitLocalPlayback(bvid:video.bvid,cid:cid) != nil else {
            playbackLinkIssue="本地缓存文件已失效，请重新下载。";return
        }
        cancelPlaybackLinkResolution();recentPlaybackPreloadGate.cancelAdmission()
        // Explicitly opening a downloaded file must not adopt a remote mini-player,
        // including the exact same BV/CID. Normal playback routes keep reuse.
        if InAppMiniPlayerCoordinator.shared.activeSession != nil {InAppMiniPlayerCoordinator.shared.close(flushHistory:true)}
        if SystemMiniPlayerCoordinator.shared.activeSession != nil {SystemMiniPlayerCoordinator.shared.stopActiveMiniPlayer()}
        openVideoPayload(video:video,route:.offline(video,cid),traceSource:"explicitOfflineLocal",
            prewarmsStartup:false,acceptsAction:false)
    }
    private func openWithReferencePending(
        video: VideoItem, traceSource: String, suppressTransitionAnimation: Bool, acceptsAction: Bool,
        beginPending: () throws -> MobileMacReferencePending,
        makeRoute: (MobileMacReferencePending) -> StartupMeasuredVideoPayload
    ) {
        cancelPlaybackLinkResolution()
        recentPlaybackPreloadGate.cancelAdmission()
        do {
            let pending = try beginPending()
            openVideoPayload(
                video: video, route: makeRoute(pending), traceSource: traceSource,
                suppressTransitionAnimation: suppressTransitionAnimation, prewarmsStartup: false,
                acceptsAction: acceptsAction, confirmedAdmissionOverride: pending.confirmedAt)
        } catch {
            playbackLinkIssue = "Mac 参考后端请求失败：\(error.localizedDescription)"
        }
    }
    private func openVideoPayload(
        video: VideoItem, route: StartupMeasuredVideoPayload, traceSource: String, suppressTransitionAnimation: Bool = false,
        prewarmsStartup:Bool=true,acceptsAction:Bool=true,confirmedAdmissionOverride:Double?=nil
    ) {
        if MacReferencePlaybackMode.isEnabled {
            if case .part(let part)=route,part.macReferenceReceipt != nil {
                // Already resolved by the common Catalog; do not resolve twice.
            }else if case .referenceCard=route {
                // A single pending Catalog owner travels with the destination.
            }else if case .part(let part)=route,
                      SystemMiniPlayerCoordinator.hasCurrentReferenceSession(for:part.video,explicitCID:part.selectedCID) {
                // Exact retained native player; holder claims the same context.
            }else if case .video(let seed)=route,
                      SystemMiniPlayerCoordinator.hasCurrentReferenceSession(for:seed) {
                // No fresh Catalog owner is minted for a retained player.
            }else if case .video(let seed)=route {
                openWithReferencePending(
                    video: seed, traceSource: "macReferenceShared",
                    suppressTransitionAnimation: suppressTransitionAnimation, acceptsAction: acceptsAction,
                    beginPending: { try dependencies.api.macReferenceCoordinator.beginCard(video: seed) },
                    makeRoute: { .referenceCard(seed, $0, nil) })
                return
            }else if case .offline=route {
                // Explicit completed-download route; the VM revalidates the file.
            }else if case .referencePortraitFeed=route {
                // Same confirmed owner; only the portrait presentation is platform-specific.
            }else if case .referencePortraitDetail=route {
                // The explicit target, when present, belongs to the shared pending receipt.
            }else if case .portraitFeed(let portrait)=route {
                if !SystemMiniPlayerCoordinator.hasCurrentReferenceSession(for:portrait.startVideo) {
                    openWithReferencePending(
                        video: portrait.startVideo, traceSource: traceSource,
                        suppressTransitionAnimation: suppressTransitionAnimation, acceptsAction: acceptsAction,
                        beginPending: { try dependencies.api.macReferenceCoordinator.beginCard(video: portrait.startVideo) },
                        makeRoute: { .referencePortraitFeed(portrait, $0) })
                    return
                }
            }else if case .portraitDetail(let portrait)=route {
                if !SystemMiniPlayerCoordinator.hasCurrentReferenceSession(for:portrait.video) {
                    openWithReferencePending(
                        video: portrait.video, traceSource: traceSource,
                        suppressTransitionAnimation: suppressTransitionAnimation, acceptsAction: acceptsAction,
                        beginPending: {
                            if let target=portrait.initialResumeTime,target.isFinite,target>0.25,
                               let cid=VideoDetailViewModel.portraitPlaybackCID(for:portrait.video) {
                                return try dependencies.api.macReferenceCoordinator.beginExplicitResume(video:portrait.video,target:target,cid:cid)
                            }
                            return try dependencies.api.macReferenceCoordinator.beginCard(video:portrait.video)
                        },
                        makeRoute: { .referencePortraitDetail(portrait, $0) })
                    return
                }
            }else if case .comment(let comment)=route {
                if !SystemMiniPlayerCoordinator.hasCurrentReferenceSession(for:comment.video) {
                    openWithReferencePending(
                        video: comment.video, traceSource: traceSource,
                        suppressTransitionAnimation: suppressTransitionAnimation, acceptsAction: acceptsAction,
                        beginPending: { try dependencies.api.macReferenceCoordinator.beginCard(video: comment.video) },
                        makeRoute: { .referenceCard(comment.video, $0, comment.anchor) })
                    return
                }
            }else{
                playbackLinkIssue="此入口尚未迁移至 Mac 参考后端"
                return
            }
        }
        // Reference mode begins its real shared backend before navigation;
        // retain that confirmed-demand clock, never synthesize a physical tap.
        if !MacReferencePlaybackMode.isEnabled {
            let isAppActive = UIApplication.shared.applicationState == .active
            if PlaybackAudioSession.shouldPrewarmForForegroundVideoOpen(
                wantsPlayback: dependencies.libraryStore.videoDetailAutoplayEnabled,
                isAppActive: isAppActive,
                hasOtherActivePlayback: ActivePlaybackCoordinator.shared.currentActivePlayer()?.isPictureInPictureActive == true)
            {
                PlaybackAudioSession.shared.prewarmIfNeeded {
                    UIApplication.shared.applicationState == .active
                }
            }
            if isAppActive {
                MPVRelaySharedSessionPool.preconnectObservedHealthyOrigins(scope: .current())
                MPVStandbyHandlePool.shared.warmIfNeeded(
                    enginePreference: dependencies.libraryStore.playbackEnginePreference,
                    hasActivePlayer: ActivePlaybackCoordinator.shared.currentActivePlayer() != nil)
            }
        }
        let confirmedAdmissionAt = confirmedAdmissionOverride ?? CACurrentMediaTime()
        homePortraitFeedOpenGate.cancel()
        AppOrientationLock.restorePortrait()
        let exactRetainedReference=SystemMiniPlayerCoordinator.hasCurrentReferenceSession(for:video,explicitCID:route.explicitCID)
        if !exactRetainedReference {
            InAppMiniPlayerCoordinator.shared.prepareForOpeningVideo(video)
            SystemMiniPlayerCoordinator.shared.prepareForOpeningVideo(video)
        }
        PlayerMetricsLog.record(.routeOpen, metricsID: video.bvid, title: video.title)
        if dependencies.libraryStore.videoDetailNavigationLatencyDiagnosticsEnabled {
            PlaybackDetailPerformanceMonitor.shared.beginNavigation(
                to: .video(video),
                detail: "source=\(traceSource) \(VideoDetailFormalPerformancePolicy.navigationTraceDetail)")
        }
        let hasRetainedMiniPlayer = exactRetainedReference ||
            InAppMiniPlayerCoordinator.shared.hasRetainedSession(for: video)
            || SystemMiniPlayerCoordinator.shared.hasRetainedSession(for: video)
        let explicitCID=route.explicitCID
        let measurement=StartupTapMeasurementLedger.shared.admitRoute(
            bvid:video.bvid,expectedCID:explicitCID,
            initialCID:explicitCID ?? video.historyCID ?? video.cid ?? video.pages?.first?.cid,
            at:confirmedAdmissionAt,ownerID:startupRouteMeasurementOwner,
            action:acceptsAction ? StartupAcceptedActionContext.intent:nil,
            measure:!hasRetainedMiniPlayer && dependencies.libraryStore.videoDetailAutoplayEnabled)
        if !hasRetainedMiniPlayer && prewarmsStartup { beginPlaybackPreload(for: video) }
        else { recentPlaybackPreloadGate.cancelAdmission() }
        if !activeRootNavigationPathIsEmpty, !hasRetainedMiniPlayer {
            ActivePlaybackCoordinator.shared.pauseActivePlaybackForNavigation()
        }
        PrecreatedVideoDetailRouteStore.shared.discardUnclaimed()
        if !hasRetainedMiniPlayer {
            precreateVideoDetailViewModelIfEligible(route: route, measurement: measurement)
        }
        let opensFromStartup = shouldStartDetail && !didConsumeStartupVideo
        let push = {
            if !didConsumeStartupVideo { didConsumeStartupVideo = true }
            appendActiveRootRoute(StartupMeasuredVideoRoute(payload:route,measurement:measurement))
        }
        if opensFromStartup || suppressTransitionAnimation {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction, push)
        } else {
            withAnimation(.smooth(duration: 0.30), push)
        }
    }
    private func precreateVideoDetailViewModelIfEligible(
        route: StartupMeasuredVideoPayload,
        measurement: StartupRouteMeasurementReceipt
    ) {
        let seed: VideoItem
        let playbackOptions: VideoDetailPlaybackOptions
        switch route {
        case .video(let video):
            seed = video
            playbackOptions = VideoDetailPlaybackOptions()
        case .referenceCard(let cardSeed, let pending, _):
            seed = cardSeed
            playbackOptions = VideoDetailPlaybackOptions(
                recordsPlaybackHistory: false,
                resumesPlaybackHistory: false,
                usesStartupCaches: false,
                macReferencePending: pending)
        case .comment(let commentRoute):
            seed = commentRoute.video
            playbackOptions = VideoDetailPlaybackOptions()
        case .part(let partRoute):
            seed = partRoute.video
            playbackOptions = VideoDetailPlaybackOptions(
                recordsPlaybackHistory: partRoute.macReferenceReceipt == nil,
                resumesPlaybackHistory: partRoute.macReferenceReceipt == nil,
                usesStartupCaches: partRoute.macReferenceReceipt == nil,
                initialSelectedPageCID: partRoute.selectedCID,
                foregroundLinkReceipt: partRoute.foregroundReceipt,
                macReferenceReceipt: partRoute.macReferenceReceipt)
        case .offline(let offlineVideo, let cid):
            seed = offlineVideo
            playbackOptions = VideoDetailPlaybackOptions(
                recordsPlaybackHistory: false,
                resumesPlaybackHistory: false,
                usesStartupCaches: false,
                initialSelectedPageCID: cid,
                explicitOfflineCID: cid)
        case .portraitFeed, .portraitDetail, .referencePortraitFeed, .referencePortraitDetail:
            return
        }
        let resolvedSeed = dependencies.libraryStore.enrichedVideoWithLocalPGCIdentity(seed)
        let vm = VideoDetailViewModel(
            seedVideo: resolvedSeed,
            api: dependencies.api,
            libraryStore: dependencies.libraryStore,
            sessionStore: dependencies.sessionStore,
            sponsorBlockService: dependencies.sponsorBlockService,
            playbackOptions: playbackOptions,
            startupRouteMeasurement: measurement)
        PrecreatedVideoDetailRouteStore.shared.store(routeID: measurement.routeID, viewModel: vm)
        vm.beginInitialLoadIfNeeded()
    }
    func beginSpeculativePlaybackPreload(for video: VideoItem) {
        let store = dependencies.libraryStore, api = dependencies.api
        let preferred = store.effectivePreferredVideoQuality, cdn = store.effectivePlaybackCDNPreference
        let accountScope = PlaybackAccountScopeIdentity.make(libraryStore: store, sessionStore: dependencies.sessionStore)
        if MacReferencePlaybackMode.isEnabled {
            api.macReferenceCoordinator.preloadSpeculative(video,preferredQuality:preferred,cdnPreference:cdn,
                expectedAccountScope:accountScope,intent:.pressedCandidate,source:"routePress")
            return
        }
        Task(priority: PlaybackEntryIntent.pressedCandidate.priority) {
            await VideoPreloadCenter.shared.preloadSpeculativeStartup(video, api: api,
                preferredQuality: preferred, cdnPreference: cdn, intent: .pressedCandidate,
                expectedAccountScope: accountScope, source: "routePress")
        }
    }
    func beginPlaybackPreload(for video: VideoItem) {
        _ = schedulePlaybackPreload(for: video)
    }
    private func schedulePlaybackPreload(for video: VideoItem) -> Task<Void, Never>? {
        guard !MacReferencePlaybackMode.isEnabled,!video.bvid.isEmpty, !video.bvid.hasPrefix("av"), !video.isPGCEpisode else {
            recentPlaybackPreloadGate.cancelAdmission()
            return nil
        }
        let preferredQuality = dependencies.libraryStore.effectivePreferredVideoQuality
        let cdnPreference = dependencies.libraryStore.effectivePlaybackCDNPreference
        let api = dependencies.api
        let historyRequest = api.cloudHistoryReadRequest()
        let accountScope = PlaybackAccountScopeIdentity.make(libraryStore: dependencies.libraryStore, sessionStore: dependencies.sessionStore)
        let identity = RootPlaybackDemandFence.Identity(bvid: video.bvid, cid: video.cid,
            accountScope: accountScope, quality: preferredQuality, cdnKey: cdnPreference.cacheKey)
        return recentPlaybackPreloadGate.admit(identity: identity) { lease in
            await VideoPreloadCenter.shared.admitRootPlaybackDemand(video, api: api,
                preferredQuality: preferredQuality, cdnPreference: cdnPreference,
                historyRequest: historyRequest, accountScope: accountScope, lease: lease)
        }
    }
    func restoreFromInAppMiniPlayer(_ video: VideoItem) {
        let coordinator = InAppMiniPlayerCoordinator.shared
        let retained=coordinator.activeSession
        if let retained,retained.playerViewModel.explicitOfflineProgressEntryID != nil {
            guard retained.video.bvid==video.bvid,let route=retained.currentExplicitOfflineRoute,
                  let token=coordinator.beginRestoreToDetail() else {
                playbackLinkIssue="本地小窗文件已失效，请重新打开下载文件。";return
            }
            AppOrientationLock.restorePortrait()
            var transaction=Transaction();transaction.disablesAnimations=true
            withTransaction(transaction){
                if !didConsumeStartupVideo{didConsumeStartupVideo=true}
                appendActiveRootRoute(route)
            }
            Task{@MainActor in
                try? await Task.sleep(nanoseconds:1_500_000_000)
                coordinator.endRestoreToDetailIfNeeded(token:token)
            }
            return
        }
        let exactReferenceCID=retained.flatMap{$0.video.bvid==video.bvid && $0.currentReferenceContext != nil ? $0.selectedCID:nil}
        guard exactReferenceCID != nil || coordinator.hasRetainedSession(for: video),
            let restoreToken = coordinator.beginRestoreToDetail()
        else { return }
        AppOrientationLock.restorePortrait()
        let currentVM = VideoDetailPlaybackLocator.currentViewModel
        let requestedCID=exactReferenceCID ?? video.cid
        let matchesCurrentCID = (requestedCID ?? 0) <= 0 || currentVM?.selectedCID == requestedCID
        let alreadyShowingSameVideo =
            !activeRootNavigationPathIsEmpty
            && currentVM?.detail.bvid == video.bvid
            && matchesCurrentCID
            && currentVM?.didTransferToSystemMiniPlayer == false
            && currentVM?.isPlaybackInvalidatedForNavigation == false
        if alreadyShowingSameVideo {
            if let currentVM, let claimed = coordinator.claimSessionIfMatching(for: video,explicitCID:exactReferenceCID) {
                currentVM.adoptRetainedMiniPlayerSession(claimed, fromInAppMiniPlayer: true)
            } else {
                coordinator.close(flushHistory: true)
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                coordinator.endRestoreToDetailIfNeeded(token: restoreToken)
            }
            return
        }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if !didConsumeStartupVideo { didConsumeStartupVideo = true }
            if let exactReferenceCID {
                appendActiveRootRoute(PlaybackLinkVideoPartRoute(video:video,selectedCID:exactReferenceCID,commentAnchor:nil))
            }else{appendActiveRootRoute(video)}
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            coordinator.endRestoreToDetailIfNeeded(token: restoreToken)
        }
    }
    func restoreLiveRoomPlaybackUIForPictureInPicture(_ room: LiveRoom) async -> Bool {
        let released = await restorePictureInPictureRoute(
            room,
            beforeAppend: { if !didConsumeStartupLiveRoom { didConsumeStartupLiveRoom = true } },
            maxAttempts: 35
        ) {
            !SystemMiniPlayerCoordinator.shared.hasRetainedLiveSession(for: room.roomID)
        }
        return released && !SystemMiniPlayerCoordinator.shared.hasRetainedLiveSession(for: room.roomID)
    }
    func restoreVideoPlaybackUIForPictureInPicture(_ video: VideoItem) async -> Bool {
        if let session=SystemMiniPlayerCoordinator.shared.activeSession,
           session.playerViewModel.explicitOfflineProgressEntryID != nil {
            guard session.video.bvid==video.bvid,let route=session.currentExplicitOfflineRoute else {
                playbackLinkIssue="本地小窗文件已失效，请重新打开下载文件。";return false
            }
            let player=session.playerViewModel
            let restored=await restorePictureInPictureRoute(route,
                beforeAppend:{if !didConsumeStartupVideo{didConsumeStartupVideo=true}},maxAttempts:25){
                    SystemMiniPlayerCoordinator.shared.activeSession?.playerViewModel !== player
                }
            return restored && SystemMiniPlayerCoordinator.shared.activeSession?.playerViewModel !== player
        }
        if let session=SystemMiniPlayerCoordinator.shared.activeSession,session.video.bvid==video.bvid,
           session.currentReferenceContext != nil,let cid=session.selectedCID {
            let route=PlaybackLinkVideoPartRoute(video:video,selectedCID:cid,commentAnchor:nil)
            let player=session.playerViewModel
            let restored=await restorePictureInPictureRoute(route,
                beforeAppend:{if !didConsumeStartupVideo{didConsumeStartupVideo=true}},maxAttempts:25){
                    SystemMiniPlayerCoordinator.shared.activeSession?.playerViewModel !== player
                }
            return restored && SystemMiniPlayerCoordinator.shared.activeSession?.playerViewModel !== player
        }
        if !SystemMiniPlayerCoordinator.shared.hasRetainedSession(for: video) { beginPlaybackPreload(for: video) }
        return await restorePictureInPictureRoute(
            video,
            beforeAppend: { if !didConsumeStartupVideo { didConsumeStartupVideo = true } },
            maxAttempts: 25
        ) {
            !SystemMiniPlayerCoordinator.shared.hasRetainedSession(for: video)
        }
    }
    private func restorePictureInPictureRoute<Route: Hashable>(
        _ route: Route, beforeAppend: () -> Void = {}, maxAttempts: Int, isSessionReleased: () -> Bool
    ) async -> Bool {
        AppOrientationLock.restorePortrait()
        let targetCount = activeRootNavigationPathCount + 1
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            beforeAppend()
            appendActiveRootRoute(route)
        }
        for _ in 0..<maxAttempts {
            await Task.yield()
            if activeRootNavigationPathCount >= targetCount, isSessionReleased() { break }
            try? await Task.sleep(nanoseconds: 12_000_000)
        }
        return activeRootNavigationPathCount >= targetCount
    }
}

@MainActor final class RecentPlaybackPreloadGate {
    private let fence = RootPlaybackDemandFence()
    private var pending: Task<Void, Never>?
    func admit(identity: RootPlaybackDemandFence.Identity,
        operation: @escaping @Sendable (RootPlaybackDemandFence.Lease) async -> Void) -> Task<Void, Never>? {
        let admission = fence.begin(identity)
        if !admission.isNew { return pending }
        pending?.cancel()
        let task = Task.detached(priority: PlaybackEntryIntent.confirmedDemand.priority) {
            guard !Task.isCancelled else { return }
            await operation(admission.lease)
        }
        pending = task
        return task
    }
    func cancelAdmission() {
        fence.invalidate()
        pending?.cancel()
        pending = nil
    }
}

private extension View {
    @ViewBuilder func adaptiveRootTabViewStyle() -> some View {
        tabViewStyle(.tabBarOnly)
    }
}
