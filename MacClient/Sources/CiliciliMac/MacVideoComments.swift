import SwiftUI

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

    @AppStorage(CommentInlineReplyExpandPolicy.storageKey) private var previewLimit = CommentInlineReplyExpandPolicy.defaultThreshold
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

    private var contentOwnerMID: Int? {
        state.currentDetail?.owner?.mid ?? state.current?.owner?.mid
    }

    private var rootList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("评论").font(MacDetailType.font(.sectionTitle, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                MacRefreshButton(title: "刷新评论", isRefreshing: state.commentsLoading, action: refresh)
                    .disabled(context == nil || !likes.pending.isEmpty)
            }
            CommentHeaderBar(selectedSort: state.selectedCommentSort,
                replyCountText: state.currentDetail?.stat?.reply.map(String.init),
                isInteractive: context != nil && likes.pending.isEmpty,
                canCompose: canWrite, isInputDisabled: state.commentInputDisabled || state.commentsClosed,
                onOpenCommentComposer: { presentation = .composer(nil) },
                selectSort: { state.selectedCommentSort = $0 })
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
                                contentOwnerMID: contentOwnerMID,
                                likeEnabled: context != nil && context?.mutationIssue == nil &&
                                    !state.commentsLoading && !likes.pending.contains(row.id),
                                likeHelp: context?.mutationIssue,
                                onLike: { likes.toggle(row, context: context, catalog: state.catalog) },
                                onReplies: { presentation = .thread(row) },
                                onReply: canWrite ? { presentation = .composer(row) } : nil)
                                .task(id: previewLimit) { if presentation == nil { state.hydratePreview(row, threshold: previewLimit) } }
                        }

                        if let issue = state.commentsIssue, !state.comments.isEmpty {
                            Text(issue).font(MacDetailType.font(.metadata)).foregroundStyle(.secondary)
                        }
                        if state.canLoadMoreComments {
                            if state.commentsIssue != nil {
                                Button("重试") { state.loadMoreComments() }.disabled(state.commentsLoading)
                            } else {
                                CommentVisibleTail(token: state.comments.last?.id, canLoad: !state.commentsLoading && presentation == nil) { state.loadMoreComments() }.id(state.comments.last?.id)
                            }
                        } else if state.commentsIssue != nil, !state.comments.isEmpty {
                            Button("重试", action: refresh).modifier(DesktopGlassControls())
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 8)
                }
                if let issue = likes.issue {
                    Text(issue).font(MacDetailType.font(.metadata)).foregroundStyle(.secondary)
                }
            }
        }
    }

    var body: some View {
        ZStack {
            // Keep the scrolled root alive while the inspector hosts its thread or editor.
            rootList.opacity(presentation == nil ? 1 : 0)
                .allowsHitTesting(presentation == nil).accessibilityHidden(presentation != nil)
            if let context, let presentation {
                switch presentation {
                case .composer(let parent):
                    MacCommentComposer(catalog: state.catalog, context: context, rootID: parent?.id,
                        parentID: parent?.id, recipient: parent?.member?.uname, close: { self.presentation = nil }, onPosted: refresh)
                case .thread(let row):
                    MacCommentThread(catalog: state.catalog, context: context, originalRoot: row,
                        contentOwnerMID: contentOwnerMID,
                        canWrite: canWrite, likes: likes, close: { self.presentation = nil }, onPosted: refresh)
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
    let contentOwnerMID: Int?
    let likeEnabled: Bool
    let likeHelp: String?
    let onLike: () -> Void
    let onReplies: (() -> Void)?
    let onReply: (() -> Void)?

    @AppStorage(CommentInlineReplyExpandPolicy.storageKey) private var threshold = CommentInlineReplyExpandPolicy.defaultThreshold

    private var owner: VideoOwner? {
        guard let member = row.member, let mid = member.mid.flatMap(Int.init), mid > 0, let name = member.uname else { return nil }
        return VideoOwner(mid: mid, name: name, face: member.avatar)
    }
    var body: some View {
        CommentRowLayout(fullRowReplyAction: onReply, fullRowReplyAccessibilityLabel: "回复评论") {
            CommentAvatar(urlString: row.member?.avatar, owner: owner, size: CommentRowMetrics.avatarSize)
        } header: {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                CommentAuthorIdentity(contentOwnerMID: contentOwnerMID, name: row.member?.uname?.trimmedNil ?? "用户", owner: owner)
                if row.isPinned { CommentPinnedBadge() }
                if let ctime = row.ctime, ctime > 0 {
                    Text(Date(timeIntervalSince1970: TimeInterval(ctime)), format: .dateTime.year().month().day())
                        .font(MacDetailType.font(.commentMeta)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button(action: onLike) {
                    Label(row.like.map(DesktopFeedCard.count) ?? "点赞",
                        systemImage: row.isLiked ? "hand.thumbsup.fill" : "hand.thumbsup")
                }
                .font(MacDetailType.font(.commentMeta)).buttonStyle(.borderless)
                .disabled(!likeEnabled).help(likeHelp ?? (row.isLiked ? "取消点赞" : "点赞"))
                .accessibilityLabel(row.isLiked ? "取消评论点赞" : "评论点赞")
                .accessibilityValue(row.like.map(String.init) ?? "")
                .accessibilityAddTraits(row.isLiked ? .isSelected : [])
            }
        } bodyContent: {
            if let message = row.content?.message?.trimmedNil {
                SharedMacCommentText(content: message, typographyRole: .commentBody).lineSpacing(MacDetailType.bodyLineSpacing)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        } media: {
            CommentImageButton(images: row.content?.pictures ?? [], transitionScope: String(row.id))
        } reply: {
            if let onReplies {
                let count = max(row.rcount ?? 0, row.replies.count)
                let resolution = CommentInlineReplyExpandPolicy.resolve(
                    embeddedReplies: row.replies, visibleReplyCount: count, threshold: threshold)
                if count > 0 {
                    CommentReplyPreviewContainer(replyCount: count, showsPreview: !resolution.visibleReplies.isEmpty,
                        showsReplyCountAction: resolution.showsReplyCountAction, showReplies: onReplies) {
                        ForEach(resolution.visibleReplies) { reply in
                            ReplyPreviewRow(contentOwnerMID: contentOwnerMID, reply: reply, isFullyExpandedInline: resolution.isFullyExpandedInline,
                                replyToComment: nil, showReplies: onReplies)
                        }
                    }
                }
            } else if let onReply { Button("回复", action: onReply).buttonStyle(.borderless) }
        }
    }
}

struct MacCommentThreadRequestGate {
    private(set) var activeID: UUID?
    private(set) var isLoading = false

    mutating func begin(reset: Bool) -> UUID? {
        if !reset, isLoading || activeID != nil { return nil }
        let id = UUID()
        activeID = id
        isLoading = true
        return id
    }

    func isCurrent(_ id: UUID) -> Bool {
        activeID == id
    }

    mutating func finish(_ id: UUID) {
        guard activeID == id else { return }
        activeID = nil
        isLoading = false
    }

    mutating func cancel() {
        activeID = nil
        isLoading = false
    }
}

private struct MacCommentThread: View {
    let catalog: DesktopCatalog
    let context: MacDetailInteractionContext
    let originalRoot: MacCommentPreview
    let contentOwnerMID: Int?
    let canWrite: Bool
    @ObservedObject var likes: MacCommentLikes
    let close: () -> Void
    let onPosted: () -> Void

    @State private var root: MacCommentPreview?
    @State private var replies: [MacCommentPreview] = []
    @State private var collapsed = Set<Int>()
    @State private var nextPage = 1
    @State private var hasMore = false
    @State private var requestGate = MacCommentThreadRequestGate()
    @State private var issue: String?
    @State private var inputDisabled = false
    @State private var loadTask: Task<Void, Never>?
    @State private var replyTarget: MacCommentPreview?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("回复 · \(max(root?.rcount ?? originalRoot.rcount ?? 0, replies.count))").font(MacDetailType.font(.sectionTitle, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                MacRefreshButton(title: "刷新回复", isRefreshing: requestGate.isLoading || !likes.pending.isEmpty) {
                    likes.clearConfirmedActions()
                    request(reset: true)
                }
                if #available(macOS 26, *) {
                    Button("完成", action: close).buttonStyle(.glass).buttonBorderShape(.capsule).keyboardShortcut(.cancelAction)
                } else {
                    Button("完成", action: close).buttonStyle(.bordered).keyboardShortcut(.cancelAction)
                }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    comment(root ?? originalRoot)
                    Divider()
                    if requestGate.isLoading && replies.isEmpty {
                            ProgressView("正在加载回复").controlSize(.small)
                        } else if let issue {
                            Text(issue).font(MacDetailType.font(.body)).foregroundStyle(.secondary)
                            Button("重试") { request(reset: nextPage == 1) }
                        } else if replies.isEmpty {
                            Text("暂无回复").font(MacDetailType.font(.body)).foregroundStyle(.secondary)
                        }
                        ForEach(CommentReplyTreeBuilder.buildVisibleNodes(replies: replies,
                            rootID: originalRoot.id, collapsedNodeIDs: collapsed)) { node in
                            VStack(alignment: .leading, spacing: 2) {
                                if let reason = node.placeholderReason {
                                    Text(reason.localizedTitle).font(.caption).foregroundStyle(.secondary)
                                } else { comment(node.comment) }
                                if node.hasChildren {
                                    Button(collapsed.contains(node.id) ? "展开 \(node.collapsedChildCount) 条回复" : "收起回复") {
                                        if !collapsed.insert(node.id).inserted { collapsed.remove(node.id) }
                                    }.font(.caption).buttonStyle(.borderless)
                                }
                            }.padding(.leading, 16 + CGFloat(min(3, node.depth)) * 10)
                        }
                        if hasMore, issue == nil {
                            CommentVisibleTail(token: nextPage, canLoad: !requestGate.isLoading && loadTask == nil && replyTarget == nil) { request(reset: false) }.id(nextPage)
                        }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if let issue = likes.issue {
                Text(issue).font(MacDetailType.font(.metadata)).foregroundStyle(.secondary)
            }
        }
        .padding(8).frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { request(reset: true) }
        .onDisappear { requestGate.cancel(); loadTask?.cancel(); loadTask = nil }
        .accessibilityHidden(replyTarget != nil)
        .overlay { if let parent = replyTarget {
            MacCommentComposer(catalog: catalog, context: context, rootID: originalRoot.id, parentID: parent.id,
                recipient: parent.member?.uname, close: { replyTarget = nil }) {
                    onPosted()
                    request(reset: true)
                }.frame(maxWidth: .infinity, maxHeight: .infinity).background(.background)
        } }
    }

    private func comment(_ row: MacCommentPreview) -> some View {
        MacCommentRow(row: likes.display(row),
            contentOwnerMID: contentOwnerMID,
            likeEnabled: context.mutationIssue == nil && !likes.pending.contains(row.id),
            likeHelp: context.mutationIssue,
            onLike: { likes.toggle(row, context: context, catalog: catalog) },
            onReplies: nil,
            onReply: canWrite && !inputDisabled ? { replyTarget = row } : nil)
    }

    private func request(reset: Bool) {
        if reset {
            loadTask?.cancel()
            loadTask = nil
        }
        guard let requestID = requestGate.begin(reset: reset) else { return }
        if reset { nextPage = 1; hasMore = false }
        issue = nil
        loadTask = Task { @MainActor in
            await load(reset: reset, requestID: requestID)
        }
    }

    private func load(reset: Bool, requestID: UUID) async {
        guard requestGate.isCurrent(requestID) else { return }
        let pageNumber = nextPage
        defer {
            if requestGate.isCurrent(requestID) {
                requestGate.finish(requestID)
                loadTask = nil
            }
        }
        do {
            let page = try await catalog.commentReplies(aid: context.aid, rootID: originalRoot.id,
                page: pageNumber, expectedAuth: context.auth)
            try Task.checkCancellation()
            guard requestGate.isCurrent(requestID), context.auth == catalog.snapshot(.interaction) else { return }
            if let refreshedRoot = page.root { root = refreshedRoot }
            if reset { inputDisabled = page.inputDisabled }
            let existing = reset ? [] : replies
            var seen = Set(existing.map(\.id))
            let added = (page.replies ?? []).filter { $0.id != originalRoot.id && seen.insert($0.id).inserted }
            replies = existing + added
            hasMore = page.hasMoreReplies(requestedPage: pageNumber, mergedCount: replies.count, addedCount: added.count)
            nextPage += 1
        } catch {
            guard !Task.isCancelled, requestGate.isCurrent(requestID), context.auth == catalog.snapshot(.interaction) else { return }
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
    let close: () -> Void
    let onPosted: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var editorFocused: Bool
    @State private var draft = ""
    @State private var issue: String?
    @State private var task: Task<Void, Never>?

    var body: some View {
        let replyTitle = (recipient?.trimmedNil).map { "回复 \($0)" } ?? "回复"
        let title = rootID == nil ? "发评论" : replyTitle
        let canSend = draft.trimmedNil != nil && task == nil && context.mutationIssue == nil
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
                Button(action: close) {
                    Text("取消").foregroundStyle(CommentControlForegroundPolicy.color(isEnabled: task == nil, colorScheme: colorScheme))
                }.modifier(DesktopGlassControls()).buttonBorderShape(.capsule)
                    .keyboardShortcut(.cancelAction).disabled(task != nil)
                Button(action: submit) {
                    Text("发送").fontWeight(.semibold)
                        .foregroundStyle(CommentControlForegroundPolicy.color(isEnabled: canSend, colorScheme: colorScheme))
                }.modifier(DesktopGlassControls()).buttonBorderShape(.capsule)
                    .keyboardShortcut(.return, modifiers: .command).disabled(!canSend)
            }
        }.padding(12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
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
                close()
            } catch {
                guard !Task.isCancelled, catalog.snapshot(.interaction) == context.auth else { return }
                issue = MacDetailInteractionContext.message(for: error)
            }
        }
    }
}

private struct MacCommentThresholdForm: View {
    @AppStorage(CommentInlineReplyExpandPolicy.storageKey) var threshold = CommentInlineReplyExpandPolicy.defaultThreshold
    var body: some View {
        Picker("评论默认展示回复数", selection: $threshold) {
            ForEach(CommentInlineReplyExpandPolicy.supportedThresholds, id: \.self) { n in Text("前 \(n) 条").tag(n) }
        }
    }
}
struct MacCommentSettings: View {
    @AppStorage(CommentSort.storageKey) var sort = CommentSort.hot
    var body: some View {
        Form {
            Picker("默认评论排序", selection: $sort) {
                ForEach(CommentSort.allCases) { Text($0.title).tag($0) }
            }
            MacCommentThresholdForm()
        }.formStyle(.grouped)
    }
}
