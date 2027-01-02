import Combine
import SwiftUI
import UIKit

final class FeedChromeCompactPillState: ObservableObject {
    @Published fileprivate(set) var isCompactPillActive = false
}

final class FeedChromeTitleState: ObservableObject {
    static let fadeDistance: CGFloat = 44
    static let slideDistance: CGFloat = 24
    static let compactActivateProgress: CGFloat = 0.50
    static let compactDeactivateProgress: CGFloat = 0.28
    @Published private(set) var progress: CGFloat = 0
    let compactPillState = FeedChromeCompactPillState()
    var isCompactPillActive: Bool { compactPillState.isCompactPillActive }
    private var restingInsetsTop: CGFloat = 0
    func update(
        scrollSum: CGFloat, insetsTop: CGFloat, isRefreshing: Bool = false, tracksRefreshInsetInflation: Bool = true
    ) {
        if restingInsetsTop == 0 || scrollSum <= 0.5 || (!isRefreshing && insetsTop < restingInsetsTop - 0.5) {
            restingInsetsTop = insetsTop
        }
        if isRefreshing {
            if progress != 0 { progress = 0 }
            if compactPillState.isCompactPillActive { compactPillState.isCompactPillActive = false }
            return
        }
        if tracksRefreshInsetInflation {
            let insetDelta = max(0, insetsTop - restingInsetsTop)
            if insetDelta > 1 {
                if scrollSum <= insetDelta + 0.5 {
                    if progress != 0 { progress = 0 }
                    if compactPillState.isCompactPillActive { compactPillState.isCompactPillActive = false }
                    return
                }
                restingInsetsTop = insetsTop
            }
        } else {
            restingInsetsTop = insetsTop
        }
        let next = Self.progress(forContentOffsetY: scrollSum)
        guard abs(next - progress) >= 0.01 else { return }
        progress = next
        if !compactPillState.isCompactPillActive, next >= Self.compactActivateProgress {
            compactPillState.isCompactPillActive = true
        } else if compactPillState.isCompactPillActive, next <= Self.compactDeactivateProgress {
            compactPillState.isCompactPillActive = false
        }
    }
    func reset() {
        if progress != 0 { progress = 0 }
        if compactPillState.isCompactPillActive { compactPillState.isCompactPillActive = false }
    }
    func resetBaseline() {
        restingInsetsTop = 0
        if progress != 0 { progress = 0 }
        if compactPillState.isCompactPillActive { compactPillState.isCompactPillActive = false }
    }
    static func progress(forContentOffsetY offset: CGFloat) -> CGFloat {
        min(max(offset, 0), fadeDistance) / fadeDistance
    }
}

private struct FeedChromeTitleStateKey: EnvironmentKey { static let defaultValue: FeedChromeTitleState? = nil }
private struct IsRootTabContentKey: EnvironmentKey { static let defaultValue = false }
private struct HomeTopBarActionsKey: EnvironmentKey { static let defaultValue = HomeTopBarActions.none }
private struct PortraitFeedHomeSwitcherActionsKey: EnvironmentKey {
    static let defaultValue = PortraitFeedHomeSwitcherActions.none
}

extension EnvironmentValues {
    var feedChromeTitleState: FeedChromeTitleState? {
        get { self[FeedChromeTitleStateKey.self] }
        set { self[FeedChromeTitleStateKey.self] = newValue }
    }
    var isRootTabContent: Bool {
        get { self[IsRootTabContentKey.self] }
        set { self[IsRootTabContentKey.self] = newValue }
    }
    var homeTopBarActions: HomeTopBarActions {
        get { self[HomeTopBarActionsKey.self] }
        set { self[HomeTopBarActionsKey.self] = newValue }
    }
    var portraitFeedHomeSwitcherActions: PortraitFeedHomeSwitcherActions {
        get { self[PortraitFeedHomeSwitcherActionsKey.self] }
        set { self[PortraitFeedHomeSwitcherActionsKey.self] = newValue }
    }
}

struct PortraitFeedHomeSwitcherActions {
    let onSelectHomePage: (HomePageSelection) -> Void
    let onOpenRootPage: (AppTab) -> Void
    let onOpenVideoDetail: (VideoItem, TimeInterval?) -> Void
    static let none = PortraitFeedHomeSwitcherActions(
        onSelectHomePage: { _ in }, onOpenRootPage: { _ in }, onOpenVideoDetail: { _, _ in })
}

struct HomeTopBarActions {
    let accountMessageViewModel: AccountMessageCenterViewModel?
    let onOpenProfile: () -> Void
    let onOpenMessages: () -> Void
    let onOpenRootPage: (AppTab) -> Void
    static let none = HomeTopBarActions(
        accountMessageViewModel: nil, onOpenProfile: {}, onOpenMessages: {}, onOpenRootPage: { _ in })
}

nonisolated enum HomeTopBarUnreadPolicy {
    static func unreadDotUIColor() -> UIColor {
        AccountMessagePresentationPolicy.unreadBadgeBackgroundUIColor()
    }

    static func messagesMenuTitle(unreadBadgeText: String?) -> String {
        guard let badge = unreadBadgeText?.trimmingCharacters(in: .whitespacesAndNewlines), !badge.isEmpty else {
            return "消息"
        }
        return "消息（\(badge)）"
    }

    static func avatarAccessibilityLabel(isLoggedIn: Bool) -> String {
        isLoggedIn ? "个人账号" : "未登录"
    }

    static func avatarAccessibilityValue(isLoggedIn: Bool, unreadBadgeText: String?) -> String {
        guard isLoggedIn else { return "未登录" }
        if let badge = unreadBadgeText?.trimmingCharacters(in: .whitespacesAndNewlines), !badge.isEmpty {
            return "有 \(badge) 条未读消息"
        }
        return "全部已读"
    }
}

nonisolated enum HomeTopBarAvatarLayoutPolicy {
    static let glassDiameter: CGFloat = 44
    static let avatarDiameter: CGFloat = 34
    static let avatarPixelSize: Int = 108

    static func normalizedUnreadBadgeText(_ rawText: String?, isLoggedIn: Bool) -> String? {
        guard isLoggedIn, let trimmed = rawText?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    static func borderLineWidth(increasedContrast: Bool) -> CGFloat {
        increasedContrast ? 1.0 : 0.5
    }

    static func borderOpacity(increasedContrast: Bool) -> Double {
        increasedContrast ? 0.28 : 0.12
    }
}

nonisolated enum RootTitleSwitcherPolicy {
    static let minimumHitHeight: CGFloat = 44
    static let compactFadeStartProgress: CGFloat = 0.50
    static let compactFadeEndProgress: CGFloat = 0.85
    static let restingTitleFadeMultiplier: CGFloat = 1.6
    static let compactPillHeight: CGFloat = HomeTopBarAvatarLayoutPolicy.glassDiameter
    static let compactPillHorizontalPadding: CGFloat = 6
    static let restingChevronPointSize: CGFloat = 13
    static let compactChevronPointSize: CGFloat = 12
    static let toolbarOpticalLeadingOffsetX: CGFloat = -6

    static func restingOpacity(for progress: CGFloat) -> Double {
        let clamped = min(max(progress, 0), 1)
        return Double(max(0, 1 - clamped * restingTitleFadeMultiplier))
    }

    static func compactPillOpacity(for progress: CGFloat) -> Double {
        let clamped = min(max(progress, 0), 1)
        guard clamped > compactFadeStartProgress else { return 0 }
        let span = max(compactFadeEndProgress - compactFadeStartProgress, 0.01)
        return Double(min(1, (clamped - compactFadeStartProgress) / span))
    }
}

struct HomeTopBar: ToolbarContent {
    let selection: HomePageSelection
    let titleState: FeedChromeTitleState
    @ObservedObject private var compactPillState: FeedChromeCompactPillState
    let hiddenTabs: [AppTab]
    var visibleOptions: [HomePageOption] = HomePageOption.defaultOrder
    let actions: HomeTopBarActions
    let liveViewModel: LiveViewModel?
    var dailyPicksViewModel: DailyPicksViewModel? = nil
    var usesDuoVerticalBar = false
    var showsFeedRefreshButton = false
    var feedRefreshViewModel: HomeViewModel? = nil
    var isRefreshingFeed = false
    var feedRefreshAccessibilityLabel = "刷新推荐"
    var onRefreshFeed: (() -> Void)? = nil
    let onRefreshLive: () -> Void
    let onSelect: (HomePageSelection) -> Void
    var onOpenPortraitStream: (() -> Void)? = nil
    var channelMotion: PagerIndicatorMotion? = nil
    var pagerTitles: [String] = []
    init(
        selection: HomePageSelection,
        titleState: FeedChromeTitleState,
        hiddenTabs: [AppTab],
        visibleOptions: [HomePageOption] = HomePageOption.defaultOrder,
        actions: HomeTopBarActions,
        liveViewModel: LiveViewModel?,
        dailyPicksViewModel: DailyPicksViewModel? = nil,
        usesDuoVerticalBar: Bool = false,
        showsFeedRefreshButton: Bool = false,
        feedRefreshViewModel: HomeViewModel? = nil,
        isRefreshingFeed: Bool = false,
        feedRefreshAccessibilityLabel: String = "刷新推荐",
        onRefreshFeed: (() -> Void)? = nil,
        onRefreshLive: @escaping () -> Void,
        onSelect: @escaping (HomePageSelection) -> Void,
        onOpenPortraitStream: (() -> Void)? = nil,
        channelMotion: PagerIndicatorMotion? = nil,
        pagerTitles: [String] = []
    ) {
        self.selection = selection
        self.titleState = titleState
        _compactPillState = ObservedObject(wrappedValue: titleState.compactPillState)
        self.hiddenTabs = hiddenTabs
        self.visibleOptions = visibleOptions
        self.actions = actions
        self.liveViewModel = liveViewModel
        self.dailyPicksViewModel = dailyPicksViewModel
        self.usesDuoVerticalBar = usesDuoVerticalBar
        self.showsFeedRefreshButton = showsFeedRefreshButton
        self.feedRefreshViewModel = feedRefreshViewModel
        self.isRefreshingFeed = isRefreshingFeed
        self.feedRefreshAccessibilityLabel = feedRefreshAccessibilityLabel
        self.onRefreshFeed = onRefreshFeed
        self.onRefreshLive = onRefreshLive
        self.onSelect = onSelect
        self.onOpenPortraitStream = onOpenPortraitStream
        self.channelMotion = channelMotion
        self.pagerTitles = pagerTitles
    }
    var body: some ToolbarContent {
        if !usesDuoVerticalBar {
            let usesSystemGlass = compactPillState.isCompactPillActive
            ToolbarItem(placement: .topBarLeading) {
                HomeTitleSwitcherMenu(
                    selection: selection, titleState: titleState, hiddenTabs: hiddenTabs,
                    visibleOptions: visibleOptions,
                    usesToolbarOpticalLeadingInset: !usesSystemGlass,
                    usesSystemGlassCompactPill: usesSystemGlass, onSelect: onSelect,
                    onOpenPortraitStream: onOpenPortraitStream,
                    onOpenRootPage: actions.onOpenRootPage,
                    channelMotion: channelMotion, pagerTitles: pagerTitles)
            }
            .sharedBackgroundVisibility(usesSystemGlass ? .automatic : .hidden)
        }
        if let liveViewModel {
            LiveFeedToolbar(viewModel: liveViewModel, onRefresh: onRefreshLive)
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
        } else if let dailyPicksViewModel {
            DailyPicksToolbar(viewModel: dailyPicksViewModel)
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
        } else if showsFeedRefreshButton, let onRefreshFeed {
            ToolbarItem(placement: .topBarTrailing) {
                if let feedRefreshViewModel {
                    HomeTopBarFeedRefreshButton(
                        viewModel: feedRefreshViewModel,
                        fallbackAccessibilityLabel: feedRefreshAccessibilityLabel,
                        onRefresh: onRefreshFeed)
                } else {
                    Button {
                        Haptics.light()
                        onRefreshFeed()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .tint(.primary)
                    .foregroundStyle(.primary)
                    .disabled(isRefreshingFeed)
                    .accessibilityLabel(feedRefreshAccessibilityLabel)
                    .accessibilityIdentifier("home.feed.topBarRefreshButton")
                }
            }
        }
        if let vm = actions.accountMessageViewModel {
            ToolbarItem(placement: .topBarTrailing) {
                HomeTopBarMessagesButtonWithUnread(viewModel: vm, onOpenMessages: actions.onOpenMessages)
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            if let vm = actions.accountMessageViewModel {
                HomeTopBarProfileButtonWithUnread(
                    viewModel: vm, usesVerticalBar: usesDuoVerticalBar, action: actions.onOpenProfile,
                    onOpenMessages: actions.onOpenMessages)
            } else {
                HomeTopBarProfileButtonContent(
                    unreadBadgeText: nil, usesVerticalBar: usesDuoVerticalBar, action: actions.onOpenProfile,
                    onOpenMessages: actions.onOpenMessages)
            }
        }
    }
}

private struct HomeTopBarFeedRefreshButton: View {
    @ObservedObject var viewModel: HomeViewModel
    let fallbackAccessibilityLabel: String
    let onRefresh: () -> Void
    var body: some View {
        let isRefreshing = viewModel.isRefreshing || viewModel.isUserRefreshing
        let label = viewModel.mode == .popular ? "刷新热门" : fallbackAccessibilityLabel
        Button {
            Haptics.light()
            onRefresh()
        } label: {
            Image(systemName: "arrow.clockwise")
        }
        .tint(.primary)
        .foregroundStyle(.primary)
        .disabled(isRefreshing)
        .accessibilityLabel(label)
        .accessibilityIdentifier("home.feed.topBarRefreshButton")
    }
}

struct RootTitleSwitcherLabel: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let title: String
    @ObservedObject var state: FeedChromeTitleState
    var usesToolbarOpticalLeadingInset = false
    var usesSystemGlassCompactPill = false
    var channelMotion: PagerIndicatorMotion? = nil
    var pagerTitles: [String] = []
    private var usesContinuousChannelTitle: Bool { channelMotion != nil && pagerTitles.count > 1 }
    var body: some View {
        let progress = state.progress
        if usesSystemGlassCompactPill {
            HStack(spacing: 4) {
                if let channelMotion, usesContinuousChannelTitle {
                    HomePagerCompactTitleText(titles: pagerTitles, motion: channelMotion)
                } else {
                    Text(title)
                        .font(.system(size: 16.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: RootTitleSwitcherPolicy.compactChevronPointSize, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, RootTitleSwitcherPolicy.compactPillHorizontalPadding)
            .contentShape(Capsule())
        } else {
            let restingOpacity = RootTitleSwitcherPolicy.restingOpacity(for: progress)
            let compactOpacity = RootTitleSwitcherPolicy.compactPillOpacity(for: progress)
            let leadingOpticalOffsetX: CGFloat =
                usesToolbarOpticalLeadingInset ? RootTitleSwitcherPolicy.toolbarOpticalLeadingOffsetX : 0
            ZStack(alignment: .leading) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        if let channelMotion, usesContinuousChannelTitle {
                            HomePagerRestingTitleText(titles: pagerTitles, motion: channelMotion)
                        } else {
                            Text(title)
                                .appTypography(.pageTitle, fallback: .largeTitle.bold())
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                        Image(systemName: "chevron.down")
                            .font(.system(size: RootTitleSwitcherPolicy.restingChevronPointSize, weight: .bold))
                            .foregroundStyle(.secondary)
                            .padding(.top, 2)
                    }
                    .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                    if let channelMotion, usesContinuousChannelTitle {
                        HomeChannelCapsuleIndicator(count: pagerTitles.count, motion: channelMotion)
                            .padding(.leading, 1)
                    }
                }
                .offset(
                    x: leadingOpticalOffsetX,
                    y: reduceMotion ? 0 : -progress * FeedChromeTitleState.slideDistance * 0.45
                )
                .opacity(restingOpacity)

                if compactOpacity > 0.01 {
                    HStack(spacing: 5) {
                        if let channelMotion, usesContinuousChannelTitle {
                            HomePagerCompactTitleText(titles: pagerTitles, motion: channelMotion)
                        } else {
                            Text(title)
                                .font(.system(size: 16.5, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        Image(systemName: "chevron.down")
                            .font(.system(size: RootTitleSwitcherPolicy.compactChevronPointSize, weight: .bold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                    .frame(height: RootTitleSwitcherPolicy.compactPillHeight)
                    .biliGlassEffect(interactive: true, in: Capsule())
                    .offset(x: leadingOpticalOffsetX)
                    .opacity(compactOpacity)
                }
            }
            .frame(minHeight: RootTitleSwitcherPolicy.minimumHitHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
    }
}

private struct HomePagerRestingTitleText: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let titles: [String]
    let motion: PagerIndicatorMotion

    private var safeProgress: CGFloat {
        motion.progress.isFinite ? motion.progress : 0
    }

    private var activeTitle: String {
        guard !titles.isEmpty else { return "" }
        let index = min(max(Int(safeProgress.rounded()), 0), titles.count - 1)
        return titles[index]
    }

    var body: some View {
        let progress = safeProgress
        Text(activeTitle)
            .appTypography(.pageTitle, fallback: .largeTitle.bold())
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
            .hidden()
            .overlay(alignment: .leading) {
                ZStack(alignment: .leading) {
                    ForEach(Array(titles.enumerated()), id: \.offset) { index, title in
                        let distance = progress - CGFloat(index)
                        let opacity = max(0, 1 - abs(distance) * 2.0)
                        Text(title)
                            .appTypography(.pageTitle, fallback: .largeTitle.bold())
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                            .offset(x: reduceMotion ? 0 : -distance * 18)
                            .opacity(Double(opacity))
                    }
                }
                .allowsHitTesting(false)
                .animation(nil, value: activeTitle)
            }
            .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: activeTitle)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(activeTitle)
    }
}

private struct HomePagerCompactTitleText: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let titles: [String]
    let motion: PagerIndicatorMotion

    private var safeProgress: CGFloat {
        motion.progress.isFinite ? motion.progress : 0
    }

    private var activeTitle: String {
        guard !titles.isEmpty else { return "" }
        let index = min(max(Int(safeProgress.rounded()), 0), titles.count - 1)
        return titles[index]
    }

    var body: some View {
        let progress = safeProgress
        Text(activeTitle)
            .font(.system(size: 16.5, weight: .semibold))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .hidden()
            .overlay(alignment: .leading) {
                ZStack(alignment: .leading) {
                    ForEach(Array(titles.enumerated()), id: \.offset) { index, title in
                        let distance = progress - CGFloat(index)
                        let opacity = max(0, 1 - abs(distance) * 2.0)
                        Text(title)
                            .font(.system(size: 16.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .offset(x: reduceMotion ? 0 : -distance * 10)
                            .opacity(Double(opacity))
                    }
                }
                .allowsHitTesting(false)
                .animation(nil, value: activeTitle)
            }
            .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: activeTitle)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(activeTitle)
    }
}

struct HomeTitleSwitcherMenu: View {
    let selection: HomePageSelection
    @ObservedObject var titleState: FeedChromeTitleState
    let hiddenTabs: [AppTab]
    var visibleOptions: [HomePageOption] = HomePageOption.defaultOrder
    var usesToolbarOpticalLeadingInset = false
    var usesSystemGlassCompactPill = false
    let onSelect: (HomePageSelection) -> Void
    var onOpenPortraitStream: (() -> Void)? = nil
    let onOpenRootPage: (AppTab) -> Void
    var channelMotion: PagerIndicatorMotion? = nil
    var pagerTitles: [String] = []
    var body: some View {
        let menuOptions = HomePageOption.homeMenuOptions(
            from: visibleOptions, allowsPortraitStream: onOpenPortraitStream != nil)
        let activeOption = HomePageOption(pageSelection: selection)
        let showsInteractiveMenu = menuOptions.count > 1 || !hiddenTabs.isEmpty
        let optionBinding = Binding<HomePageOption>(
            get: { activeOption },
            set: { option in
                if option == .portraitStream {
                    Haptics.light()
                    onOpenPortraitStream?()
                } else if let item = option.asPageSelection, item != selection {
                    Haptics.light()
                    onSelect(item)
                }
            })
        if showsInteractiveMenu {
            Menu {
                if menuOptions.count > 1 {
                    Picker("切换首页页面", selection: optionBinding) {
                        ForEach(menuOptions) { option in
                            Label(option.title, systemImage: option.systemImage)
                                .tag(option)
                                .accessibilityIdentifier(
                                    option == .portraitStream
                                        ? "home.feed.portraitStream" : "home.feed.\(option.rawValue)")
                        }
                    }
                }
                if !hiddenTabs.isEmpty {
                    Section {
                        ForEach(hiddenTabs, id: \.self) { tab in
                            Button {
                                Haptics.light()
                                onOpenRootPage(tab)
                            } label: {
                                Label(tab.title, systemImage: tab == .mine ? "slider.horizontal.3" : tab.systemImage)
                            }
                        }
                    }
                }
            } label: {
                RootTitleSwitcherLabel(
                    title: selection.title, state: titleState,
                    usesToolbarOpticalLeadingInset: usesToolbarOpticalLeadingInset,
                    usesSystemGlassCompactPill: usesSystemGlassCompactPill,
                    channelMotion: channelMotion, pagerTitles: pagerTitles)
            }
            .menuIndicator(.hidden)
            .tint(.primary)
            .accessibilityLabel("切换首页页面")
            .accessibilityValue(selection.title)
            .accessibilityIdentifier("home.feed.modeMenu")
        } else if usesSystemGlassCompactPill {
            Text(selection.title)
                .font(.system(size: 16.5, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, RootTitleSwitcherPolicy.compactPillHorizontalPadding)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("home.feed.modeTitle")
        } else {
            let leadingOpticalOffsetX: CGFloat =
                usesToolbarOpticalLeadingInset ? RootTitleSwitcherPolicy.toolbarOpticalLeadingOffsetX : 0
            Text(selection.title)
                .appTypography(.pageTitle, fallback: .largeTitle.bold())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                .offset(x: leadingOpticalOffsetX)
                .frame(minHeight: RootTitleSwitcherPolicy.minimumHitHeight, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("home.feed.modeTitle")
        }
    }
}

struct RootHiddenPageTitleSwitcherMenu: View {
    let title: String
    @ObservedObject var state: FeedChromeTitleState
    let switcher: RootHiddenPageSwitcher
    var usesToolbarOpticalLeadingInset = false
    var usesSystemGlassCompactPill = false
    var body: some View {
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
                let rootPages = switcher.pages.filter { $0 != .home }
                if !rootPages.isEmpty {
                    Section {
                        ForEach(rootPages) { page in
                            Button {
                                if page != switcher.currentPage {
                                    Haptics.light()
                                }
                                switcher.onSelect(page)
                            } label: {
                                Label(
                                    page.title,
                                    systemImage: page == switcher.currentPage
                                        ? "checkmark" : (page == .mine ? "slider.horizontal.3" : page.systemImage))
                            }
                        }
                    }
                }
            } else {
                ForEach(switcher.pages) { page in
                    Button {
                        if page != switcher.currentPage {
                            Haptics.light()
                        }
                        switcher.onSelect(page)
                    } label: {
                        Label(page.title, systemImage: page == switcher.currentPage ? "checkmark" : page.systemImage)
                    }
                }
            }
        } label: {
            RootTitleSwitcherLabel(
                title: title, state: state, usesToolbarOpticalLeadingInset: usesToolbarOpticalLeadingInset,
                usesSystemGlassCompactPill: usesSystemGlassCompactPill)
        }
        .menuIndicator(.hidden)
        .tint(.primary)
        .accessibilityLabel("切换页面")
        .accessibilityValue(title)
        .accessibilityIdentifier("root.hiddenPageSwitcher")
    }
}

struct FeedToolbarTitle: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let title: String
    @ObservedObject var state: FeedChromeTitleState
    let accessibilityID: String
    var body: some View {
        let progress = state.progress
        Text(title).appTypography(.pageTitle, fallback: .largeTitle.bold()).foregroundStyle(.primary).lineLimit(1)
            .minimumScaleFactor(0.75).dynamicTypeSize(...DynamicTypeSize.accessibility2).offset(
                y: reduceMotion ? 0 : -progress * FeedChromeTitleState.slideDistance
            ).opacity(progress <= 0.9 ? 1 - progress : 0).accessibilityHidden(progress > 0.9).accessibilityIdentifier(
                accessibilityID
            ).accessibilityAddTraits(.isHeader).allowsHitTesting(false)
    }
}

struct FeedScrolledToolbarTitle: View {
    let title, accessibilityID: String
    @ObservedObject var state: FeedChromeTitleState
    var body: some View {
        if state.progress <= 0.9 {
            FeedToolbarTitle(title: title, state: state, accessibilityID: accessibilityID)
        } else {
            Color.clear.frame(width: 1, height: 1).accessibilityHidden(true)
        }
    }
}

nonisolated struct RootFloatingFeedTitlePlacement: Equatable, Sendable {
    let usesInlineTopChrome: Bool
    let titleOffsetY, extraTopSafeAreaPadding: CGFloat
}

nonisolated enum RootFloatingFeedTitleLayout {
    static let navigationBarTitleOffsetY: CGFloat = -50
    static let navigationBarWithSearchDrawerMinHeight: CGFloat = 74
    static let defaultAttachedSearchDrawerTitleOffsetY: CGFloat = -92
    static let inlineTitleOffsetY: CGFloat = 0
    static let inlineTopSafeAreaPadding: CGFloat = 48
    static let minimumNavigationBarTopSafeArea: CGFloat = 54
    static let minimumTopEdgeMargin: CGFloat = 4
    private static func quantizedOffset(_ value: CGFloat) -> CGFloat {
        (value * 2).rounded() / 2
    }
    static func resolve(
        containerSize: CGSize, safeAreaInsets: EdgeInsets, windowBoundsSize: CGSize? = nil,
        windowSafeAreaInsets: EdgeInsets? = nil, usesDuoVerticalBar: Bool = false,
        hasAttachedTopSearchBar: Bool = false
    ) -> RootFloatingFeedTitlePlacement {
        if hasAttachedTopSearchBar, let windowSafeAreaInsets {
            let windowTopInset = max(windowSafeAreaInsets.top, 0)
            let navigationBarHeight = max(safeAreaInsets.top - windowTopInset, 0)
            if navigationBarHeight > navigationBarWithSearchDrawerMinHeight {
                let titleOffsetY = quantizedOffset(
                    -max(navigationBarHeight - minimumTopEdgeMargin, -navigationBarTitleOffsetY))
                return RootFloatingFeedTitlePlacement(
                    usesInlineTopChrome: false, titleOffsetY: titleOffsetY, extraTopSafeAreaPadding: 0)
            }
        }
        let isVerticalTrailingRail =
            usesDuoVerticalBar
            || AdaptiveLayoutPolicy.usesVerticalTrailingChromeRail(
                containerSize: containerSize, safeAreaInsets: safeAreaInsets)
            || (windowBoundsSize.flatMap { windowSize in
                windowSafeAreaInsets.map { windowInsets in
                    AdaptiveLayoutPolicy.usesVerticalTrailingChromeRail(
                        containerSize: windowSize, safeAreaInsets: windowInsets)
                }
            } ?? false)
        if isVerticalTrailingRail {
            return RootFloatingFeedTitlePlacement(
                usesInlineTopChrome: true, titleOffsetY: inlineTitleOffsetY,
                extraTopSafeAreaPadding: inlineTopSafeAreaPadding)
        }
        if hasAttachedTopSearchBar, let windowSafeAreaInsets {
            let windowTopInset = max(windowSafeAreaInsets.top, 0)
            let navigationBarHeight = max(safeAreaInsets.top - windowTopInset, 0)
            if navigationBarHeight > -navigationBarTitleOffsetY + minimumTopEdgeMargin {
                let titleOffsetY = quantizedOffset(-(navigationBarHeight - minimumTopEdgeMargin))
                return RootFloatingFeedTitlePlacement(
                    usesInlineTopChrome: false, titleOffsetY: titleOffsetY, extraTopSafeAreaPadding: 0)
            }
        }
        let effectiveTopSafeArea = max(safeAreaInsets.top, windowSafeAreaInsets?.top ?? 0)
        let titleOffsetY =
            (effectiveTopSafeArea > 0 && effectiveTopSafeArea < minimumNavigationBarTopSafeArea)
            ? quantizedOffset(-max(effectiveTopSafeArea - minimumTopEdgeMargin, 0)) : navigationBarTitleOffsetY
        return RootFloatingFeedTitlePlacement(
            usesInlineTopChrome: false, titleOffsetY: titleOffsetY, extraTopSafeAreaPadding: 0)
    }
}

private struct RootFloatingFeedTitleModifier: ViewModifier {
    private static func hasActiveNavigationTransition(in window: UIWindow?) -> Bool {
        guard let root = window?.rootViewController else { return false }
        var current: UIViewController? = root
        while let controller = current {
            if controller.transitionCoordinator != nil { return true }
            if let nav = controller as? UINavigationController {
                if nav.transitionCoordinator != nil { return true }
                current = nav.presentedViewController
                continue
            }
            if let tab = controller as? UITabBarController {
                if let selected = tab.selectedViewController {
                    if let nav = findNavigationController(in: selected) {
                        if nav.transitionCoordinator != nil { return true }
                        current = selected.presentedViewController ?? nav.presentedViewController
                    } else {
                        current = selected.presentedViewController
                    }
                    continue
                }
                break
            }
            if let split = controller as? UISplitViewController {
                current = split.viewControllers.last
            } else {
                current = controller.presentedViewController
            }
        }
        return false
    }
    private static func findNavigationController(in controller: UIViewController) -> UINavigationController? {
        if let nav = controller as? UINavigationController { return nav }
        for child in controller.children {
            if let nav = findNavigationController(in: child) { return nav }
        }
        return nil
    }
    @Environment(\.disablesDuoVerticalBar) private var disablesDuoVerticalBar
    @Environment(\.usesDuoVerticalBar) private var usesDuoVerticalBar
    @Environment(\.rootHiddenPageSwitcher) private var rootHiddenPageSwitcher
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    let title: String
    let state: FeedChromeTitleState
    @ObservedObject private var compactPillState: FeedChromeCompactPillState
    let accessibilityID: String
    let isEnabled: Bool
    let hasAttachedTopSearchBar: Bool
    let alignsToReadableMaxWidth: CGFloat?
    @State private var placement: RootFloatingFeedTitlePlacement
    @State private var hasMeasuredAttachedSearchPlacement: Bool
    @State private var titleLeadingPadding: CGFloat = 20
    init(
        title: String, state: FeedChromeTitleState, accessibilityID: String, isEnabled: Bool,
        hasAttachedTopSearchBar: Bool = false, alignsToReadableMaxWidth: CGFloat? = nil
    ) {
        self.title = title
        self.state = state
        _compactPillState = ObservedObject(wrappedValue: state.compactPillState)
        self.accessibilityID = accessibilityID
        self.isEnabled = isEnabled
        self.hasAttachedTopSearchBar = hasAttachedTopSearchBar
        self.alignsToReadableMaxWidth = alignsToReadableMaxWidth
        _hasMeasuredAttachedSearchPlacement = State(initialValue: !hasAttachedTopSearchBar)
        let resolvedInitial: RootFloatingFeedTitlePlacement
        if let window = UIApplication.shared.playbackDetailForegroundKeyWindow {
            let i = window.safeAreaInsets
            let windowInsets = EdgeInsets(top: i.top, leading: i.left, bottom: i.bottom, trailing: i.right)
            resolvedInitial = RootFloatingFeedTitleLayout.resolve(
                containerSize: window.bounds.size, safeAreaInsets: windowInsets,
                windowBoundsSize: window.bounds.size, windowSafeAreaInsets: windowInsets,
                hasAttachedTopSearchBar: hasAttachedTopSearchBar)
        } else {
            resolvedInitial = RootFloatingFeedTitlePlacement(
                usesInlineTopChrome: false, titleOffsetY: RootFloatingFeedTitleLayout.navigationBarTitleOffsetY,
                extraTopSafeAreaPadding: 0)
        }
        if hasAttachedTopSearchBar, !resolvedInitial.usesInlineTopChrome,
            resolvedInitial.titleOffsetY > RootFloatingFeedTitleLayout.defaultAttachedSearchDrawerTitleOffsetY
        {
            _placement = State(
                initialValue: RootFloatingFeedTitlePlacement(
                    usesInlineTopChrome: false,
                    titleOffsetY: RootFloatingFeedTitleLayout.defaultAttachedSearchDrawerTitleOffsetY,
                    extraTopSafeAreaPadding: 0))
        } else {
            _placement = State(initialValue: resolvedInitial)
        }
    }
    private var effectivePlacement: RootFloatingFeedTitlePlacement {
        if usesDuoVerticalBar,
            !(hasAttachedTopSearchBar && placement.titleOffsetY < RootFloatingFeedTitleLayout.navigationBarTitleOffsetY)
        {
            return RootFloatingFeedTitlePlacement(
                usesInlineTopChrome: true, titleOffsetY: RootFloatingFeedTitleLayout.inlineTitleOffsetY,
                extraTopSafeAreaPadding: RootFloatingFeedTitleLayout.inlineTopSafeAreaPadding)
        }
        return placement
    }
    func body(content: Content) -> some View {
        let activePlacement = effectivePlacement
        let currentPlacement = placement
        let hasMeasuredSearch = hasMeasuredAttachedSearchPlacement
        let activeVerticalBar = usesDuoVerticalBar
        let attachedTopSearchBar = hasAttachedTopSearchBar
        let activeSwitcher = isEnabled ? rootHiddenPageSwitcher : nil
        let usesLeadingToolbarSwitcher = activeSwitcher != nil && !activePlacement.usesInlineTopChrome
        let usesInlineSwitcher = activeSwitcher != nil && activePlacement.usesInlineTopChrome
        let usesSystemGlassCompactPill = compactPillState.isCompactPillActive
        let sizeClass = horizontalSizeClass
        let readableMaxWidth = alignsToReadableMaxWidth
        let resolvedLeadingPadding = readableMaxWidth != nil ? titleLeadingPadding : 20
        content.safeAreaPadding(.top, isEnabled ? activePlacement.extraTopSafeAreaPadding : 0).onGeometryChange(
            for: RootFloatingFeedTitlePlacement.self
        ) { proxy in
            let window = UIApplication.shared.playbackDetailForegroundKeyWindow
            let windowInsets = window.map {
                let i = $0.safeAreaInsets
                return EdgeInsets(top: i.top, leading: i.left, bottom: i.bottom, trailing: i.right)
            }
            let next = RootFloatingFeedTitleLayout.resolve(
                containerSize: proxy.size, safeAreaInsets: proxy.safeAreaInsets, windowBoundsSize: window?.bounds.size,
                windowSafeAreaInsets: windowInsets, usesDuoVerticalBar: activeVerticalBar,
                hasAttachedTopSearchBar: attachedTopSearchBar)
            if attachedTopSearchBar, hasMeasuredSearch, next != currentPlacement,
                next.usesInlineTopChrome == currentPlacement.usesInlineTopChrome,
                Self.hasActiveNavigationTransition(in: window)
            {
                return currentPlacement
            }
            return next
        } action: { next in
            if attachedTopSearchBar, !hasMeasuredAttachedSearchPlacement {
                hasMeasuredAttachedSearchPlacement = true
            }
            guard next != placement else { return }
            let changedChromeMode = next.usesInlineTopChrome != placement.usesInlineTopChrome
            placement = next
            if isEnabled && (changedChromeMode || !attachedTopSearchBar) {
                state.resetBaseline()
            }
        }.onGeometryChange(for: CGFloat.self) { proxy in
            guard let readableMaxWidth else { return 20 }
            let safeSize = AdaptiveLayoutPolicy.safeContentSize(for: proxy)
            let tier = AdaptiveLayoutPolicy.widthTier(containerSize: safeSize, horizontalSizeClass: sizeClass)
            guard tier != .compact else { return 20 }
            return AdaptiveLayoutPolicy.standardPageLeadingMargin(
                containerSize: safeSize, horizontalSizeClass: sizeClass, maxContentWidth: readableMaxWidth,
                adaptiveEnabled: true)
        } action: { nextLeading in
            if abs(titleLeadingPadding - nextLeading) > 0.5 { titleLeadingPadding = nextLeading }
        }.onChange(of: disablesDuoVerticalBar) { _, _ in
            state.resetBaseline()
        }.onChange(of: usesDuoVerticalBar) { _, _ in
            state.resetBaseline()
        }.toolbar {
            if usesLeadingToolbarSwitcher, let switcher = activeSwitcher {
                ToolbarItem(placement: .topBarLeading) {
                    RootHiddenPageTitleSwitcherMenu(
                        title: title, state: state, switcher: switcher,
                        usesToolbarOpticalLeadingInset: !usesSystemGlassCompactPill,
                        usesSystemGlassCompactPill: usesSystemGlassCompactPill)
                }
                .sharedBackgroundVisibility(usesSystemGlassCompactPill ? .automatic : .hidden)
            }
        }.overlay(alignment: .topLeading) {
            if usesInlineSwitcher, let switcher = activeSwitcher {
                RootHiddenPageTitleSwitcherMenu(title: title, state: state, switcher: switcher)
                    .padding(.leading, resolvedLeadingPadding)
                    .offset(y: activePlacement.titleOffsetY)
            } else if isEnabled && !usesLeadingToolbarSwitcher {
                FeedScrolledToolbarTitle(title: title, accessibilityID: accessibilityID, state: state).padding(
                    .leading, resolvedLeadingPadding
                ).padding(.trailing, 72).offset(y: activePlacement.titleOffsetY)
                    .opacity(!attachedTopSearchBar || hasMeasuredAttachedSearchPlacement ? 1 : 0)
            }
        }
    }
}

extension View {
    @ViewBuilder func rootFloatingFeedTitle(
        _ title: String, state: FeedChromeTitleState, accessibilityID: String, isEnabled: Bool = true,
        hasAttachedTopSearchBar: Bool = false, alignsToReadableMaxWidth: CGFloat? = nil
    ) -> some View {
        modifier(
            RootFloatingFeedTitleModifier(
                title: title, state: state, accessibilityID: accessibilityID, isEnabled: isEnabled,
                hasAttachedTopSearchBar: hasAttachedTopSearchBar, alignsToReadableMaxWidth: alignsToReadableMaxWidth))
    }
}

struct HomeTopBarMessagesButtonWithUnread: View {
    @ObservedObject var viewModel: AccountMessageCenterViewModel
    let onOpenMessages: () -> Void
    var body: some View {
        HomeTopBarMessagesButtonContent(
            unreadBadgeText: viewModel.hasUnreadMessages ? (viewModel.totalUnreadBadgeText ?? "1") : nil,
            onOpenMessages: onOpenMessages)
    }
}

struct HomeTopBarMessagesButtonContent: View {
    @EnvironmentObject private var sessionStore: SessionStore
    let unreadBadgeText: String?
    let onOpenMessages: () -> Void
    var body: some View {
        let activeBadgeText = HomeTopBarAvatarLayoutPolicy.normalizedUnreadBadgeText(
            unreadBadgeText, isLoggedIn: sessionStore.isLoggedIn)
        Button {
            Haptics.light()
            onOpenMessages()
        } label: {
            Image(systemName: "bell")
        }
        .tint(.primary)
        .foregroundStyle(.primary)
        .badge(activeBadgeText.map(Text.init))
        .accessibilityLabel("消息")
        .accessibilityValue(
            HomeTopBarUnreadPolicy.avatarAccessibilityValue(
                isLoggedIn: sessionStore.isLoggedIn, unreadBadgeText: activeBadgeText)
        )
        .accessibilityIdentifier("home.account.messages")
    }
}

struct HomeTopBarProfileButtonWithUnread: View {
    @ObservedObject var viewModel: AccountMessageCenterViewModel
    var usesVerticalBar = false
    var isDarkOverlaySurface = false
    let action: () -> Void
    let onOpenMessages: () -> Void
    var body: some View {
        HomeTopBarProfileButtonContent(
            unreadBadgeText: viewModel.hasUnreadMessages ? (viewModel.totalUnreadBadgeText ?? "1") : nil,
            usesVerticalBar: usesVerticalBar, isDarkOverlaySurface: isDarkOverlaySurface, action: action,
            onOpenMessages: onOpenMessages)
    }
}

struct HomeTopBarProfileButtonContent: View {
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @EnvironmentObject private var sessionStore: SessionStore
    let unreadBadgeText: String?
    var usesVerticalBar = false
    var isDarkOverlaySurface = false
    let action: () -> Void
    let onOpenMessages: () -> Void
    var body: some View {
        let increasedContrast = colorSchemeContrast == .increased
        let avatarSide = HomeTopBarAvatarLayoutPolicy.avatarDiameter
        let borderColor: Color = isDarkOverlaySurface ? .white : .primary
        let fallbackForeground: Color = isDarkOverlaySurface ? Color.white.opacity(0.78) : Color(.secondaryLabel)
        let buttonTint: Color = isDarkOverlaySurface ? .white : .primary
        Button {
            Haptics.light()
            action()
        } label: {
            AvatarRemoteImage(
                urlString: sessionStore.isLoggedIn ? sessionStore.user?.face : nil,
                pixelSize: HomeTopBarAvatarLayoutPolicy.avatarPixelSize
            ) {
                Image(systemName: "person.crop.circle.fill")
                    .resizable()
                    .scaledToFit()
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(fallbackForeground)
            }
            .frame(width: avatarSide, height: avatarSide)
            .clipShape(Circle())
            .overlay {
                Circle().strokeBorder(
                    borderColor.opacity(
                        HomeTopBarAvatarLayoutPolicy.borderOpacity(increasedContrast: increasedContrast)),
                    lineWidth: HomeTopBarAvatarLayoutPolicy.borderLineWidth(increasedContrast: increasedContrast)
                )
            }
            .contentShape(Circle())
            .accessibilityHidden(true)
        }
        .tint(buttonTint)
        .accessibilityLabel(HomeTopBarUnreadPolicy.avatarAccessibilityLabel(isLoggedIn: sessionStore.isLoggedIn))
        .accessibilityValue(sessionStore.isLoggedIn ? (sessionStore.user?.uname ?? "已登录") : "前往登录")
        .accessibilityIdentifier("home.account.avatar")
    }
}
