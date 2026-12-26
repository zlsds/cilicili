import SwiftUI

struct MacCommentHeader: View {
    @Binding var sort: CommentSort
    let isRefreshing: Bool
    let canRefresh: Bool
    let refresh: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text("评论").font(MacDetailType.font(.sectionTitle, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            Picker("排序", selection: $sort) {
                ForEach(CommentSort.allCases) { sort in
                    Label(sort.title, systemImage: sort.symbolName).tag(sort)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.small)
            .disabled(!canRefresh)
            .accessibilityIdentifier("ui.mac.player.comments.sort")
            MacRefreshButton(title: "刷新评论", isRefreshing: isRefreshing || !canRefresh, action: refresh)
                .accessibilityIdentifier("ui.mac.player.comments.refresh")
        }
        .accessibilityIdentifier("ui.mac.player.comments.header")
    }
}

@MainActor private final class MacCommentLikes: ObservableObject {
    private struct Confirmation {
        let liked: Bool
        let count: Int?
    }

    @Published private var overrides: [Int: Confirmation] = [:]
    @Published private(set) var pending: Set<Int> = []
    @Published private(set) var issue: String?
    private var tasks: [Int: Task<Void, Never>] = [:]

    func toggle(_ row: MacCommentPreview, context: MacDetailInteractionContext?, catalog: DesktopCatalog) {
        guard let context, context.mutationIssue == nil, !pending.contains(row.id),
              context.auth == catalog.snapshot(.interaction) else { return }
        var current = display(row)
        let target = !current.isLiked
        pending.insert(row.id)
        issue = nil
        tasks[row.id] = Task { @MainActor [weak self] in
            defer {
                self?.pending.remove(row.id)
                self?.tasks[row.id] = nil
            }
            do {
                try await catalog.setCommentLike(aid: context.aid, rpid: row.id, liked: target, expectedAuth: context.auth)
                try Task.checkCancellation()
                guard context.auth == catalog.snapshot(.interaction) else { return }
                current.confirmLike(target)
                self?.overrides[row.id] = Confirmation(liked: target, count: current.like)
            } catch {
                guard !Task.isCancelled, context.auth == catalog.snapshot(.interaction) else { return }
                self?.issue = MacDetailInteractionContext.message(for: error)
            }
        }
    }

    func display(_ row: MacCommentPreview) -> MacCommentPreview {
        guard let confirmed = overrides[row.id] else { return row }
        var displayed = row
        displayed.likeState = confirmed.liked ? 1 : 0
        displayed.like = confirmed.count ?? row.like
        return displayed
    }

    func clearConfirmedActions() {
        overrides = [:]
        issue = nil
    }

    deinit { tasks.values.forEach { $0.cancel() } }
}

struct MacVideoComments: View {
    @ObservedObject var state: WindowState
    let context: MacDetailInteractionContext?

    @StateObject private var likes = MacCommentLikes()
    @State private var presentation: Presentation?

    private enum Presentation: Identifiable {
        case composer(MacCommentPreview?)
        case thread(MacCommentPreview)

        var id: Int {
            switch self {
            case .composer(let row): -(row?.id ?? 0)
            case .thread(let row): row.id
            }
        }
    }

    private var canWrite: Bool {
        context != nil && context?.mutationIssue == nil && !state.commentInputDisabled && !state.commentsClosed
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            MacCommentHeader(sort: $state.selectedCommentSort, isRefreshing: state.commentsLoading || !likes.pending.isEmpty,
                canRefresh: context != nil && likes.pending.isEmpty, refresh: refresh)
                .onChange(of: state.selectedCommentSort) { _, _ in
                    likes.clearConfirmedActions()
                    state.loadComments(force: true)
                }

            if state.current == nil {
                ContentUnavailableView("本地视频", systemImage: "bubble.left.and.bubble.right")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if state.commentsLoading && state.comments.isEmpty {
                            ProgressView("正在加载评论")
                                .frame(maxWidth: .infinity).padding(.vertical, 20)
                        } else if let issue = state.commentsIssue, state.comments.isEmpty {
                            Text(issue).font(MacDetailType.font(.body)).foregroundStyle(.secondary)
                            if !state.commentsClosed {
                                Button("重试", action: refresh).modifier(DesktopGlassControls())
                            }
                        } else if state.comments.isEmpty {
                            Text("暂无评论").font(MacDetailType.font(.body)).foregroundStyle(.secondary)
                        }

                        ForEach(state.comments) { row in
                            MacCommentRow(row: likes.display(row),
                                likeEnabled: context != nil && context?.mutationIssue == nil &&
                                    !state.commentsLoading && !likes.pending.contains(row.id),
                                likeHelp: context?.mutationIssue,
                                onLike: { likes.toggle(row, context: context, catalog: state.catalog) },
                                onReplies: { presentation = .thread(row) },
                                onReply: canWrite ? { presentation = .composer(row) } : nil)
                        }

                        if let issue = state.commentsIssue, !state.comments.isEmpty {
                            Text(issue).font(MacDetailType.font(.metadata)).foregroundStyle(.secondary)
                        }
                        if state.canLoadMoreComments {
                            Button(state.commentsIssue == nil ? "加载更多" : "重试") { state.loadMoreComments() }
                                .modifier(DesktopGlassControls()).disabled(state.commentsLoading)
                                .frame(maxWidth: .infinity)
                        } else if state.commentsIssue != nil, !state.comments.isEmpty {
                            Button("重试", action: refresh).modifier(DesktopGlassControls())
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 8)
                }
                if let issue = likes.issue {
                    Text(issue).font(MacDetailType.font(.metadata)).foregroundStyle(.secondary)
                }
                if !state.commentsClosed {
                    Button("发评论", systemImage: "square.and.pencil") { presentation = .composer(nil) }
                        .disabled(!canWrite || (state.commentsLoading && state.comments.isEmpty))
                        .help(context?.mutationIssue ?? (state.commentInputDisabled ? "评论输入已关闭" : "发评论"))
                }
            }
        }
        .sheet(item: $presentation) { item in
            if let context {
                switch item {
                case .composer(let parent):
                    MacCommentComposer(catalog: state.catalog, context: context, rootID: parent?.id,
                        parentID: parent?.id, recipient: parent?.member?.uname, onPosted: refresh)
                case .thread(let row):
                    MacCommentThread(catalog: state.catalog, context: context, originalRoot: row,
                        canWrite: canWrite, likes: likes, onPosted: refresh)
                }
            }
        }
    }

    private func refresh() {
        likes.clearConfirmedActions()
        state.loadComments(force: true)
    }
}

private struct MacCommentRow: View {
    let row: MacCommentPreview
    let likeEnabled: Bool
    let likeHelp: String?
    let onLike: () -> Void
    let onReplies: (() -> Void)?
    let onReply: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            MacDetailAvatar(rawURL: row.member?.avatar, size: 28)
            VStack(alignment: .leading, spacing: 4) {
                author
                if let message = row.content?.message?.trimmedNil {
                    Text(message)
                        .font(MacDetailType.font(.commentBody))
                        .lineSpacing(MacDetailType.bodyLineSpacing)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                actions
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var author: some View {
        HStack(spacing: 6) {
            Text(row.member?.uname?.trimmedNil ?? "用户")
                .font(MacDetailType.font(.commentAuthor, weight: .semibold))
                .lineLimit(1)
            if row.isPinned {
                Text("置顶").font(MacDetailType.font(.commentMeta))
                    .foregroundStyle(Color.macDetailAccent(for: colorScheme))
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 10) {
            if let ctime = row.ctime, ctime > 0 {
                Text(Date(timeIntervalSince1970: TimeInterval(ctime)), format: .dateTime.year().month().day())
                    .font(MacDetailType.font(.time)).monospacedDigit()
            }
            Button(action: onLike) {
                Label(row.like.map(DesktopFeedCard.count) ?? "点赞",
                    systemImage: row.isLiked ? "hand.thumbsup.fill" : "hand.thumbsup")
                    .foregroundStyle(row.isLiked ? Color.macDetailAccent(for: colorScheme) : .secondary)
            }
            .disabled(!likeEnabled).help(likeHelp ?? (row.isLiked ? "取消点赞" : "点赞"))
            .accessibilityLabel(row.isLiked ? "取消评论点赞" : "评论点赞")
            .accessibilityValue(row.like.map(String.init) ?? "")
            .accessibilityAddTraits(row.isLiked ? .isSelected : [])

            if let onReplies, let count = row.rcount, count > 0 {
                Button("\(DesktopFeedCard.count(count)) 条回复", action: onReplies)
            } else if let onReply {
                Button("回复", action: onReply)
            }
        }
        .font(MacDetailType.font(.commentMeta)).monospacedDigit()
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
    }
}

private struct MacCommentThread: View {
    let catalog: DesktopCatalog
    let context: MacDetailInteractionContext
    let originalRoot: MacCommentPreview
    let canWrite: Bool
    @ObservedObject var likes: MacCommentLikes
    let onPosted: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var root: MacCommentPreview?
    @State private var replies: [MacCommentPreview] = []
    @State private var nextPage = 1
    @State private var hasMore = false
    @State private var loading = false
    @State private var issue: String?
    @State private var inputDisabled = false
    @State private var loadTask: Task<Void, Never>?
    @State private var replyTarget: MacCommentPreview?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("回复").font(MacDetailType.font(.sectionTitle, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                MacRefreshButton(title: "刷新回复", isRefreshing: loading || !likes.pending.isEmpty) {
                    likes.clearConfirmedActions()
                    request(reset: true)
                }
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    comment(root ?? originalRoot)
                    Divider()
                    VStack(alignment: .leading, spacing: 14) {
                        if loading && replies.isEmpty {
                            ProgressView("正在加载回复").controlSize(.small)
                        } else if let issue {
                            Text(issue).font(MacDetailType.font(.body)).foregroundStyle(.secondary)
                            Button("重试") { request(reset: nextPage == 1) }
                        } else if replies.isEmpty {
                            Text("暂无回复").font(MacDetailType.font(.body)).foregroundStyle(.secondary)
                        }
                        ForEach(replies, id: \.id, content: comment)
                        if hasMore, issue == nil {
                            Button("加载更多") { request(reset: false) }.disabled(loading)
                        }
                    }.padding(.leading, 16)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if let issue = likes.issue {
                Text(issue).font(MacDetailType.font(.metadata)).foregroundStyle(.secondary)
            }
        }
        .padding(16).frame(minWidth: 380, idealWidth: 470, minHeight: 320, idealHeight: 490)
        .task { await load(reset: true) }
        .onDisappear { loadTask?.cancel(); loadTask = nil }
        .sheet(item: $replyTarget) { parent in
            MacCommentComposer(catalog: catalog, context: context, rootID: originalRoot.id, parentID: parent.id,
                recipient: parent.member?.uname) {
                    onPosted()
                    request(reset: true)
                }
        }
    }

    private func comment(_ row: MacCommentPreview) -> some View {
        MacCommentRow(row: likes.display(row),
            likeEnabled: context.mutationIssue == nil && !likes.pending.contains(row.id),
            likeHelp: context.mutationIssue,
            onLike: { likes.toggle(row, context: context, catalog: catalog) },
            onReplies: nil,
            onReply: canWrite && !inputDisabled ? { replyTarget = row } : nil)
    }

    private func request(reset: Bool) {
        guard !loading, loadTask == nil else { return }
        loadTask = Task { @MainActor in
            await load(reset: reset)
            if !Task.isCancelled { loadTask = nil }
        }
    }

    private func load(reset: Bool) async {
        guard !loading else { return }
        loading = true
        issue = nil
        if reset { nextPage = 1; hasMore = false }
        let pageNumber = nextPage
        defer { loading = false }
        do {
            let page = try await catalog.commentReplies(aid: context.aid, rootID: originalRoot.id,
                page: pageNumber, expectedAuth: context.auth)
            try Task.checkCancellation()
            guard context.auth == catalog.snapshot(.interaction) else { return }
            if let refreshedRoot = page.root { root = refreshedRoot }
            if reset { inputDisabled = page.inputDisabled }
            let existing = reset ? [] : replies
            var seen = Set(existing.map(\.id))
            let added = (page.replies ?? []).filter { $0.id != originalRoot.id && seen.insert($0.id).inserted }
            replies = existing + added
            hasMore = page.hasMoreReplies(requestedPage: pageNumber, mergedCount: replies.count, addedCount: added.count)
            nextPage += 1
        } catch {
            guard !Task.isCancelled, context.auth == catalog.snapshot(.interaction) else { return }
            if case BiliAPIError.api(code: 12002, message: _) = error { inputDisabled = true }
            issue = MacDetailInteractionContext.message(for: error)
        }
    }
}

private struct MacCommentComposer: View {
    let catalog: DesktopCatalog
    let context: MacDetailInteractionContext
    let rootID, parentID: Int?
    let recipient: String?
    let onPosted: () -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var editorFocused: Bool
    @State private var draft = ""
    @State private var issue: String?
    @State private var task: Task<Void, Never>?

    var body: some View {
        let replyTitle = (recipient?.trimmedNil).map { "回复 \($0)" } ?? "回复"
        let title = rootID == nil ? "发评论" : replyTitle
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(MacDetailType.font(.sectionTitle, weight: .semibold))
            TextEditor(text: $draft)
                .font(MacDetailType.font(.body))
                .frame(height: 96)
                .accessibilityLabel(title)
                .focused($editorFocused)
                .disabled(task != nil)
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.quaternary).allowsHitTesting(false))
            if let issue { Text(issue).font(MacDetailType.font(.metadata)).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction).disabled(task != nil)
                Button("发送", action: submit)
                    .disabled(draft.trimmedNil == nil || task != nil || context.mutationIssue != nil)
            }
        }.padding(16).frame(width: 360)
            .interactiveDismissDisabled(task != nil)
            .onAppear { editorFocused = true }
            .onDisappear { task?.cancel(); task = nil }
    }

    private func submit() {
        guard let message = draft.trimmedNil, task == nil, context.mutationIssue == nil,
              catalog.snapshot(.interaction) == context.auth else { return }
        issue = nil
        task = Task { @MainActor in
            defer { if !Task.isCancelled { task = nil } }
            do {
                try await catalog.addComment(aid: context.aid, message: message, rootID: rootID,
                    parentID: parentID, expectedAuth: context.auth)
                try Task.checkCancellation()
                guard catalog.snapshot(.interaction) == context.auth else { return }
                onPosted()
                dismiss()
            } catch {
                guard !Task.isCancelled, catalog.snapshot(.interaction) == context.auth else { return }
                issue = MacDetailInteractionContext.message(for: error)
            }
        }
    }
}
