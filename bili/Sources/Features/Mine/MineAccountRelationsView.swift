import Combine
import Foundation
import SwiftUI
import UIKit

@MainActor final class MineAccountRelationsViewModel: ObservableObject {
    let kind: MineAccountRelationKind
    @Published private(set) var items: [MineAccountRelationUser] = []
    @Published private(set) var totalCount: Int?
    @Published private(set) var state: LoadingState = .idle
    @Published private(set) var loadMoreState: LoadingState = .idle
    @Published private(set) var hasMore = false
    @Published private(set) var mutatingMIDs: Set<Int> = []
    @Published var actionErrorMessage: String?

    private let api: BiliAPIClient
    private let sessionStore: SessionStore
    private weak var mineViewModel: MineViewModel?
    private let pageSize = 20
    private var currentPage = 0
    private var loadedMID: Int?
    private var loadedCredentialVersion: Int?

    init(
        kind: MineAccountRelationKind,
        api: BiliAPIClient,
        sessionStore: SessionStore,
        mineViewModel: MineViewModel? = nil
    ) {
        self.kind = kind
        self.api = api
        self.sessionStore = sessionStore
        self.mineViewModel = mineViewModel
        if let mineViewModel {
            totalCount = kind == .followers ? mineViewModel.followerCount : mineViewModel.followingCount
        }
    }

    func refresh(force: Bool = false) async {
        guard sessionStore.isLoggedIn else {
            resetState()
            return
        }
        let snapshot = api.requestSnapshot(purpose: .main)
        let targetMID = snapshot.currentUserMID ?? sessionStore.user?.mid ?? 0
        guard targetMID > 0 else {
            state = .failed("未获取到当前账号 UID")
            return
        }
        let accountChanged =
            loadedMID != targetMID || loadedCredentialVersion != snapshot.playbackCredentialVersion
        if !force, !accountChanged, state == .loaded, !items.isEmpty {
            return
        }
        guard !state.isLoading else { return }
        if accountChanged {
            items = []
            currentPage = 0
            hasMore = false
            totalCount = nil
        }
        state = .loading
        loadMoreState = .idle
        actionErrorMessage = nil
        do {
            let page = try await api.fetchMineAccountRelations(
                kind: kind, mid: targetMID, page: 1, pageSize: pageSize)
            guard sessionStore.isLoggedIn else {
                resetState()
                return
            }
            let latest = api.requestSnapshot(purpose: .main)
            guard latest.playbackCredentialVersion == snapshot.playbackCredentialVersion,
                latest.currentUserMID == snapshot.currentUserMID
            else { return }
            let merged = MineAccountStatPolicy.appendingUnique(page.list, to: [])
            items = merged
            totalCount = page.total ?? totalCount
            currentPage = 1
            loadedMID = targetMID
            loadedCredentialVersion = snapshot.playbackCredentialVersion
            hasMore = page.hasMore(loadedCount: merged.count, page: 1, pageSize: pageSize)
            state = .loaded
            if let total = page.total {
                mineViewModel?.updateRelationCount(kind: kind, count: total, expectedMID: targetMID)
            }
        } catch {
            guard sessionStore.isLoggedIn else {
                resetState()
                return
            }
            let latest = api.requestSnapshot(purpose: .main)
            guard latest.playbackCredentialVersion == snapshot.playbackCredentialVersion,
                latest.currentUserMID == snapshot.currentUserMID
            else { return }
            if items.isEmpty {
                state = .failed(error.localizedDescription)
            } else {
                state = .loaded
                actionErrorMessage = error.localizedDescription
            }
        }
    }

    func loadMoreIfNeeded(current item: MineAccountRelationUser?) async {
        guard let item, items.last?.mid == item.mid else { return }
        await loadMore()
    }

    func loadMore() async {
        guard sessionStore.isLoggedIn, hasMore, !state.isLoading, !loadMoreState.isLoading else { return }
        let snapshot = api.requestSnapshot(purpose: .main)
        let targetMID = snapshot.currentUserMID ?? sessionStore.user?.mid ?? 0
        guard targetMID > 0 else { return }
        let nextPage = max(currentPage, 0) + 1
        loadMoreState = .loading
        do {
            let page = try await api.fetchMineAccountRelations(
                kind: kind, mid: targetMID, page: nextPage, pageSize: pageSize)
            guard sessionStore.isLoggedIn else {
                resetState()
                return
            }
            let latest = api.requestSnapshot(purpose: .main)
            guard latest.playbackCredentialVersion == snapshot.playbackCredentialVersion,
                latest.currentUserMID == snapshot.currentUserMID
            else { return }
            let previousCount = items.count
            let merged = MineAccountStatPolicy.appendingUnique(page.list, to: items)
            items = merged
            totalCount = page.total ?? totalCount
            currentPage = nextPage
            hasMore =
                page.hasMore(loadedCount: merged.count, page: nextPage, pageSize: pageSize)
                && merged.count > previousCount
            loadMoreState = .idle
            if let total = page.total {
                mineViewModel?.updateRelationCount(kind: kind, count: total, expectedMID: targetMID)
            }
        } catch {
            let latest = api.requestSnapshot(purpose: .main)
            guard latest.playbackCredentialVersion == snapshot.playbackCredentialVersion,
                latest.currentUserMID == snapshot.currentUserMID
            else { return }
            loadMoreState = .failed(error.localizedDescription)
        }
    }

    func isCurrentlyFollowing(_ user: MineAccountRelationUser) -> Bool {
        if let _ = user.attribute {
            return user.isFollowing
        }
        return kind == .followings
    }

    func followButtonTitle(for user: MineAccountRelationUser) -> String {
        if isCurrentlyFollowing(user) {
            return user.isMutualFollow ? "互相关注" : "已关注"
        }
        return kind == .followers ? "回关" : "关注"
    }

    func toggleFollow(for user: MineAccountRelationUser) async {
        guard sessionStore.isLoggedIn, user.mid > 0, !mutatingMIDs.contains(user.mid) else { return }
        let snapshot = api.requestSnapshot(purpose: .main)
        let expectedMID = snapshot.currentUserMID ?? sessionStore.user?.mid
        let currentlyFollowing = isCurrentlyFollowing(user)
        let targetFollowing = !currentlyFollowing
        mutatingMIDs.insert(user.mid)
        actionErrorMessage = nil
        defer { mutatingMIDs.remove(user.mid) }
        do {
            try await api.setUploaderFollowing(
                mid: user.mid, following: targetFollowing, expectedAccountMID: expectedMID)
            let latest = api.requestSnapshot(purpose: .main)
            guard latest.playbackCredentialVersion == snapshot.playbackCredentialVersion,
                latest.currentUserMID == snapshot.currentUserMID
            else { return }
            if let index = items.firstIndex(where: { $0.mid == user.mid }) {
                let updatedAttribute = MineAccountStatPolicy.updatedAttribute(
                    items[index].attribute,
                    isFollowing: targetFollowing,
                    isKnownFollower: kind == .followers)
                let current = items[index]
                items[index] = MineAccountRelationUser(
                    mid: current.mid,
                    uname: current.uname,
                    face: current.face,
                    sign: current.sign,
                    attribute: updatedAttribute,
                    mtime: current.mtime)
            }
            let delta = targetFollowing ? 1 : -1
            if kind == .followings, let currentTotal = totalCount {
                totalCount = max(0, currentTotal + delta)
            }
            mineViewModel?.adjustFollowingCount(by: delta, expectedMID: expectedMID)
            Haptics.success()
        } catch {
            actionErrorMessage = error.localizedDescription
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        }
    }

    private func resetState() {
        items = []
        totalCount = nil
        state = .idle
        loadMoreState = .idle
        hasMore = false
        currentPage = 0
        loadedMID = nil
        loadedCredentialVersion = nil
        mutatingMIDs = []
        actionErrorMessage = nil
    }
}

struct MineAccountRelationsView: View {
    @Environment(\.openVideoOwnerRouteAction) private var openVideoOwnerRoute
    @Environment(\.appThemeTintColor) private var appTintColor
    @Environment(\.appThemeSoftBadgeTextColor) private var badgeTextColor
    @ObservedObject var sessionStore: SessionStore
    @StateObject private var viewModel: MineAccountRelationsViewModel
    @State private var searchText = ""

    init(
        kind: MineAccountRelationKind,
        api: BiliAPIClient,
        sessionStore: SessionStore,
        mineViewModel: MineViewModel? = nil
    ) {
        self.sessionStore = sessionStore
        _viewModel = StateObject(
            wrappedValue: MineAccountRelationsViewModel(
                kind: kind, api: api, sessionStore: sessionStore, mineViewModel: mineViewModel))
    }

    private var visibleItems: [MineAccountRelationUser] {
        MineAccountStatPolicy.filtered(viewModel.items, query: searchText)
    }

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var refreshTaskID: String {
        "\(viewModel.kind.rawValue)|\(sessionStore.mainAccountMID ?? 0)|\(sessionStore.playbackCredentialVersion)"
    }

    var body: some View {
        List {
            content
        }
        .listStyle(.insetGrouped)
        .tint(appTintColor)
        .oledPureBlackBackground(fallback: Color(.systemGroupedBackground))
        .standardPageHorizontalContentMargins(maxContentWidth: AdaptiveLayoutPolicy.readableListMaxWidth)
        .nativeTopScrollEdgeEffect()
        .visibleInlineNavigationTitle(viewModel.kind.title)
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .automatic),
            prompt: viewModel.kind == .followers ? "筛选已加载的粉丝" : "筛选已加载的关注"
        )
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Haptics.light()
                    Task { await viewModel.refresh(force: true) }
                } label: {
                    if viewModel.state.isLoading {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("刷新", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                    }
                }
                .tint(.primary)
                .foregroundStyle(.primary)
                .accessibilityLabel("刷新")
                .disabled(!sessionStore.isLoggedIn || viewModel.state.isLoading)
            }
        }
        .task(id: refreshTaskID) {
            await viewModel.refresh(force: false)
        }
        .refreshable {
            await viewModel.refresh(force: true)
        }
        .lowThresholdPullToRefresh(isEnabled: sessionStore.isLoggedIn) {
            await viewModel.refresh(force: true)
        }
        .alert(
            "操作失败",
            isPresented: Binding(
                get: { viewModel.actionErrorMessage != nil },
                set: { if !$0 { viewModel.actionErrorMessage = nil } }
            )
        ) {
            Button("好", role: .cancel) { viewModel.actionErrorMessage = nil }
        } message: {
            Text(viewModel.actionErrorMessage ?? "")
        }
    }

    @ViewBuilder private var content: some View {
        if !sessionStore.isLoggedIn {
            EmptyStateView(
                title: "未登录",
                systemImage: viewModel.kind.emptySystemImage,
                message: "登录账号后即可查看\(viewModel.kind.title)。"
            )
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
            .listRowBackground(Color.clear)
        } else if viewModel.items.isEmpty && viewModel.state.isLoading {
            InitialContentLoadingView(title: "正在加载\(viewModel.kind.title)", topPadding: 32)
                .listRowBackground(Color.clear)
        } else if viewModel.items.isEmpty, case .failed(let message) = viewModel.state {
            VStack(spacing: 12) {
                EmptyStateView(
                    title: "加载失败",
                    systemImage: "exclamationmark.triangle",
                    message: message
                )
                Button("重试") {
                    Task { await viewModel.refresh(force: true) }
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
            .listRowBackground(Color.clear)
        } else if viewModel.items.isEmpty {
            EmptyStateView(
                title: viewModel.kind.emptyTitle,
                systemImage: viewModel.kind.emptySystemImage,
                message: viewModel.kind.emptyMessage
            )
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
            .listRowBackground(Color.clear)
        } else {
            Section {
                if visibleItems.isEmpty {
                    EmptyStateView(
                        title: "未找到匹配的用户",
                        systemImage: "magnifyingglass",
                        message: "仅筛选已加载的列表内容。"
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                } else {
                    ForEach(visibleItems) { user in
                        MineAccountRelationRow(
                            user: user,
                            isFollowing: viewModel.isCurrentlyFollowing(user),
                            followTitle: viewModel.followButtonTitle(for: user),
                            isMutating: viewModel.mutatingMIDs.contains(user.mid),
                            canOpenProfile: openVideoOwnerRoute != nil,
                            tintColor: appTintColor,
                            badgeTextColor: badgeTextColor,
                            onOpenProfile: {
                                guard let openVideoOwnerRoute else { return }
                                Haptics.light()
                                openVideoOwnerRoute(user.owner)
                            },
                            onToggleFollow: {
                                Task { await viewModel.toggleFollow(for: user) }
                            }
                        )
                        .task {
                            if !isSearching {
                                await viewModel.loadMoreIfNeeded(current: user)
                            }
                        }
                    }
                }
            } header: {
                if let total = viewModel.totalCount {
                    Text("共 \(MineAccountStatPolicy.formattedCount(total)) 人")
                        .monospacedDigit()
                }
            }

            if !isSearching {
                paginationFooter
            }
        }
    }

    @ViewBuilder private var paginationFooter: some View {
        if viewModel.loadMoreState.isLoading {
            Section {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在加载更多...")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .listRowBackground(Color.clear)
        } else if case .failed(let message) = viewModel.loadMoreState {
            Section {
                VStack(spacing: 8) {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("重试加载更多") {
                        Task { await viewModel.loadMore() }
                    }
                    .font(.footnote.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .listRowBackground(Color.clear)
        } else if viewModel.hasMore {
            Section {
                Button("加载更多") {
                    Task { await viewModel.loadMore() }
                }
                .font(.footnote.weight(.medium))
                .frame(maxWidth: .infinity)
            }
            .listRowBackground(Color.clear)
        }
    }
}

private struct MineAccountRelationRow: View {
    let user: MineAccountRelationUser
    let isFollowing: Bool
    let followTitle: String
    let isMutating: Bool
    let canOpenProfile: Bool
    let tintColor: Color
    let badgeTextColor: Color
    let onOpenProfile: () -> Void
    let onToggleFollow: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onOpenProfile) {
                HStack(spacing: 12) {
                    AvatarRemoteImage(urlString: user.normalizedFace, pixelSize: 96) {
                        Image(systemName: "person.crop.circle.fill")
                            .resizable()
                            .foregroundStyle(.secondary)
                    }
                    .frame(width: 44, height: 44)
                    .clipShape(Circle())
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(user.displayName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if !user.sign.isEmpty {
                            Text(user.sign)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        } else {
                            Text("UID \(user.mid)")
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canOpenProfile)
            .accessibilityElement(children: .combine)
            .accessibilityHint(canOpenProfile ? "轻点查看 UP 主空间" : "")

            followButton
        }
        .padding(.vertical, 2)
    }

    private var followButton: some View {
        let fill = isFollowing ? Color(.tertiarySystemFill) : tintColor.opacity(0.12)
        let stroke = isFollowing ? Color.secondary.opacity(0.16) : tintColor.opacity(0.24)
        return Button(action: onToggleFollow) {
            Group {
                if isMutating {
                    ProgressView().controlSize(.mini)
                } else {
                    Text(followTitle)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, isFollowing ? 10 : 12)
            .frame(minWidth: 60, minHeight: 30)
            .foregroundStyle(isFollowing ? Color.secondary : badgeTextColor)
            .background { Capsule(style: .continuous).fill(fill) }
            .overlay { Capsule(style: .continuous).stroke(stroke, lineWidth: 0.7) }
            .contentShape(Capsule())
        }
        .buttonStyle(.borderless)
        .disabled(isMutating)
        .accessibilityLabel("\(followTitle) \(user.displayName)")
        .accessibilityIdentifier("mine.relations.follow.\(user.mid)")
    }
}
