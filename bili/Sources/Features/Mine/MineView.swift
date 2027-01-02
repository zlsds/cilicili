import Combine
import Foundation
import SwiftUI
import UIKit

struct MineView: View {
    @EnvironmentObject private var dependencies: AppDependencies
    @EnvironmentObject private var sessionStore: SessionStore
    @Environment(\.isRootTabContent) private var isRootTabContent
    @ObservedObject var holder: MineViewModelHolder
    @Binding var searchText: String
    var isSearchFocused: FocusState<Bool>.Binding
    let hasBackButton: Bool
    let onOpenRoute: (MineOverlayRoute) -> Void
    @State private var loginSheet: LoginSheet?
    @State private var isSearching = false
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @StateObject private var titleState = FeedChromeTitleState()
    @State private var loadedMainAccountCredentialVersion: Int?
    @State private var loadedHistoryAccountCredentialVersion: Int?
    @State private var loadedInteractionAccountCredentialVersion: Int?
    var body: some View {
        let usesNativePhoneSearchBar = UIDevice.current.userInterfaceIdiom != .pad
        let showsFloatingTitle =
            isRootTabContent && usesNativePhoneSearchBar && !isSearching && !isSearchFocused.wrappedValue
        Group {
            if let viewModel = holder.viewModel, let accountMessageViewModel = holder.accountMessageViewModel {
                if UIDevice.current.userInterfaceIdiom == .pad {
                    padContent(viewModel, accountMessageViewModel: accountMessageViewModel)
                } else {
                    content(viewModel, accountMessageViewModel: accountMessageViewModel)
                }
            } else {
                ProgressView().task {
                    holder.configure(
                        api: dependencies.api, sessionStore: sessionStore,
                        accountMessageService: dependencies.accountMessageService)
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(.systemBackground))
            .duoCoverFullWidthContainer().rootFloatingFeedTitle(
                AppTab.mine.title, state: titleState, accessibilityID: "mine.feed.title",
                isEnabled: showsFloatingTitle, hasAttachedTopSearchBar: usesNativePhoneSearchBar
            ).onChange(of: hasBackButton) { _, hasBack in
                if hasBack {
                    isSearching = false
                }
            }.navigationTitle("").toolbarBackground(.hidden, for: .navigationBar)
                .toolbarVisibility(.visible, for: .navigationBar).toolbarTitleDisplayMode(.inline).sheet(item: $loginSheet) {
            sheet in
            if let viewModel = holder.viewModel {
                switch sheet {
                case .web:
                    BiliWebLoginView { cookies in
                        Task {
                            await viewModel.completeWebLogin(with: cookies)
                            loginSheet = nil
                        }
                    }
                case .qrCode: QRCodeLoginView(viewModel: viewModel)
                case .sms: SMSLoginView(viewModel: viewModel)
                }
            }
        }
    }
    private func padContent(_ viewModel: MineViewModel, accountMessageViewModel: AccountMessageCenterViewModel) -> some View {
        GeometryReader { proxy in
            let layout = MineSplitPaneLayout.resolve(width: proxy.size.width, isRegular: horizontalSizeClass == .regular)
            let effectiveRoute = MineSplitPaneLayout.resolvedWideRoute(
                selected: holder.selectedWideRoute, isWideSplit: layout != nil, isLoggedIn: sessionStore.isLoggedIn)
            let showsRail = layout != nil || effectiveRoute == nil
            HStack(spacing: 0) {
                let railHeaderLeading: CGFloat = {
                    if let layout { return layout.railInset + 16 }
                    return AdaptiveLayoutPolicy.standardPageLeadingMargin(
                        containerSize: proxy.size, horizontalSizeClass: horizontalSizeClass,
                        maxContentWidth: AdaptiveLayoutPolicy.formListMaxWidth, adaptiveEnabled: true) + 16
                }()
                if showsRail {
                    VStack(alignment: .leading, spacing: 0) {
                        // The iPad rail owns its title and its scrolling content. The
                        // whole-window floating feed title is for the phone, not a split pane.
                        Text(AppTab.mine.title).font(.title2.weight(.semibold))
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, railHeaderLeading)
                            .padding(.top, 8).padding(.bottom, 10)
                            .accessibilityIdentifier("mine.feed.title")
                            .accessibilityAddTraits(.isHeader)
                        content(viewModel, accountMessageViewModel: accountMessageViewModel,
                            routeAction: layout != nil ? { next in
                                isSearchFocused.wrappedValue = false
                                holder.selectedWideRoute = next
                            } : nil, tracksFloatingTitle: false, usesNativeSearchBar: false)
                            .environment(\.mineSplitPaneHorizontalInset, layout?.railInset)
                            .environment(\.mineWideSelectedRoute, layout != nil ? effectiveRoute : nil)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                    .background(Color(uiColor: .systemGroupedBackground))
                    .frame(width: layout?.railWidth ?? proxy.size.width,
                        height: proxy.size.height, alignment: .topLeading)
                    .clipped()
                }
                if layout != nil { Divider().frame(width: MineSplitPaneLayout.dividerWidth) }
                if let route = effectiveRoute {
                    let detailWidth = layout?.detailWidth ?? proxy.size.width
                    let detailHeaderLeading: CGFloat = {
                        if let layout {
                            return AdaptiveLayoutPolicy.readableHorizontalContentMargin(
                                containerWidth: layout.detailWidth, baseInset: layout.detailInset,
                                maxContentWidth: AdaptiveLayoutPolicy.formListMaxWidth, adaptiveEnabled: true) + 16
                        }
                        return AdaptiveLayoutPolicy.standardPageLeadingMargin(
                            containerSize: proxy.size, horizontalSizeClass: horizontalSizeClass,
                            maxContentWidth: AdaptiveLayoutPolicy.formListMaxWidth, adaptiveEnabled: true)
                    }()
                    VStack(alignment: .leading, spacing: 0) {
                        if layout == nil {
                            HStack {
                                Button {
                                    holder.selectedWideRoute = nil
                                } label: {
                                    Label("我的", systemImage: "chevron.backward")
                                        .frame(minHeight: MinePresentationPolicy.minimumInteractiveHitHeight)
                                }.accessibilityIdentifier("mine.split.back")
                                Spacer(minLength: 0)
                            }.padding(.horizontal, detailHeaderLeading)
                        } else {
                            Text(route.navigationDisplayTitle)
                                .font(.title2.weight(.semibold))
                                .foregroundStyle(.primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, detailHeaderLeading)
                                .padding(.top, 8).padding(.bottom, 10)
                                .accessibilityAddTraits(.isHeader)
                                .accessibilityIdentifier("mine.split.detailTitle")
                        }
                        RootMineNavigationDestination(route: route, holder: holder, libraryStore: dependencies.libraryStore,
                            sessionStore: sessionStore, api: dependencies.api, embedded: true)
                            .environment(\.mineSplitPaneHorizontalInset, layout?.detailInset)
                            // A RootTab reselect belongs to the left list, not its detail.
                            .environment(\.rootTabScrollRequest, nil)
                    }.id(route)
                        .background(Color(uiColor: .systemGroupedBackground))
                        .frame(width: detailWidth,
                            height: proxy.size.height, alignment: .topLeading)
                        .clipped()
                } else if let layout {
                    ContentUnavailableView("请选择项目", systemImage: "sidebar.right")
                        .frame(width: layout.detailWidth, height: proxy.size.height)
                }
            }.frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
                .onAppear {
                    if layout != nil, holder.selectedWideRoute == nil {
                        holder.selectedWideRoute = MineSplitPaneLayout.defaultWideRoute(isLoggedIn: sessionStore.isLoggedIn)
                    }
                }
                .onChange(of: layout != nil) { _, isWide in
                    if isWide, holder.selectedWideRoute == nil {
                        holder.selectedWideRoute = MineSplitPaneLayout.defaultWideRoute(isLoggedIn: sessionStore.isLoggedIn)
                    }
                }
        }
    }

    @ViewBuilder private func content(
        _ viewModel: MineViewModel, accountMessageViewModel: AccountMessageCenterViewModel,
        routeAction: ((MineOverlayRoute) -> Void)? = nil, tracksFloatingTitle: Bool = true,
        usesNativeSearchBar: Bool = true
    ) -> some View {
        let openRoute: (MineOverlayRoute) -> Void = { route in
            isSearching = false
            (routeAction ?? onOpenRoute)(route)
        }
        MineContentView(
            viewModel: viewModel, accountMessageViewModel: accountMessageViewModel, sessionStore: sessionStore,
            libraryStore: dependencies.libraryStore, onQRCodeLogin: { loginSheet = .qrCode },
            onSMSLogin: { loginSheet = .sms }, onWebLogin: { loginSheet = .web }, onOpenRoute: openRoute,
            searchText: $searchText, isSearchFocused: isSearchFocused,
            titleState: tracksFloatingTitle ? titleState : nil,
            usesNativeSearchBar: usesNativeSearchBar,
            isSearching: usesNativeSearchBar ? $isSearching : nil
        ).task(
            id: MineAccountRefreshTaskID(
                mainCredentialVersion: sessionStore.playbackCredentialVersion,
                historyCredentialVersion: sessionStore.historyAccountCredentialVersion,
                interactionCredentialVersion: sessionStore.interactionAccountCredentialVersion)
        ) {
            guard sessionStore.isLoggedIn else {
                loadedMainAccountCredentialVersion = nil
                loadedHistoryAccountCredentialVersion = nil
                loadedInteractionAccountCredentialVersion = nil
                return
            }
            let mainVersion = sessionStore.playbackCredentialVersion
            let historyVersion = sessionStore.historyAccountCredentialVersion
            let interactionVersion = sessionStore.interactionAccountCredentialVersion
            let mainChanged = loadedMainAccountCredentialVersion != mainVersion
            let historyChanged = loadedHistoryAccountCredentialVersion != historyVersion
            let interactionChanged = loadedInteractionAccountCredentialVersion != interactionVersion
            loadedMainAccountCredentialVersion = mainVersion
            loadedHistoryAccountCredentialVersion = historyVersion
            loadedInteractionAccountCredentialVersion = interactionVersion
            if mainChanged {
                async let userRefresh: Void = viewModel.refreshUser()
                async let unreadRefresh: Void = accountMessageViewModel.refreshUnread()
                _ = await (userRefresh, unreadRefresh)
                return
            }
            let historyNeeds = historyChanged && viewModel.historyState == .loaded
            let watchLaterNeeds = historyChanged && viewModel.watchLaterState == .loaded
            let favoritesNeed = interactionChanged && viewModel.favoriteState == .loaded
            if historyNeeds || watchLaterNeeds || favoritesNeed {
                async let h: Void = historyNeeds ? viewModel.refreshHistory() : ()
                async let w: Void = watchLaterNeeds ? viewModel.refreshWatchLater() : ()
                async let f: Void = favoritesNeed ? viewModel.refreshFavorites() : ()
                _ = await (h, w, f)
            }
        }
    }
}

private struct MineAccountRefreshTaskID: Hashable {
    let mainCredentialVersion, historyCredentialVersion, interactionCredentialVersion: Int
}

struct MinePadSidebarView: View {
    @EnvironmentObject private var dependencies: AppDependencies
    @EnvironmentObject private var sessionStore: SessionStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @ObservedObject var holder: MineViewModelHolder
    @Binding var searchText: String
    var isSearchFocused: FocusState<Bool>.Binding
    let selectedRoute: MineOverlayRoute?
    let onSelectRoute: (MineOverlayRoute) -> Void
    @State private var loginSheet: LoginSheet?
    @State private var loadedMainAccountCredentialVersion: Int?
    @State private var loadedHistoryAccountCredentialVersion: Int?
    @State private var loadedInteractionAccountCredentialVersion: Int?

    var body: some View {
        Group {
            if let viewModel = holder.viewModel, let accountMessageViewModel = holder.accountMessageViewModel {
                MineContentView(
                    viewModel: viewModel, accountMessageViewModel: accountMessageViewModel, sessionStore: sessionStore,
                    libraryStore: dependencies.libraryStore, onQRCodeLogin: { loginSheet = .qrCode },
                    onSMSLogin: { loginSheet = .sms }, onWebLogin: { loginSheet = .web },
                    onOpenRoute: onSelectRoute,
                    searchText: $searchText, isSearchFocused: isSearchFocused,
                    titleState: nil,
                    usesNativeSearchBar: true,
                    searchPlacement: .sidebar,
                    isSearching: nil
                )
                .environment(\.mineWideSelectedRoute, horizontalSizeClass == .regular ? selectedRoute : nil)
                .environment(\.mineSplitPaneHorizontalInset, horizontalSizeClass == .regular ? 10 : nil)
                .task(
                    id: MineAccountRefreshTaskID(
                        mainCredentialVersion: sessionStore.playbackCredentialVersion,
                        historyCredentialVersion: sessionStore.historyAccountCredentialVersion,
                        interactionCredentialVersion: sessionStore.interactionAccountCredentialVersion)
                ) {
                    guard sessionStore.isLoggedIn else {
                        loadedMainAccountCredentialVersion = nil
                        loadedHistoryAccountCredentialVersion = nil
                        loadedInteractionAccountCredentialVersion = nil
                        return
                    }
                    let mainVersion = sessionStore.playbackCredentialVersion
                    let historyVersion = sessionStore.historyAccountCredentialVersion
                    let interactionVersion = sessionStore.interactionAccountCredentialVersion
                    let mainChanged = loadedMainAccountCredentialVersion != mainVersion
                    let historyChanged = loadedHistoryAccountCredentialVersion != historyVersion
                    let interactionChanged = loadedInteractionAccountCredentialVersion != interactionVersion
                    loadedMainAccountCredentialVersion = mainVersion
                    loadedHistoryAccountCredentialVersion = historyVersion
                    loadedInteractionAccountCredentialVersion = interactionVersion
                    if mainChanged {
                        async let userRefresh: Void = viewModel.refreshUser()
                        async let unreadRefresh: Void = accountMessageViewModel.refreshUnread()
                        _ = await (userRefresh, unreadRefresh)
                        return
                    }
                    let historyNeeds = historyChanged && viewModel.historyState == .loaded
                    let watchLaterNeeds = historyChanged && viewModel.watchLaterState == .loaded
                    let favoritesNeed = interactionChanged && viewModel.favoriteState == .loaded
                    if historyNeeds || watchLaterNeeds || favoritesNeed {
                        async let h: Void = historyNeeds ? viewModel.refreshHistory() : ()
                        async let w: Void = watchLaterNeeds ? viewModel.refreshWatchLater() : ()
                        async let f: Void = favoritesNeed ? viewModel.refreshFavorites() : ()
                        _ = await (h, w, f)
                    }
                }
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(.systemGroupedBackground))
                    .task {
                        holder.configure(
                            api: dependencies.api, sessionStore: sessionStore,
                            accountMessageService: dependencies.accountMessageService)
                    }
            }
        }
        .navigationTitle(AppTab.mine.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.automatic, for: .navigationBar)
        .toolbarVisibility(.visible, for: .navigationBar)
        .navigationSplitViewColumnWidth(min: 280, ideal: 304, max: 344)
        .sheet(item: $loginSheet) { sheet in
            if let viewModel = holder.viewModel {
                switch sheet {
                case .web:
                    BiliWebLoginView { cookies in
                        Task {
                            await viewModel.completeWebLogin(with: cookies)
                            loginSheet = nil
                        }
                    }
                case .qrCode: QRCodeLoginView(viewModel: viewModel)
                case .sms: SMSLoginView(viewModel: viewModel)
                }
            }
        }
    }
}

private enum LoginSheet: Identifiable, Hashable {
    case qrCode, sms, web
    var id: Self { self }
}

@MainActor final class MineViewModelHolder: ObservableObject {
    @Published var viewModel: MineViewModel?
    @Published var accountMessageViewModel: AccountMessageCenterViewModel?
    // RootTab retains this holder across tab switches, unlike the transient Form.
    @Published var selectedWideRoute: MineOverlayRoute?
    @Published private(set) var totalUnreadMessageCount = 0
    private var cancellable: AnyCancellable?
    private var messageUnreadCancellable: AnyCancellable?
    private var lastSnapshot: MineRenderSnapshot?
    func configure(api: BiliAPIClient, sessionStore: SessionStore, accountMessageService: AccountMessageService) {
        if viewModel == nil {
            let viewModel = MineViewModel(api: api, sessionStore: sessionStore)
            self.viewModel = viewModel
            lastSnapshot = MineRenderSnapshot(viewModel)
            cancellable = viewModel.objectWillChange.sink { [weak self] _ in
                Task { @MainActor [weak self, weak viewModel] in
                    guard let self, let viewModel else { return }
                    let snapshot = MineRenderSnapshot(viewModel)
                    guard snapshot != self.lastSnapshot else { return }
                    self.lastSnapshot = snapshot
                    self.objectWillChange.send()
                }
            }
        }
        if accountMessageViewModel == nil {
            let messageViewModel = AccountMessageCenterViewModel(
                service: accountMessageService, sessionStore: sessionStore)
            accountMessageViewModel = messageViewModel
            totalUnreadMessageCount = messageViewModel.unreadSummary.total + messageViewModel.privateMessageUnreadCount
            messageUnreadCancellable = Publishers.CombineLatest(
                messageViewModel.$unreadSummary, messageViewModel.$privateMessageUnreadCount
            ).map { $0.total + $1 }.removeDuplicates().sink { [weak self] count in
                self?.totalUnreadMessageCount = count
            }
        }
    }
}

private struct MineRenderSnapshot: Equatable {
    let state: LoadingState
    let loginMessage: String
    let qrLoginState: QRCodeLoginState
    let historyState, favoriteState, watchLaterState: LoadingState
    let followerCount, followingCount: Int?
    let accountLibraryRevision: Int
    init(_ viewModel: MineViewModel) {
        state = viewModel.state
        loginMessage = viewModel.loginMessage
        qrLoginState = viewModel.qrLoginState
        historyState = viewModel.historyState
        favoriteState = viewModel.favoriteState
        watchLaterState = viewModel.watchLaterState
        followerCount = viewModel.followerCount
        followingCount = viewModel.followingCount
        accountLibraryRevision = viewModel.accountLibraryRevision
    }
}

nonisolated struct MineSplitPaneLayout: Equatable, Sendable {
    static let minimumWidth: CGFloat = 780
    static let dividerWidth: CGFloat = 1
    let railWidth, detailWidth, railInset, detailInset: CGFloat
    static func resolve(width: CGFloat, isRegular: Bool) -> Self? {
        guard isRegular, width.isFinite, width >= minimumWidth else { return nil }
        let minRail: CGFloat = width >= 820 ? 304 : 280
        let rail = min(344, max(minRail, floor(width * 0.27)))
        let detail = width - rail - dividerWidth
        return Self(railWidth: rail, detailWidth: detail, railInset: 10,
            detailInset: min(32, max(16, floor(detail * 0.035))))
    }
    static func defaultWideRoute(isLoggedIn: Bool) -> MineOverlayRoute {
        isLoggedIn ? .history : .interfaceSettings
    }
    static func resolvedWideRoute(
        selected: MineOverlayRoute?, isWideSplit: Bool, isLoggedIn: Bool
    ) -> MineOverlayRoute? {
        if let selected { return selected }
        return isWideSplit ? defaultWideRoute(isLoggedIn: isLoggedIn) : nil
    }
}

extension EnvironmentValues {
    @Entry var mineWideSelectedRoute: MineOverlayRoute? = nil
    @Entry var isEmbeddedMineRoot: Bool = false
}

nonisolated enum MinePresentationPolicy {
    static let minimumInteractiveHitHeight: CGFloat = 44
    static let loginCardCornerRadius: CGFloat = 14

    enum LoginBadgeTone: Equatable, Sendable {
        case prominent
        case blue
        case neutral
    }

    static func copyableUIDString(mid: Int?) -> String? {
        guard let mid, mid > 0 else { return nil }
        return String(mid)
    }

    static func accountActionChipTitle(accountCount: Int, copiedUID: String?) -> String {
        if let copiedUID { return "已复制 \(copiedUID)" }
        return accountCount > 1 ? "切换 (\(accountCount))" : "UID / 切换"
    }
}

private struct MineLoginCardButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.92 : 1)
            .scaleEffect((!reduceMotion && configuration.isPressed) ? 0.985 : 1)
            .animation(reduceMotion ? nil : .smooth(duration: 0.14), value: configuration.isPressed)
    }
}

struct MineContentView: View {
    @Environment(\.appThemeTintColor) private var appTintColor
    let viewModel: MineViewModel
    let accountMessageViewModel: AccountMessageCenterViewModel
    @ObservedObject var sessionStore: SessionStore
    let libraryStore: LibraryStore
    let onQRCodeLogin: () -> Void
    let onSMSLogin: () -> Void
    let onWebLogin: () -> Void
    let onOpenRoute: (MineOverlayRoute) -> Void
    @Binding var searchText: String
    var isSearchFocused: FocusState<Bool>.Binding
    var titleState: FeedChromeTitleState? = nil
    var usesNativeSearchBar: Bool = true
    var searchPlacement: SearchFieldPlacement = .automatic
    var isSearching: Binding<Bool>? = nil
    @State private var isConfirmingLogout = false
    @State private var selectedRelationKind: MineAccountRelationKind?
    var body: some View {
        let formContent = Form {
            if !usesNativeSearchBar {
                inlineSearchSection
            }
            if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                normalSections
            } else {
                MineSearchResultsSection(query: searchText, onOpenRoute: onOpenRoute)
            }
        }.tint(appTintColor).formStyle(.grouped).contentMargins(.top, 0, for: .scrollContent)
            .standardPageHorizontalContentMargins().formScrollsToTopOnRootTabReselection()
            .oledPureBlackBackground(fallback: Color(.systemGroupedBackground))
            .onScrollGeometryChange(
                for: MineTitleScrollSample.self
            ) { geometry in
                MineTitleScrollSample(
                    sum: geometry.contentOffset.y + geometry.contentInsets.top, insetsTop: geometry.contentInsets.top)
                    .quantized
            } action: { _, sample in
                titleState?.update(
                    scrollSum: sample.sum, insetsTop: sample.insetsTop, tracksRefreshInsetInflation: false)
            }.nativeTopScrollEdgeEffect(hidesRootNavigationTitle: false).scrollDismissesKeyboard(.interactively)
            .navigationDestination(item: $selectedRelationKind) { kind in
                MineAccountRelationsView(
                    kind: kind, api: viewModel.api, sessionStore: sessionStore, mineViewModel: viewModel
                )
                .id(kind)
                .environment(\.isRootTabContent, false)
                .environment(\.mineSplitPaneHorizontalInset, nil)
                .toolbarVisibility(.visible, for: .navigationBar)
                .bottomBarBackButton()
                .navigationHistoryTitle(kind.title)
            }
        if usesNativeSearchBar {
            if let isSearching {
                formContent
                    .searchable(
                        text: $searchText, isPresented: isSearching, placement: searchPlacement,
                        prompt: "搜索设置与功能")
                    .searchFocused(isSearchFocused)
            } else {
                formContent
                    .searchable(text: $searchText, placement: searchPlacement, prompt: "搜索设置与功能")
                    .searchFocused(isSearchFocused)
            }
        } else {
            formContent
        }
    }
    private var inlineSearchSection: some View {
        Section {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").font(.body.weight(.medium)).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("搜索我的页功能", text: $searchText).focused(isSearchFocused).textInputAutocapitalization(.never)
                    .autocorrectionDisabled().submitLabel(.search).onSubmit { isSearchFocused.wrappedValue = false }
                    .accessibilityIdentifier("mine.search.field")
                if !searchText.isEmpty {
                    Button {
                        Haptics.light()
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            .frame(
                                width: MinePresentationPolicy.minimumInteractiveHitHeight,
                                height: MinePresentationPolicy.minimumInteractiveHitHeight
                            ).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel("清除搜索").accessibilityIdentifier("mine.search.clear")
                }
                if isSearchFocused.wrappedValue || !searchText.isEmpty {
                    Button {
                        Haptics.light()
                        searchText = ""
                        isSearchFocused.wrappedValue = false
                    } label: {
                        Text("取消").font(.subheadline.weight(.medium)).foregroundStyle(appTintColor)
                            .padding(.horizontal, 8)
                            .frame(
                                minWidth: MinePresentationPolicy.minimumInteractiveHitHeight,
                                minHeight: MinePresentationPolicy.minimumInteractiveHitHeight
                            ).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityIdentifier("mine.search.cancel")
                }
            }.frame(minHeight: MinePresentationPolicy.minimumInteractiveHitHeight)
                .listRowInsets(EdgeInsets(top: 4, leading: 14, bottom: 4, trailing: 6)).listRowBackground(
                Color(.tertiarySystemFill)
            ).listRowSeparator(.hidden)
        }
    }
    @ViewBuilder private var normalSections: some View {
        if let error = sessionStore.credentialStorageError {
            Section("账号读取暂不可用") {
                Text(error).foregroundStyle(.secondary)
                Button("重试读取账号") { sessionStore.retryCredentialStorage() }.accessibilityIdentifier(
                    "mine.account.retryStorage")
            }
        }
        MineAccountSection(
            viewModel: viewModel, sessionStore: sessionStore, onQRCodeLogin: onQRCodeLogin, onSMSLogin: onSMSLogin,
            onWebLogin: onWebLogin, onOpenRoute: onOpenRoute,
            onSelectRelationKind: { selectedRelationKind = $0 },
            onRequestLogoutAll: { isConfirmingLogout = true })
        MineAccountLibrarySection(
            accountMessageViewModel: accountMessageViewModel, isLoggedIn: sessionStore.isLoggedIn,
            onOpenRoute: onOpenRoute)
        MineSettingsSection(libraryStore: libraryStore, onOpenRoute: onOpenRoute)
        MineAboutSection()
        if sessionStore.isLoggedIn {
            Section {
                Button(role: .destructive) {
                    isConfirmingLogout = true
                } label: {
                    Text(sessionStore.accounts.count > 1 ? "退出所有账号" : "退出登录").frame(
                        maxWidth: .infinity, alignment: .center)
                }.accessibilityIdentifier("mine.account.logout")
            }.confirmationDialog(
                sessionStore.accounts.count > 1 ? "确认退出所有账号？" : "确认退出登录？",
                isPresented: $isConfirmingLogout, titleVisibility: .visible
            ) {
                Button(sessionStore.accounts.count > 1 ? "退出所有账号" : "退出登录", role: .destructive) {
                    viewModel.logout()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text(
                    sessionStore.accounts.count > 1
                        ? "将清除本地已保存的 \(sessionStore.accounts.count) 个账号凭证与登录 Cookie，需重新登录。"
                        : "将清除当前账号的本地登录凭证与 Cookie，需重新登录。")
            }
        }
    }
}

struct MineTabBottomSearchAccessory: View {
    @Binding var text: String
    let onActivate: () -> Void
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    var body: some View {
        let trimmedEmpty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        Button(action: onActivate) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").font(.body.weight(.medium)).foregroundStyle(.secondary)
                Text(trimmedEmpty ? (placement == .inline ? "搜索" : "搜索我的页功能") : text).foregroundStyle(
                    text.isEmpty ? .secondary : .primary
                ).lineLimit(1)
                Spacer(minLength: 0)
            }.frame(
                maxWidth: .infinity, minHeight: MinePresentationPolicy.minimumInteractiveHitHeight
            ).padding(
                .horizontal, placement == .inline ? 12 : 16
            ).contentShape(Capsule())
        }.buttonStyle(.plain).accessibilityLabel(trimmedEmpty ? "搜索我的页功能" : "搜索：\(text)")
            .accessibilityIdentifier("mine.search.field")
    }
}

private struct MineTitleScrollSample: Equatable {
    let sum, insetsTop: CGFloat
    var quantized: Self {
        let clampedInsets = (insetsTop * 2).rounded() / 2
        let clampedSum: CGFloat
        if sum > FeedChromeTitleState.fadeDistance + 4 {
            clampedSum = FeedChromeTitleState.fadeDistance + 4
        } else {
            clampedSum = (sum * 2).rounded() / 2
        }
        return Self(sum: clampedSum, insetsTop: clampedInsets)
    }
}

enum MineOverlayRoute: Hashable {
    case accountMessages, accountManagement, history, favorites, watchLater, offlineCaches
    case interfaceSettings, homeAndSearchSettings, detailAndCommentSettings, playbackSettings
    case cacheSettings, settingsBackup, developerDiagnostics, contentFilterSettings, privacySettings
    var navigationDisplayTitle: String {
        switch self {
        case .accountMessages: "通知"
        case .accountManagement: "账号管理"
        case .history: AccountLibraryKind.history.title
        case .favorites: AccountLibraryKind.favorites.title
        case .watchLater: AccountLibraryKind.watchLater.title
        case .offlineCaches: "离线缓存"
        case .interfaceSettings: "外观与显示"
        case .homeAndSearchSettings: "首页、动态与搜索"
        case .detailAndCommentSettings: "详情与评论"
        case .playbackSettings: "播放设置"
        case .cacheSettings: "缓存管理"
        case .settingsBackup: "设置备份与恢复"
        case .developerDiagnostics: "开发者诊断"
        case .contentFilterSettings: "内容过滤"
        case .privacySettings: "隐私设置"
        }
    }
    var isSettingsRoute: Bool {
        switch self {
        case .accountMessages, .history, .favorites, .watchLater, .offlineCaches: false
        default: true
        }
    }
}

struct MineOverlayNavigationButton<Label: View>: View {
    @Environment(\.mineWideSelectedRoute) private var selectedRoute
    let route: MineOverlayRoute
    let action: () -> Void
    @ViewBuilder let label: () -> Label
    init(route: MineOverlayRoute, _ action: @escaping () -> Void, @ViewBuilder label: @escaping () -> Label) {
        self.route = route
        self.action = action
        self.label = label
    }
    private var button: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                label()
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(.isLink)
    }
    var body: some View {
        if selectedRoute == route {
            button.listRowBackground(Color(uiColor: .secondarySystemFill)).accessibilityAddTraits(.isSelected)
        } else { button }
    }
}

struct MineAccountSection: View {
    @ObservedObject var viewModel: MineViewModel
    @ObservedObject var sessionStore: SessionStore
    let onQRCodeLogin: () -> Void
    let onSMSLogin: () -> Void
    let onWebLogin: () -> Void
    let onOpenRoute: (MineOverlayRoute) -> Void
    var onSelectRelationKind: (MineAccountRelationKind) -> Void = { _ in }
    let onRequestLogoutAll: () -> Void
    var body: some View {
        Section {
            if sessionStore.isLoggedIn {
                MineAccountSwitcherMenu(
                    sessionStore: sessionStore, onOpenRoute: onOpenRoute, onLogoutAll: onRequestLogoutAll)
                MineAccountStatsBar(
                    followerCount: viewModel.followerCount,
                    followingCount: viewModel.followingCount,
                    onSelect: onSelectRelationKind
                )
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                MineOverlayNavigationButton(route: .accountManagement) {
                    onOpenRoute(.accountManagement)
                } label: {
                    let count = sessionStore.accounts.count
                    SettingsNavigationRow(
                        title: "账号管理与分流", subtitle: count > 1 ? "已登录 \(count) 个账号 · 切换与身份分配" : "添加账号或分配播放与互动身份",
                        systemImage: "person.2.fill", iconBackgroundColor: .blue)
                }.accessibilityIdentifier("mine.account.management")
            } else {
                MineLoginPanelView(
                    message: viewModel.loginMessage, onQRCodeLogin: onQRCodeLogin, onSMSLogin: onSMSLogin,
                    onWebLogin: onWebLogin)
            }
        }
    }
}

private struct MineAccountStatButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.6 : 1)
            .background(configuration.isPressed ? Color(.tertiarySystemFill).opacity(0.6) : Color.clear)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private struct MineAccountStatsBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let followerCount: Int?
    let followingCount: Int?
    let onSelect: (MineAccountRelationKind) -> Void

    var body: some View {
        HStack(spacing: 0) {
            statColumn(kind: .followers, count: followerCount)
            Rectangle()
                .fill(Color(uiColor: .separator).opacity(0.35))
                .frame(width: 0.5, height: 28)
                .accessibilityHidden(true)
            statColumn(kind: .followings, count: followingCount)
        }
    }

    private func statColumn(kind: MineAccountRelationKind, count: Int?) -> some View {
        let formatted = MineAccountStatPolicy.formattedCount(count)
        return Button {
            Haptics.light()
            onSelect(kind)
        } label: {
            VStack(spacing: 2) {
                Text(formatted)
                    .font(.title2.weight(.bold))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .contentTransition(reduceMotion ? .identity : .numericText())
                    .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: count)
                Text(kind.statLabel)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(MineAccountStatButtonStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(kind.statLabel) \(formatted)")
        .accessibilityHint("轻点查看\(kind.title)")
        .accessibilityAddTraits(.isLink)
        .accessibilityIdentifier("mine.account.stat.\(kind.rawValue)")
    }
}

private struct MineAccountSwitcherMenu: View {
    @Environment(\.openVideoOwnerRouteAction) private var openVideoOwnerRoute
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.mineSplitPaneHorizontalInset) private var mineSplitPaneHorizontalInset
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var sessionStore: SessionStore
    let onOpenRoute: (MineOverlayRoute) -> Void
    let onLogoutAll: () -> Void
    @State private var inlineErrorMessage: String?
    @State private var copiedUID: String?
    @State private var resetTask: Task<Void, Never>?
    private var currentOwner: VideoOwner? {
        guard let user = sessionStore.user, let mid = user.mid, mid > 0 else { return nil }
        return VideoOwner(mid: mid, name: user.uname ?? "已登录", face: user.face)
    }
    var body: some View {
        let uidValue = sessionStore.user?.mid ?? 0
        let copyableUID = MinePresentationPolicy.copyableUIDString(mid: uidValue)
        let isCompactRail = mineSplitPaneHorizontalInset != nil
        let stacksVertically = dynamicTypeSize.isAccessibilitySize
        VStack(alignment: .leading, spacing: 6) {
            if stacksVertically {
                VStack(alignment: .leading, spacing: 10) {
                    accountHeaderContent(uidValue: uidValue, isCompactRail: isCompactRail)
                    accountSwitcherMenuButton(
                        uidValue: uidValue, copyableUID: copyableUID, isCompactRail: isCompactRail,
                        isAccessibilityLayout: true)
                }
            } else {
                HStack(spacing: isCompactRail ? 8 : 10) {
                    accountHeaderContent(uidValue: uidValue, isCompactRail: isCompactRail)
                    accountSwitcherMenuButton(
                        uidValue: uidValue, copyableUID: copyableUID, isCompactRail: isCompactRail,
                        isAccessibilityLayout: false)
                }
            }

            if let inlineErrorMessage {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    Text(inlineErrorMessage).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                }.padding(.top, 2)
            }
        }.onDisappear {
            resetTask?.cancel()
            resetTask = nil
        }
    }
    @ViewBuilder private func accountHeaderContent(uidValue: Int, isCompactRail: Bool) -> some View {
        if let currentOwner, let openVideoOwnerRoute {
            Button {
                Haptics.light()
                openVideoOwnerRoute(currentOwner)
            } label: {
                MineLoggedInHeaderView(
                    avatarURLString: sessionStore.user?.face,
                    username: sessionStore.user?.uname ?? "已登录",
                    uidText: "UID \(uidValue)",
                    showsSpaceChevron: !isCompactRail,
                    avatarSide: isCompactRail ? 44 : 56
                ).frame(maxWidth: .infinity, minHeight: MinePresentationPolicy.minimumInteractiveHitHeight, alignment: .leading)
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("\(currentOwner.name)，UID \(uidValue)")
                .accessibilityHint("轻点查看个人空间")
                .accessibilityIdentifier("mine.account.profileSpace")
        } else {
            MineLoggedInHeaderView(
                avatarURLString: sessionStore.user?.face,
                username: sessionStore.user?.uname ?? "已登录",
                uidText: "UID \(uidValue)",
                showsSpaceChevron: false,
                avatarSide: isCompactRail ? 44 : 56
            ).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    private func accountSwitcherMenuButton(
        uidValue: Int, copyableUID: String?, isCompactRail: Bool, isAccessibilityLayout: Bool
    ) -> some View {
        Menu {
            Section("当前账号") {
                if let currentOwner, let openVideoOwnerRoute {
                    Button {
                        openVideoOwnerRoute(currentOwner)
                    } label: {
                        Label("查看个人空间", systemImage: "person.crop.rectangle")
                    }
                }
                if let copyableUID {
                    Button {
                        copyUID(copyableUID)
                    } label: {
                        Label("复制 UID（\(copyableUID)）", systemImage: "doc.on.doc")
                    }
                }
            }
            Section("切换主账号") {
                ForEach(sessionStore.accounts) { account in
                    Button {
                        do {
                            try sessionStore.selectMainAccount(mid: account.mid)
                            inlineErrorMessage = nil
                            Haptics.success()
                        } catch {
                            UINotificationFeedbackGenerator().notificationOccurred(.warning)
                            inlineErrorMessage = error.localizedDescription
                            AccessibilityNotification.Announcement("切换账号失败：\(error.localizedDescription)").post()
                        }
                    } label: {
                        Label(
                            account.displayName,
                            systemImage: account.mid == sessionStore.mainAccountMID
                                ? "checkmark.circle.fill" : "person.circle")
                    }
                }
            }
            Section {
                Button {
                    onOpenRoute(.accountManagement)
                } label: {
                    Label("账号管理", systemImage: "person.2")
                }
                Button(role: .destructive, action: onLogoutAll) {
                    Label(
                        sessionStore.accounts.count > 1 ? "退出所有账号" : "退出登录",
                        systemImage: "rectangle.portrait.and.arrow.right")
                }
            }
        } label: {
            let chipTitle = isCompactRail && copiedUID == nil
                ? (sessionStore.accounts.count > 1 ? "切换" : "账号")
                : MinePresentationPolicy.accountActionChipTitle(
                    accountCount: sessionStore.accounts.count, copiedUID: copiedUID)
            HStack(spacing: 4) {
                if copiedUID != nil {
                    Image(systemName: "checkmark").font(.caption2.weight(.bold))
                }
                Text(chipTitle).font(.caption.weight(.semibold)).monospacedDigit()
                    .lineLimit(isAccessibilityLayout ? 2 : 1)
                    .minimumScaleFactor(isAccessibilityLayout ? 0.85 : 1)
                if copiedUID == nil {
                    Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .foregroundStyle(copiedUID != nil ? Color.green : Color.primary)
            .padding(.horizontal, isCompactRail ? 9 : 11)
            .padding(.vertical, isAccessibilityLayout ? 6 : 0)
            .frame(minHeight: isAccessibilityLayout ? MinePresentationPolicy.minimumInteractiveHitHeight : 34)
            .background(
                (copiedUID != nil ? Color.green.opacity(0.12) : Color(.secondarySystemFill)),
                in: Capsule()
            )
            .padding(.vertical, isAccessibilityLayout ? 0 : 5)
            .contentShape(Rectangle())
        }.buttonStyle(.plain).frame(minHeight: MinePresentationPolicy.minimumInteractiveHitHeight)
            .accessibilityLabel("切换账号或复制 UID")
            .accessibilityIdentifier("mine.account.switcherMenu")
    }
    private func copyUID(_ uid: String) {
        UIPasteboard.general.string = uid
        Haptics.success()
        AccessibilityNotification.Announcement("已复制 UID \(uid)").post()
        resetTask?.cancel()
        if reduceMotion {
            copiedUID = uid
        } else {
            withAnimation(.easeInOut(duration: 0.18)) { copiedUID = uid }
        }
        resetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            if reduceMotion {
                copiedUID = nil
            } else {
                withAnimation(.easeInOut(duration: 0.18)) { copiedUID = nil }
            }
        }
    }
}

struct MineLoggedInHeaderView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let avatarURLString: String?
    let username, uidText: String
    var showsSpaceChevron = false
    var avatarSide: CGFloat = 56
    var body: some View {
        let isAccessibility = dynamicTypeSize.isAccessibilitySize
        HStack(alignment: isAccessibility ? .top : .center, spacing: avatarSide < 50 ? 10 : 12) {
            AvatarRemoteImage(urlString: avatarURLString, pixelSize: 128) {
                Image(systemName: "person.crop.circle.fill").resizable().foregroundStyle(.secondary)
            }.frame(width: avatarSide, height: avatarSide).clipShape(Circle()).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: isAccessibility ? .firstTextBaseline : .center, spacing: 4) {
                    Text(username).font(.headline).foregroundStyle(.primary)
                        .lineLimit(isAccessibility ? nil : 1)
                        .fixedSize(horizontal: false, vertical: true)
                    if showsSpaceChevron {
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary).accessibilityHidden(true)
                    }
                }
                Text(showsSpaceChevron ? "\(uidText) · 个人空间" : uidText)
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    .lineLimit(isAccessibility ? nil : 1)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }.padding(.vertical, 4)
    }
}

struct MineLoginPanelView: View {
    @Environment(\.appThemeTintColor) private var appTintColor
    @Environment(\.appThemeTintFillColor) private var appTintFillColor
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let message: String
    let onQRCodeLogin: () -> Void
    let onSMSLogin: () -> Void
    let onWebLogin: () -> Void
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "person.crop.circle.badge.checkmark").font(.system(size: 38, weight: .semibold))
                .foregroundStyle(appTintColor).accessibilityHidden(true)
            Text(message.isEmpty ? "登录账号以同步推荐、动态与观看记录。" : message).font(.footnote)
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
            VStack(spacing: 9) {
                loginButton(
                    "短信验证码登录", subtitle: "更适合 App 端个性化推荐", badge: "推荐", systemImage: "message.badge",
                    tint: appTintColor, badgeTone: .prominent, action: onSMSLogin)
                loginButton(
                    "扫码登录", subtitle: "稳定快捷，支持多端扫码", badge: nil, systemImage: "qrcode", tint: .blue,
                    badgeTone: .blue, action: onQRCodeLogin)
                loginButton(
                    "网页登录", subtitle: "使用网页端 Cookie 登录", badge: nil, systemImage: "globe", tint: .secondary,
                    badgeTone: .neutral, action: onWebLogin)
            }
        }.frame(maxWidth: .infinity).padding(.vertical, 12)
    }
    private func badgeForeground(for tone: MinePresentationPolicy.LoginBadgeTone) -> Color {
        switch tone {
        case .prominent: .white
        case .blue: .blue
        case .neutral: .secondary
        }
    }
    private func badgeBackground(for tone: MinePresentationPolicy.LoginBadgeTone) -> Color {
        switch tone {
        case .prominent: appTintFillColor
        case .blue: Color.blue.opacity(0.14)
        case .neutral: Color(.tertiarySystemFill)
        }
    }
    private func loginButton(
        _ title: String, subtitle: String, badge: String?, systemImage: String, tint: Color,
        badgeTone: MinePresentationPolicy.LoginBadgeTone, action: @escaping () -> Void
    ) -> some View {
        let isProminent = badgeTone == .prominent
        let radius = MinePresentationPolicy.loginCardCornerRadius
        let isAccessibilitySize = dynamicTypeSize.isAccessibilitySize
        return Button {
            Haptics.light()
            action()
        } label: {
            Group {
                if isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Image(systemName: systemImage).font(.title3.weight(.semibold)).foregroundStyle(tint)
                                .accessibilityHidden(true)
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary).accessibilityHidden(true)
                        }
                        Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        if let badge {
                            Text(badge).font(.caption2.weight(.semibold)).foregroundStyle(badgeForeground(for: badgeTone))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill(badgeBackground(for: badgeTone)))
                                .fixedSize()
                        }
                        Text(subtitle).font(.caption).foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    HStack(spacing: 10) {
                        Image(systemName: systemImage).font(.title3.weight(.semibold)).foregroundStyle(tint)
                            .frame(minWidth: 24).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                                    .lineLimit(1).minimumScaleFactor(0.85)
                                if let badge {
                                    Text(badge).font(.caption2.weight(.semibold))
                                        .foregroundStyle(badgeForeground(for: badgeTone))
                                        .padding(.horizontal, 6).padding(.vertical, 2)
                                        .background(Capsule().fill(badgeBackground(for: badgeTone)))
                                        .fixedSize()
                                }
                            }
                            Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                }
            }.padding(.horizontal, 12).padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: MinePresentationPolicy.minimumInteractiveHitHeight, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: radius, style: .continuous).fill(
                        isProminent ? tint.opacity(0.10) : Color(uiColor: .secondarySystemGroupedBackground))
                ).overlay(
                    RoundedRectangle(cornerRadius: radius, style: .continuous).stroke(
                        isProminent ? tint.opacity(0.42) : Color(uiColor: .separator).opacity(0.30), lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        }.buttonStyle(MineLoginCardButtonStyle())
    }
}

private struct MineAccountLibrarySection: View {
    @ObservedObject var accountMessageViewModel: AccountMessageCenterViewModel
    let isLoggedIn: Bool
    let onOpenRoute: (MineOverlayRoute) -> Void
    var body: some View {
        CiliAccountSections(showsMessages: isLoggedIn) { entry in
            row(route(for: entry), title: entry.title, icon: entry.symbol,
                badge: entry == .accountMessages ? accountMessageViewModel.totalUnreadBadgeText : nil, color: entry.color)
        }
    }
    private func route(for entry: CiliAccountDestination) -> MineOverlayRoute {
        switch entry {
        case .accountMessages: .accountMessages
        case .history: .history
        case .favorites: .favorites
        case .watchLater: .watchLater
        case .offlineCaches: .offlineCaches
        }
    }
    private func row(_ route: MineOverlayRoute, title: String, icon: String, badge: String? = nil, color: Color)
        -> some View
    {
        MineOverlayNavigationButton(route: route) {
            onOpenRoute(route)
        } label: {
            AccountLibraryButtonRow(title: title, systemImage: icon, badgeText: badge, iconBackgroundColor: color)
        }
    }
}

private struct MineSettingsSection: View {
    @Environment(\.mineSplitPaneHorizontalInset) private var mineSplitPaneHorizontalInset
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.restrictsHomeFeedLayoutToAdaptiveGrid) private var restrictsHomeFeedLayoutToAdaptiveGrid
    @ObservedObject var libraryStore: LibraryStore
    let onOpenRoute: (MineOverlayRoute) -> Void
    var body: some View {
        CiliSettingsSections { entry in
            MineOverlayNavigationButton(route: route(for: entry)) {
                onOpenRoute(route(for: entry))
            } label: {
                SettingsNavigationRow(title: entry.title, subtitle: summary(for: entry),
                    systemImage: entry.symbol, iconBackgroundColor: entry.color)
                    .frame(minHeight: (horizontalSizeClass == .regular || mineSplitPaneHorizontalInset != nil) ? 44 : nil, alignment: .leading)
            }
        }
    }
    private func route(for entry: CiliSettingsDestination) -> MineOverlayRoute {
        switch entry {
        case .interfaceSettings: .interfaceSettings
        case .homeAndSearchSettings: .homeAndSearchSettings
        case .detailAndCommentSettings: .detailAndCommentSettings
        case .playbackSettings: .playbackSettings
        case .contentFilterSettings: .contentFilterSettings
        case .privacySettings: .privacySettings
        case .cacheSettings: .cacheSettings
        case .settingsBackup: .settingsBackup
        case .developerDiagnostics: .developerDiagnostics
        }
    }
    private func summary(for entry: CiliSettingsDestination) -> String {
        switch entry {
        case .interfaceSettings: interfaceSettingsSummary
        case .homeAndSearchSettings: homeAndSearchSummary
        case .detailAndCommentSettings: detailAndCommentSummary
        case .playbackSettings: playbackSettingsSummary
        case .contentFilterSettings: contentFilterSummary
        case .privacySettings: privacySummary
        case .cacheSettings: "查看占用并清理可重新获取的内容"
        case .settingsBackup: "导出或导入不含登录凭证的本地偏好配置"
        case .developerDiagnostics: "诊断、实验和高级播放工具"
        }
    }
    private var interfaceSettingsSummary: String {
        let fontText = libraryStore.followsSystemFontSize ? "系统字号" : "字号 \(libraryStore.manualFontSize.title)"
        var parts = [libraryStore.appearanceMode.title, fontText]
        if libraryStore.force120HzScrollingEnabled { parts.append("120Hz") }
        return parts.joined(separator: " · ")
    }
    private var homeAndSearchSummary: String {
        let hotSearch = libraryStore.showsHotSearches ? "热搜开启" : "热搜关闭"
        let effectiveLayout = AdaptiveLayoutPolicy.effectiveHomeFeedLayout(
            libraryStore.homeFeedLayout, restrictsToAdaptiveGrid: restrictsHomeFeedLayoutToAdaptiveGrid)
        return "\(effectiveLayout.title) · 动态 \(libraryStore.dynamicFeedDefaultLayoutMode.title) · \(hotSearch)"
    }
    private var detailAndCommentSummary: String {
        "\(libraryStore.defaultCommentReplySheetViewMode.title) · \(libraryStore.defaultCommentSort.title)"
    }
    private var privacySummary: String {
        var enabled = [String]()
        if libraryStore.incognitoModeEnabled { enabled.append("无痕") }
        if libraryStore.guestModeEnabled { enabled.append("游客") }
        return enabled.isEmpty ? "默认" : enabled.joined(separator: "、")
    }
    private var contentFilterSummary: String {
        var parts = ["动态 \(libraryStore.blockedDynamicKeywords.count) 个关键词"]
        if libraryStore.blocksChargingVideos { parts.append("屏蔽充电视频") }
        if libraryStore.videoRecommendationFilterConfiguration.isRecommendRuleActive { parts.append("推荐过滤开启") }
        return parts.joined(separator: "，")
    }
    private var playbackSettingsSummary: String {
        var parts = [
            libraryStore.videoDetailAutoplayEnabled ? "详情自动播放" : "详情手动播放", libraryStore.videoCodecPreference.title,
        ]
        if libraryStore.forceHardwareDecodeEnabled { parts.append("硬解优先") }
        return parts.joined(separator: " · ")
    }
}

nonisolated enum MineAboutRowKind: String, CaseIterable, Equatable, Sendable {
    case version
    case checkUpdate
    case autoCheckUpdate
    case projectAddress
}

nonisolated enum MineAboutRowIconTone: String, Equatable, Sendable {
    case secondary
    case blue
    case indigo

    var color: Color {
        switch self {
        case .secondary: .secondary
        case .blue: .blue
        case .indigo: .indigo
        }
    }
}

nonisolated struct MineAboutRowIconSpec: Equatable, Sendable {
    let kind: MineAboutRowKind
    let title: String
    let systemImage: String
    let tone: MineAboutRowIconTone

    static let version = Self(
        kind: .version,
        title: "版本",
        systemImage: "info.circle.fill",
        tone: .secondary
    )
    static let checkUpdate = Self(
        kind: .checkUpdate,
        title: "检查更新",
        systemImage: "arrow.down.circle.fill",
        tone: .blue
    )
    static let autoCheckUpdate = Self(
        kind: .autoCheckUpdate,
        title: "启动时自动检查更新",
        systemImage: "arrow.clockwise.circle.fill",
        tone: .indigo
    )
    static let projectAddress = Self(
        kind: .projectAddress,
        title: "项目地址",
        systemImage: "chevron.left.forwardslash.chevron.right",
        tone: .secondary
    )

    static let allRows: [Self] = [.version, .checkUpdate, .autoCheckUpdate, .projectAddress]
}

private struct MineAboutSection: View {
    @EnvironmentObject private var dependencies: AppDependencies
    var body: some View {
        MineAboutSectionContent(updateStore: dependencies.appUpdateStore)
    }
}

private struct MineAboutSectionContent: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.appThemeTintColor) private var appTintColor
    @Environment(\.appThemeSoftBadgeTextColor) private var softBadgeTextColor
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var updateStore: AppUpdateStore
    @State private var copiedProjectAddress = false
    @State private var copyFeedbackResetTask: Task<Void, Never>?
    private static let projectURL = URL(string: "https://github.com/Rone89/cilicili")!
    var body: some View {
        Section {
            versionRow
            if updateStore.upstreamChecksEnabled {
                checkUpdateRow
                Toggle(isOn: $updateStore.autoCheckEnabled) {
                    rowLeading(.autoCheckUpdate)
                }
                .tint(appTintColor)
                .accessibilityIdentifier("mine.about.autoCheckUpdate")
            }
            Button {
                openURL(Self.projectURL)
            } label: {
                HStack(spacing: 6) {
                    rowLeading(.projectAddress)
                    Spacer(minLength: 12)
                    if copiedProjectAddress {
                        Label("已复制", systemImage: "checkmark.circle.fill").font(.subheadline.weight(.semibold))
                            .foregroundStyle(appTintColor).lineLimit(1)
                    } else {
                        Text("Rone89/cilicili").foregroundStyle(.secondary).lineLimit(1)
                        Image(systemName: "arrow.up.right").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button {
                    copyProjectAddress()
                } label: {
                    Label("复制项目地址", systemImage: "doc.on.doc")
                }
            }
            .accessibilityElement(children: .combine)
                .accessibilityLabel(MineAboutRowIconSpec.projectAddress.title)
                .accessibilityValue(copiedProjectAddress ? "已复制" : "Rone89/cilicili")
                .accessibilityAddTraits(.isButton).accessibilityHint("轻点打开项目地址，长按复制")
                .accessibilityAction(named: "复制项目地址") { copyProjectAddress() }
                .onDisappear { copyFeedbackResetTask?.cancel() }
        } header: {
            Text("关于")
        } footer: {
            if let footerText = aboutFooterText {
                Text(footerText)
            }
        }
    }
    private func rowLeading(_ spec: MineAboutRowIconSpec) -> some View {
        HStack(spacing: SettingsRowIconBadge.titleSpacing) {
            SettingsRowIconBadge(systemImage: spec.systemImage, color: spec.tone.color)
            Text(spec.title)
                .appTypography(.settingsRow, fallback: .body)
                .foregroundStyle(.primary)
        }
    }
    @ViewBuilder private var versionRow: some View {
        if let update = updateStore.availableUpdate {
            Button {
                updateStore.presentAvailableUpdate()
            } label: {
                HStack(spacing: 8) {
                    rowLeading(.version)
                    Spacer(minLength: 8)
                    Text(versionText).foregroundStyle(.secondary).monospacedDigit()
                    HStack(spacing: 4) {
                        Circle().fill(softBadgeTextColor).frame(width: 6, height: 6)
                        Text("v\(update.version)").font(.caption.weight(.semibold)).monospacedDigit()
                    }
                    .foregroundStyle(softBadgeTextColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(appTintColor.opacity(0.12), in: Capsule())
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("mine.about.versionWithUpdate")
            .accessibilityLabel("版本 \(versionText)，发现新版本 v\(update.version)")
            .accessibilityHint("轻点查看新版本更新说明")
        } else {
            HStack(spacing: 8) {
                rowLeading(.version)
                Spacer(minLength: 12)
                Text(versionText).foregroundStyle(.secondary).monospacedDigit()
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(MineAboutRowIconSpec.version.title)
            .accessibilityValue(versionText)
        }
    }
    private var checkUpdateRow: some View {
        Button {
            Haptics.light()
            Task { await updateStore.checkForUpdatesManually() }
        } label: {
            HStack(spacing: 10) {
                rowLeading(.checkUpdate)
                Spacer(minLength: 12)
                if updateStore.isChecking {
                    ProgressView().controlSize(.small)
                    Text("正在检查…").font(.subheadline).foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 4) {
                        if case .failed = updateStore.state {
                            Image(systemName: "exclamationmark.triangle.fill").font(.caption.weight(.semibold))
                                .foregroundStyle(.orange).accessibilityHidden(true)
                        }
                        Text(checkStatusText)
                            .font(.subheadline)
                            .foregroundStyle(checkStatusColor)
                            .lineLimit(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(updateStore.isChecking)
        .accessibilityIdentifier("mine.about.checkUpdate")
        .onChange(of: updateStore.state) { _, state in
            switch state {
            case .upToDate:
                AccessibilityNotification.Announcement("当前已是最新版本").post()
            case .updateAvailable(let release):
                AccessibilityNotification.Announcement("发现新版本 v\(release.version)").post()
            case .failed:
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
                AccessibilityNotification.Announcement("检查更新失败").post()
            case .idle, .checking:
                break
            }
        }
    }
    private var checkStatusText: String {
        switch updateStore.state {
        case .idle:
            if let update = updateStore.availableUpdate {
                return "发现 v\(update.version)"
            }
            return ""
        case .checking:
            return "正在检查…"
        case .upToDate:
            return "已是最新"
        case .updateAvailable(let release):
            return "发现 v\(release.version)"
        case .failed:
            return "检查失败"
        }
    }
    private var checkStatusColor: Color {
        switch updateStore.state {
        case .updateAvailable:
            return appTintColor
        case .idle:
            return updateStore.hasAvailableUpdate ? appTintColor : .secondary
        case .failed:
            return .red
        case .checking, .upToDate:
            return .secondary
        }
    }
    private var aboutFooterText: String? {
        if case .failed(let message) = updateStore.state {
            return message
        }
        if let ignoredTag = updateStore.ignoredTag,
           let update = updateStore.availableUpdate,
           update.tagName == ignoredTag
        {
            return "已忽略 \(ignoredTag) 的自动弹窗提醒，点击「检查更新」或版本号仍可查看。"
        }
        return nil
    }
    private var versionText: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "-"
        if let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String, !build.isEmpty {
            return "\(version) (\(build))"
        }
        return version
    }
    private func copyProjectAddress() {
        UIPasteboard.general.string = Self.projectURL.absoluteString
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        AccessibilityNotification.Announcement("已复制项目地址").post()
        copyFeedbackResetTask?.cancel()
        if reduceMotion {
            copiedProjectAddress = true
        } else {
            withAnimation(.easeInOut(duration: 0.18)) { copiedProjectAddress = true }
        }
        copyFeedbackResetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            if reduceMotion {
                copiedProjectAddress = false
            } else {
                withAnimation(.easeInOut(duration: 0.18)) { copiedProjectAddress = false }
            }
        }
    }
}

enum MineSearchSection: CaseIterable, Identifiable {
    case account, settings, diagnostics
    var id: Self { self }
    var title: String {
        switch self {
        case .account: "账号"
        case .settings: "设置"
        case .diagnostics: "诊断与实验"
        }
    }
}

struct MineSearchItem: Identifiable, Hashable {
    let id, title, subtitle, systemImage: String
    let section: MineSearchSection
    let route: MineOverlayRoute
    let keywords: [String]
    var searchableText: String { ([title, subtitle] + keywords).joined(separator: " ") }
}

enum MineSearchCatalog {
    static let items: [MineSearchItem] = [
        MineSearchItem(
            id: "account-management", title: "账号管理", subtitle: "切换账号、添加账号和分配账号用途", systemImage: "person.2",
            section: .account, route: .accountManagement,
            keywords: [
                "多账号", "主账号", "切换账号", "添加账号", "账号用途", "视频播放", "动态浏览", "视频取流", "动态取流", "互动账号",
            ]),
        MineSearchItem(
            id: "account-messages", title: "账号消息", subtitle: "查看回复、点赞和系统通知", systemImage: "bell.badge",
            section: .account, route: .accountMessages, keywords: ["通知", "消息", "私信"]),
        MineSearchItem(
            id: "history", title: "观看记录", subtitle: "查看已观看的视频", systemImage: "clock.arrow.circlepath",
            section: .account, route: .history, keywords: ["历史", "播放记录"]),
        MineSearchItem(
            id: "favorites", title: "账号收藏", subtitle: "查看收藏夹和已收藏内容", systemImage: "star", section: .account,
            route: .favorites, keywords: ["收藏夹", "收藏"]),
        MineSearchItem(
            id: "watch-later", title: "稍后再看", subtitle: "查看暂存的视频", systemImage: "clock.badge.checkmark",
            section: .account, route: .watchLater, keywords: ["稍后", "待看"]),
        MineSearchItem(
            id: "offline-caches", title: "离线缓存", subtitle: "管理已缓存的视频与离线播放", systemImage: "arrow.down.circle.fill",
            section: .account, route: .offlineCaches, keywords: ["离线", "下载", "缓存视频"]),
        MineSearchItem(
            id: "interface-settings", title: "外观与显示", subtitle: "外观、字号、主题色和导航显示", systemImage: "paintpalette",
            section: .settings, route: .interfaceSettings,
            keywords: [
                "外观", "深色模式", "浅色模式", "应用图标", "主色调", "主题色", "使用系统字号", "固定 App 字号", "固定字号", "图片质量", "图片清晰度",
                "显示底部 Tab 文字", "底部 Tab 文字", "TabBar 文字", "仅显示图标", "底部栏文字",
                "底部边缘模糊", "底部渐进模糊", "底部雾化", "液态玻璃透明度", "Soft",
                "滚动时最小化 TabBar", "底部栏 Liquid Glass 材质", "液态玻璃", "强制 120Hz 滚动", "高刷新率",
                "TabBar 与工具栏方向", "外屏 TabBar 与工具栏方向", "内屏 TabBar 与工具栏方向",
                "隐藏视频页工具栏发弹幕按钮", "右侧竖栏发弹幕", "视频控件发送弹幕",
                "折叠屏", "iPhone Duo", "横向底栏", "右侧竖栏",
            ]),
        MineSearchItem(
            id: "home-search-settings", title: "首页、动态与搜索", subtitle: "首页自定义、布局、推荐来源、动态样式和搜索选项", systemImage: "newspaper",
            section: .settings, route: .homeAndSearchSettings,
            keywords: [
                "首页自定义", "首页页面选项", "首页顶部选项", "默认打开页面", "默认首页", "每日必看", "每日推荐", "推荐风格", "破圈探索", "视频流", "刷视频",
                "首页布局", "首页推荐内容来源", "推荐来源", "视频流推荐来源", "视频流来源", "Story流", "Story推荐流", "普通推荐", "首页视频播放模式", "竖屏播放", "竖屏模式", "视频封面比例", "封面比例", "16:9", "16:10", "4:3", "显示视频封面时长", "封面时长", "封面显示播放量", "封面播放量", "封面统计", "原生下拉刷新", "下拉刷新距离",
                "动态页默认样式", "动态默认样式", "打开时默认样式", "信息流布局", "经典列表", "动态页顶部选项", "动态顶部分段", "动态选项显示", "动态大标题", "瀑布流", "等高网格",
                "显示热门搜索", "热门搜索", "热搜", "搜索",
            ]),
        MineSearchItem(
            id: "detail-comment-settings", title: "详情与评论", subtitle: "视频简介展开、滑动切换和评论区设置",
            systemImage: "bubble.left.and.bubble.right", section: .settings, route: .detailAndCommentSettings,
            keywords: [
                "操作按钮样式", "详情页操作按钮样式", "普通按钮", "显示互动数量", "互动数量", "显示操作按钮数量", "操作按钮数量",
                "默认展开视频页简介", "始终展开视频页简介", "展开视频页简介", "展开视频简介", "视频页简介", "视频简介",
                "视频页简介不折叠", "不折叠", "左右滑切换简介和评论", "左右滑切换", "滑动切换评论", "全局右滑返回", "简介和评论",
                "竖屏视频默认 16:9 窗口", "竖屏视频默认16:9", "竖屏视频", "竖屏直播默认 16:9 窗口", "竖屏直播默认16:9", "竖屏直播", "直播16:9", "下拉放大视频", "下拉放大直播", "顶部16:9",
                "长按评论显示操作", "评论默认排序", "楼中楼默认排序", "评论正文折叠行数", "评论折叠行数", "评论默认展示回复数", "默认展示前几条回复", "默认展示回复数", "少量回复直接展示",
                "评论回复直接展示", "回复直接展开", "评论弹窗默认查看方式", "评论默认查看方式", "树状视图", "线性视图", "树状评论",
            ]),
        MineSearchItem(
            id: "playback-settings", title: "播放设置", subtitle: "视频画质、解码、自动播放和播放工具", systemImage: "play.rectangle",
            section: .settings, route: .playbackSettings,
            keywords: [
                "播放偏好", "进入详情自动播放", "播放顺序", "播完暂停", "顺序播放", "单个循环", "列表循环", "自动连播", "竖屏转横屏自动全屏", "横屏自动全屏", "自动全屏", "画中画播放",
                "观看记录同步门槛", "默认画质", "视频默认画质", "视频默认画质（Wi-Fi）", "视频默认画质（蜂窝网络）", "Wi-Fi视频画质", "蜂窝视频画质", "蜂窝网络画质", "直播默认画质", "直播画质", "直播默认画质（Wi-Fi）", "直播默认画质（蜂窝网络）", "Wi-Fi直播画质", "蜂窝直播画质", "视频编码", "硬解优先", "视频三分手势", "双指缩放全屏", "双指放大", "双指缩小", "缩放全屏", "默认倍速",
                "空降助手", "视频窗口底部进度条", "听视频列表排序", "播放", "画质", "解码", "自动播放", "画中画", "弹幕",
            ]),
        MineSearchItem(
            id: "cache-settings", title: "缓存管理", subtitle: "查看缓存占用并清理可重新获取的内容", systemImage: "internaldrive",
            section: .settings, route: .cacheSettings, keywords: ["缓存空间与清理", "缓存", "清理", "磁盘", "空间"]),
        MineSearchItem(
            id: "settings-backup", title: "设置备份与恢复", subtitle: "导出或导入不含登录凭证的本地偏好配置",
            systemImage: "arrow.up.arrow.down.circle", section: .settings, route: .settingsBackup,
            keywords: ["备份", "恢复", "导出", "导入", "JSON", "配置", "迁移", "重签", "自签"]),
        MineSearchItem(
            id: "content-filter-settings", title: "内容过滤", subtitle: "过滤动态、推荐视频和评论内容",
            systemImage: "line.3.horizontal.decrease.circle", section: .settings, route: .contentFilterSettings,
            keywords: [
                "内容屏蔽", "屏蔽广告动态", "屏蔽带货动态", "屏蔽带货评论", "屏蔽纯@评论", "屏蔽过多@评论", "自定义评论关键词", "评论正则", "评论过滤", "屏蔽充电视频", "充电视频",
                "自定义动态关键词", "推荐过滤", "最短时长", "最低播放量", "最低点赞率", "标题关键词", "应用到相关推荐", "过滤", "屏蔽", "关键词", "广告",
            ]),
        MineSearchItem(
            id: "privacy-settings", title: "隐私设置", subtitle: "无痕模式和游客推荐模式", systemImage: "hand.raised",
            section: .settings, route: .privacySettings, keywords: ["无痕模式", "游客推荐模式", "隐私", "无痕", "游客"]),
        MineSearchItem(
            id: "developer-diagnostics", title: "开发者诊断", subtitle: "诊断、实验和高级播放工具",
            systemImage: "wrench.and.screwdriver", section: .diagnostics, route: .developerDiagnostics,
            keywords: [
                "开发者与诊断", "图片加载诊断", "播放性能诊断", "网络诊断", "页面导航耗时", "资源加载诊断", "首页推荐诊断", "点击区域", "性能日志", "资源命中统计", "缓存上限", "实验开关",
                "原生播放器控件", "speeds", "showsPlaybackControls", "allowsPictureInPicturePlayback",
            ]),
    ]
    static func search(_ query: String) -> [MineSearchItem] {
        let compactQuery = compact(query)
        guard !compactQuery.isEmpty else { return [] }
        let queryTerms = fold(query).components(separatedBy: searchSeparators).map(compact).filter { !$0.isEmpty }
        return items.filter { item in
            let text = compact(item.searchableText)
            return text.contains(compactQuery) || queryTerms.allSatisfy(text.contains)
        }
    }
    private static func fold(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .lowercased()
    }
    private static func compact(_ value: String) -> String {
        fold(value).components(separatedBy: searchSeparators).joined()
    }
    private static let searchSeparators = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters).union(
        .symbols)
}

private struct MineSearchResultsSection: View {
    let query: String
    let onOpenRoute: (MineOverlayRoute) -> Void
    var body: some View {
        let results = MineSearchCatalog.search(query)
        if results.isEmpty {
            Section {
                ContentUnavailableView(
                    "没有找到相关功能", systemImage: "magnifyingglass", description: Text("试试搜索“播放”“缓存”或“账号管理”。"))
            }
        } else {
            ForEach(MineSearchSection.allCases) { section in
                let sectionResults = results.filter { $0.section == section }
                if !sectionResults.isEmpty {
                    Section(section.title) {
                        ForEach(sectionResults) { item in
                            MineOverlayNavigationButton(route: item.route) {
                                onOpenRoute(item.route)
                            } label: {
                                SettingsNavigationRow(
                                    title: item.title, subtitle: item.subtitle, systemImage: item.systemImage)
                            }.accessibilityIdentifier("mine.search.\(item.id)")
                        }
                    }
                }
            }
        }
    }
}
