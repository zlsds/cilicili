import SwiftUI

struct MacCommentInteractionContext {
    let target: MacCommentTarget
    let auth: BiliAccountCredentialSnapshot
    var mutationIssue: String? { MacDetailInteractionContext.mutationIssue(for: auth) }
}

@MainActor protocol MacCommentFeed: ObservableObject {
    var catalog: DesktopCatalog { get }
    var selectedCommentSort: CommentSort { get set }
    var comments: [MacCommentPreview] { get }
    var commentsLoading: Bool { get }
    var commentsIssue: String? { get }
    var commentsClosed: Bool { get }
    var commentInputDisabled: Bool { get }
    var canLoadMoreComments: Bool { get }
    var commentsRefreshRevision: Int { get }
    var commentFeedHasSubject: Bool { get }
    var commentFeedAllowsInteraction: Bool { get }
    var commentFeedOwnerMID: Int? { get }
    var commentFeedReplyCount: Int? { get }
    func loadComments(force: Bool)
    func loadMoreComments()
    func hydratePreview(_ row: MacCommentPreview, threshold: Int)
}

extension MacCommentFeed {
    var commentsRefreshRevision: Int { 0 }
}

extension WindowState: MacCommentFeed {
    var commentFeedHasSubject: Bool { current != nil }
    var commentFeedAllowsInteraction: Bool { true }
    var commentFeedOwnerMID: Int? { currentDetail?.owner?.mid ?? current?.owner?.mid }
    var commentFeedReplyCount: Int? { currentDetail?.stat?.reply }
}

@MainActor private final class MacCommentLikes: ObservableObject {
    @Published private var revision = 0
    @Published private(set) var issue: String?
    private let store = CommentLikeStateStore()
    private var tasks: [CommentLikeEntryKey: Task<Void, Never>] = [:]

    private func entryKey(for rowID: Int, context: MacCommentInteractionContext?) -> CommentLikeEntryKey? {
        guard let context, rowID > 0 else { return nil }
        return CommentLikeEntryKey(
            accountScope: context.auth.accountMID.map(String.init) ?? "guest",
            oid: context.target.oid, type: context.target.type, rpid: rowID)
    }

    func isPending(_ rowID: Int, context: MacCommentInteractionContext?) -> Bool {
        store.isMutating(entryKey(for: rowID, context: context))
    }

    func toggle(_ row: MacCommentPreview, context: MacCommentInteractionContext?, catalog: DesktopCatalog) {
        guard let context, context.mutationIssue == nil,
              let key = entryKey(for: row.id, context: context),
              context.auth == catalog.snapshot(.interaction),
              store.beginMutation(for: key) else { return }
        let previous = store.resolvedState(isLiked: row.isLiked, likeCount: row.like ?? 0, key: key)
        let targetState = previous.toggled()
        issue = nil
        revision &+= 1
        tasks[key] = Task { @MainActor [weak self] in
            defer {
                if let self {
                    self.store.endMutation(for: key)
                    self.tasks[key] = nil
                    self.revision &+= 1
                }
            }
            do {
                try await catalog.setCommentLike(
                    target: context.target, rpid: row.id, liked: targetState.isLiked, expectedAuth: context.auth)
                try Task.checkCancellation()
                guard let self, context.auth == catalog.snapshot(.interaction) else { return }
                self.store.setOverride(targetState, for: key)
            } catch {
                guard let self, !Task.isCancelled, context.auth == catalog.snapshot(.interaction) else { return }
                self.store.removeOverride(for: key)
                self.issue = MacDetailInteractionContext.message(for: error)
            }
        }
    }

    func display(_ row: MacCommentPreview, context: MacCommentInteractionContext?) -> MacCommentPreview {
        _ = revision
        guard let key = entryKey(for: row.id, context: context) else { return row }
        let resolved = store.resolvedState(isLiked: row.isLiked, likeCount: row.like ?? 0, key: key)
        var displayed = row
        displayed.likeState = resolved.isLiked ? 1 : 0
        displayed.like = resolved.likeCount
        return displayed
    }

    func clearConfirmedActions() {
        tasks.values.forEach { $0.cancel() }
        tasks.removeAll()
        store.clear()
        issue = nil
        revision &+= 1
    }

    deinit { tasks.values.forEach { $0.cancel() } }
}

private enum MacCommentPaneMetrics {
    static let leadingInset: CGFloat = 4
    static let scrollerGutter: CGFloat = 18
    static let avatarSize: CGFloat = 30
    static var contentLeading: CGFloat { avatarSize + CommentRowDensity.desktopCompact.avatarSpacing }
}

private struct MacCommentHairline: View {
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        Rectangle().fill(Color(nsColor: .separatorColor).opacity(contrast == .increased ? 1 : 0.55))
            .frame(height: 1 / max(displayScale, 1))
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}

@MainActor struct MacVideoComments<Feed: MacCommentFeed>: View {
    @ObservedObject var state: Feed
    let context: MacCommentInteractionContext?

    init(state: Feed, context: MacCommentInteractionContext?) {
        self.state = state
        self.context = context
    }
    init(state: WindowState, context: MacDetailInteractionContext?) where Feed == WindowState {
        self.init(state: state, context: context.flatMap { detail in
            MacCommentTarget.video(detail.aid).map { MacCommentInteractionContext(target: $0, auth: detail.auth) }
        })
    }
    @Environment(\.colorScheme) private var colorScheme
    private var typography = MacReadingTypography()

    @AppStorage(CommentInlineReplyExpandPolicy.storageKey) private var previewLimit = CommentInlineReplyExpandPolicy.defaultThreshold
    @StateObject private var likes = MacCommentLikes()
    @State private var presentation: Presentation?
    @State private var localRefreshRevision = 0

    private struct PreviewHydrationTaskID: Equatable {
        let rowID: Int
        let previewLimit: Int
        let refreshRevision: Int
        let localRefreshRevision: Int
        let isPresentingOverlay: Bool
        let embeddedCount: Int
    }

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
        context != nil && context?.mutationIssue == nil && state.commentFeedAllowsInteraction
            && !state.commentInputDisabled && !state.commentsClosed
    }

    private var contentOwnerMID: Int? {
        state.commentFeedOwnerMID
    }

    private var rootHeader: some View {
        HStack(alignment: .center, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text("评论").font(typography.font(.sectionTitle, weight: .semibold))
                    .fixedSize().accessibilityAddTraits(.isHeader)
                if let count = state.commentFeedReplyCount {
                    Text(DesktopFeedCard.count(count)).font(typography.font(.metadata))
                        .foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                        .accessibilityLabel("共 \(count) 条评论")
                }
            }
            Spacer(minLength: 8)
            CommentSortControl(selectedSort: state.selectedCommentSort,
                isInteractive: context != nil, style: .desktop,
                selectSort: { state.selectedCommentSort = $0 })
            MacRefreshButton(title: "刷新评论", isRefreshing: state.commentsLoading, action: refresh)
                .disabled(context == nil)
        }
        .padding(.trailing, MacCommentPaneMetrics.scrollerGutter)
        .onChange(of: state.selectedCommentSort) { _, _ in
            refresh()
        }
        .onChange(of: state.commentsLoading) { wasLoading, isLoading in
            if wasLoading && !isLoading { localRefreshRevision &+= 1 }
        }
    }

    private var composeFooter: some View {
        let inputClosed = state.commentInputDisabled || state.commentsClosed
        let enabled = canWrite
        return HStack {
            Button { presentation = .composer(nil) } label: {
                Label(inputClosed ? "评论已关闭" : "发评论",
                    systemImage: inputClosed ? "lock" : "square.and.pencil")
                    .font(typography.font(.metadata, weight: .medium))
                    .foregroundStyle(CommentControlForegroundPolicy.color(isEnabled: enabled, colorScheme: colorScheme))
            }
            .modifier(DesktopGlassControls()).buttonBorderShape(.capsule)
            .disabled(!enabled)
            .help(inputClosed ? CommentComposerAccessPolicy.resolvedDisabledPlaceholder(rootText: nil)
                : (context?.mutationIssue ?? "发表评论"))
            .accessibilityIdentifier("comments.header")
            Spacer(minLength: 0)
        }.padding(.trailing, MacCommentPaneMetrics.scrollerGutter).padding(.vertical, 3)
    }

    private var rootList: some View {
        VStack(alignment: .leading, spacing: 4) {
            rootHeader
            if !state.commentFeedHasSubject {
                ContentUnavailableView("本地视频", systemImage: "bubble.left.and.bubble.right")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if state.commentsLoading && state.comments.isEmpty {
                            ProgressView("正在加载评论")
                                .frame(maxWidth: .infinity).padding(.vertical, 20)
                        } else if let issue = state.commentsIssue, state.comments.isEmpty {
                            Text(issue).font(typography.font(.body)).foregroundStyle(.secondary)
                            if !state.commentsClosed && !state.canLoadMoreComments {
                                Button("重试", action: refresh).modifier(DesktopGlassControls())
                            }
                        } else if state.comments.isEmpty {
                            Text("暂无评论").font(typography.font(.body)).foregroundStyle(.secondary)
                        }

                        ForEach(state.comments) { row in
                            let hydrationID = PreviewHydrationTaskID(
                                rowID: row.id,
                                previewLimit: previewLimit,
                                refreshRevision: state.commentsRefreshRevision,
                                localRefreshRevision: localRefreshRevision,
                                isPresentingOverlay: presentation != nil,
                                embeddedCount: row.replies.count)
                            MacCommentRow(row: likes.display(row, context: context),
                                contentOwnerMID: contentOwnerMID,
                                likeEnabled: context != nil && context?.mutationIssue == nil &&
                                    !state.commentsLoading && !likes.isPending(row.id, context: context),
                                likeHelp: context?.mutationIssue,
                                onLike: { likes.toggle(row, context: context, catalog: state.catalog) },
                                onReplies: { presentation = .thread(row) },
                                onReply: canWrite ? { presentation = .composer(row) } : nil)
                                .task(id: hydrationID) {
                                    if presentation == nil { state.hydratePreview(row, threshold: previewLimit) }
                                }
                            if row.id != state.comments.last?.id {
                                MacCommentHairline().padding(.leading, MacCommentPaneMetrics.contentLeading)
                            }
                        }

                        if let issue = state.commentsIssue, !state.comments.isEmpty {
                            Text(issue).font(typography.font(.metadata)).foregroundStyle(.secondary)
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
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 4)
                }
                .contentMargins(.trailing, MacCommentPaneMetrics.scrollerGutter, for: .scrollContent)
                if let issue = likes.issue {
                    Text(issue).font(typography.font(.metadata)).foregroundStyle(.secondary)
                        .padding(.trailing, MacCommentPaneMetrics.scrollerGutter)
                }
                MacCommentHairline().padding(.trailing, MacCommentPaneMetrics.scrollerGutter)
                composeFooter
            }
        }.padding(.leading, MacCommentPaneMetrics.leadingInset)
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
        localRefreshRevision &+= 1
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

    var threadAvatarSize: CGFloat? = nil
    private var typography = MacReadingTypography()
    @AppStorage(CommentInlineReplyExpandPolicy.storageKey) private var threshold = CommentInlineReplyExpandPolicy.defaultThreshold

    private var owner: VideoOwner? {
        guard let member = row.member, let mid = member.mid.flatMap(Int.init), mid > 0, let name = member.uname else { return nil }
        return VideoOwner(mid: mid, name: name, face: member.avatar)
    }
    private var pictures: [DynamicImageItem] { row.content?.pictures ?? [] }
    private var showsMedia: Bool { pictures.contains { $0.normalizedURL != nil } }
    private var authorLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            CommentAuthorIdentity(contentOwnerMID: contentOwnerMID, name: row.member?.uname?.trimmedNil ?? "用户", owner: owner)
            if row.isPinned { CommentPinnedBadge() }
            let timeText = BiliFormatters.relativeTime(row.ctime)
            if !timeText.isEmpty {
                Text(timeText).font(typography.font(.commentMeta)).foregroundStyle(.secondary)
                    .monospacedDigit().lineLimit(1).fixedSize(horizontal: true, vertical: false)
            }
            Spacer(minLength: 5)
            Button(action: onLike) {
                CommentLikeBadge(isLiked: row.isLiked, likeCount: max(0, row.like ?? 0))
            }
            .buttonStyle(.plain)
            .disabled(!likeEnabled).help(likeHelp ?? (row.isLiked ? "取消点赞" : "点赞"))
            .accessibilityLabel(row.isLiked ? "取消评论点赞" : "评论点赞")
            .accessibilityValue(CommentLikePresentationPolicy.accessibilityValue(for: row.like ?? 0))
            .accessibilityAddTraits(row.isLiked ? .isSelected : [])
        }
    }
    @ViewBuilder private var messageBody: some View {
        if let message = row.content?.message?.trimmedNil {
            if threadAvatarSize == nil {
                SharedMacCollapsibleCommentText(content: message).id(row.id)
            } else {
                SharedMacCommentText(content: message, typographyRole: .commentBody)
                    .lineSpacing(typography.pointSizes.body * 0.26)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
    var body: some View {
        if let size = threadAvatarSize {
            DynamicCommentFullRowReplyTarget(action: onReply, accessibilityLabel: "回复 \(row.member?.uname ?? "用户") 的评论") {
                CommentReplyRowLayout(density: .desktopCompact, showsMedia: showsMedia, showsAccessory: false) {
                    CommentAvatar(urlString: row.member?.avatar, owner: owner, size: size)
                } header: { authorLine } bodyContent: { messageBody } media: {
                    CommentImageButton(images: pictures, transitionScope: String(row.id))
                } accessory: { EmptyView() }
                .padding(.vertical, size == CommentRowMetrics.replyRootAvatarSize ? 8 : CommentRowDensity.desktopCompact.verticalPadding)
            }
            .contextMenu { if let onReply { Button("回复", action: onReply) } }
        } else {
            let replyCount = CommentInlineReplyExpandPolicy.effectiveReplyCount(
                reportedReplyCount: row.rcount, embeddedReplyCount: row.replies.count)
            CommentRowLayout(fullRowReplyAction: onReply, fullRowReplyAccessibilityLabel: "回复评论",
                density: .desktopCompact, showsMedia: showsMedia,
                showsReply: onReplies != nil && replyCount > 0) {
                CommentAvatar(urlString: row.member?.avatar, owner: owner, size: MacCommentPaneMetrics.avatarSize)
            } header: { authorLine } bodyContent: { messageBody } media: {
                CommentImageButton(images: pictures, transitionScope: String(row.id))
            } reply: {
                if let onReplies, replyCount > 0 {
                    let resolution = CommentInlineReplyExpandPolicy.resolve(
                        embeddedReplies: row.replies, visibleReplyCount: replyCount, threshold: threshold)
                    CommentReplyPreviewContainer(replyCount: replyCount, showsPreview: !resolution.visibleReplies.isEmpty,
                        showsReplyCountAction: resolution.showsReplyCountAction, showReplies: onReplies) {
                        ForEach(resolution.visibleReplies) { reply in
                            ReplyPreviewRow(contentOwnerMID: contentOwnerMID, reply: reply, isFullyExpandedInline: resolution.isFullyExpandedInline,
                                replyToComment: nil, showReplies: onReplies)
                        }
                    }
                }
            }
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
    let context: MacCommentInteractionContext
    let originalRoot: MacCommentPreview
    let contentOwnerMID: Int?
    let canWrite: Bool
    @ObservedObject var likes: MacCommentLikes
    let close: () -> Void
    let onPosted: () -> Void

    @State private var root: MacCommentPreview?
    @State private var replies: [MacCommentPreview] = []
    @State private var collapsed = Set<Int>()
    // Freeze the server sort for the entire open tree so pages cannot mix after a settings change.
    @State private var replySort = CommentSort.readDefaultReply()
    @State private var nextPage = 1
    @State private var hasMore = false
    @State private var requestGate = MacCommentThreadRequestGate()
    @State private var issue: String?
    @State private var inputDisabled = false
    @State private var loadTask: Task<Void, Never>?
    @State private var replyTarget: MacCommentPreview?
    @State private var focusedNodeID: Int?
    @State private var focusRevision = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var typography = MacReadingTypography()

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 6) {
                Text("回复").font(typography.font(.sectionTitle, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                MacRefreshButton(title: "刷新回复", isRefreshing: requestGate.isLoading) {
                    request(reset: true)
                }
                if #available(macOS 26, *) {
                    Button("完成", action: close).buttonStyle(.glass).buttonBorderShape(.capsule).keyboardShortcut(.cancelAction)
                } else {
                    Button("完成", action: close).buttonStyle(.bordered).keyboardShortcut(.cancelAction)
                }
            }.padding(.trailing, MacCommentPaneMetrics.scrollerGutter)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        comment(root ?? originalRoot, avatarSize: CommentRowMetrics.replyRootAvatarSize)
                        MacCommentHairline()
                        CommentRepliesCountLabel(totalCount: max(root?.rcount ?? originalRoot.rcount ?? 0, replies.count))
                            .padding(.vertical, 8)
                        if requestGate.isLoading && replies.isEmpty {
                            ProgressView("正在加载回复").controlSize(.small)
                        } else if let issue {
                            Text(issue).font(typography.font(.body)).foregroundStyle(.secondary)
                            Button("重试") { request(reset: nextPage == 1) }
                        } else if replies.isEmpty {
                            Text("暂无回复").font(typography.font(.body)).foregroundStyle(.secondary)
                        }
                        let nodes = CommentReplyTreeBuilder.buildVisibleNodes(replies: replies,
                            rootID: originalRoot.id, collapsedNodeIDs: collapsed)
                        ForEach(nodes) { node in
                            let size = node.depth > 0 ? CommentRowMetrics.nestedSubReplyAvatarSize : CommentRowMetrics.subReplyAvatarSize
                            CommentThreadedNodeRow(node: node, isCollapsed: collapsed.contains(node.id),
                                isHighlighted: node.id == focusedNodeID, highlightTrigger: focusRevision,
                                onToggleCollapse: node.hasChildren ? {
                                    if !collapsed.insert(node.id).inserted { collapsed.remove(node.id) }
                                } : nil,
                                onFocusParent: node.parentID != nil ? {
                                    guard let parentID = node.parentID else { return }
                                    focusedNodeID = parentID
                                    focusRevision &+= 1
                                    if reduceMotion { proxy.scrollTo(parentID, anchor: .center) }
                                    else { withAnimation(.easeInOut(duration: 0.25)) { proxy.scrollTo(parentID, anchor: .center) } }
                                } : nil,
                                density: .desktopCompact) {
                                comment(node.comment, avatarSize: size)
                            }.id(node.id)
                            if node.id != nodes.last?.id {
                                MacCommentHairline().padding(.leading,
                                    size + CommentRowDensity.desktopCompact.avatarSpacing + CommentThreadedLayout.indentWidth(for: node.depth))
                            }
                        }
                        if hasMore, issue == nil {
                            CommentVisibleTail(token: nextPage, canLoad: !requestGate.isLoading && loadTask == nil && replyTarget == nil) { request(reset: false) }.id(nextPage)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 4)
                }
                .contentMargins(.trailing, MacCommentPaneMetrics.scrollerGutter, for: .scrollContent)
            }
            if let issue = likes.issue {
                Text(issue).font(typography.font(.metadata)).foregroundStyle(.secondary)
                    .padding(.trailing, MacCommentPaneMetrics.scrollerGutter)
            }
            MacCommentHairline().padding(.trailing, MacCommentPaneMetrics.scrollerGutter)
            HStack {
                let enabled = canWrite && !inputDisabled
                Button { replyTarget = root ?? originalRoot } label: {
                    CommentComposerTriggerLabel(placeholderText: inputDisabled ? "评论已关闭" : "回复",
                        isInteractive: enabled, isInputDisabled: inputDisabled)
                }.modifier(DesktopGlassControls()).buttonBorderShape(.capsule).disabled(!enabled)
                Spacer(minLength: 0)
            }.padding(.vertical, 3).padding(.trailing, MacCommentPaneMetrics.scrollerGutter)
        }
        .padding(.leading, MacCommentPaneMetrics.leadingInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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

    private func comment(_ row: MacCommentPreview, avatarSize: CGFloat) -> some View {
        MacCommentRow(row: likes.display(row, context: context),
            contentOwnerMID: contentOwnerMID,
            likeEnabled: context.mutationIssue == nil && !likes.isPending(row.id, context: context),
            likeHelp: context.mutationIssue,
            onLike: { likes.toggle(row, context: context, catalog: catalog) },
            onReplies: nil,
            onReply: canWrite && !inputDisabled ? { replyTarget = row } : nil,
            threadAvatarSize: avatarSize)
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
            let page = try await catalog.commentReplies(target: context.target, rootID: originalRoot.id,
                page: pageNumber, sort: replySort, expectedAuth: context.auth)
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
    let context: MacCommentInteractionContext
    let rootID, parentID: Int?
    let recipient: String?
    let close: () -> Void
    let onPosted: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    private var typography = MacReadingTypography()
    @FocusState private var editorFocused: Bool
    @State private var draft = ""
    @State private var issue: String?
    @State private var task: Task<Void, Never>?

    var body: some View {
        let replyTitle = (recipient?.trimmedNil).map { "回复 \($0)" } ?? "回复"
        let title = rootID == nil ? "发评论" : replyTitle
        let canSend = draft.trimmedNil != nil && task == nil && context.mutationIssue == nil
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(typography.font(.sectionTitle, weight: .semibold))
            TextEditor(text: $draft)
                .font(typography.font(.body))
                .frame(height: 96)
                .accessibilityLabel(title)
                .focused($editorFocused)
                .disabled(task != nil)
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.quaternary).allowsHitTesting(false))
            if let issue { Text(issue).font(typography.font(.metadata)).foregroundStyle(.secondary) }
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
                try await catalog.addComment(target: context.target, message: message, rootID: rootID,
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
