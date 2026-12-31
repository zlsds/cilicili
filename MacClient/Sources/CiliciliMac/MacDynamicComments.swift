import SwiftUI

struct MacDynamicCommentSubject: Identifiable {
    let id: String
    let target: MacCommentTarget
    let ownerMID: Int?
    let ownerName: String?
    let replyCount: Int?
    let auth: BiliAccountCredentialSnapshot

    init?(item: DynamicFeedItem, target: MacCommentTarget, auth: BiliAccountCredentialSnapshot) {
        guard MacCommentTarget.dynamic(item) == target else { return nil }
        id = item.idStr
        self.target = target
        ownerMID = item.author?.mid
        ownerName = item.author?.name
        replyCount = item.replyCount
        self.auth = auth
    }
}

/// One subject/account-scoped feed. The same generic MacVideoComments view
/// renders both this feed and WindowState, including replies and composer.
@MainActor final class MacDynamicCommentFeed: MacCommentFeed {
    let catalog: DesktopCatalog
    let subject: MacDynamicCommentSubject
    let context: MacCommentInteractionContext
    @Published var selectedCommentSort: CommentSort = CommentSort.readDefault()
    @Published private(set) var comments: [MacCommentPreview] = []
    @Published private(set) var commentsLoading = false
    @Published private(set) var commentsIssue: String?
    @Published private(set) var commentsClosed = false
    @Published private(set) var commentInputDisabled = false
    @Published private(set) var canLoadMoreComments = false
    @Published private(set) var commentsRefreshRevision = 0
    var commentFeedHasSubject: Bool { true }
    // Do not allow writes before the server's initial input/closed policy is known.
    var commentFeedAllowsInteraction: Bool { isCurrent && fetched && !commentsLoading }
    var commentFeedOwnerMID: Int? { subject.ownerMID }
    var commentFeedReplyCount: Int? { subject.replyCount }

    private var requestGate = MacCommentThreadRequestGate()
    private let previewHydrator = CommentReplyPreviewHydrator()
    private var loadTask: Task<Void, Never>?
    private var cursor: String?
    private var fetched = false
    private var loadedSort: CommentSort?
    private var previewGeneration: UInt64 = 0
    private var isActive = true
    private var isCurrent: Bool { isActive && catalog.snapshot(.interaction) == context.auth }

    init(subject: MacDynamicCommentSubject, catalog: DesktopCatalog) {
        self.subject = subject
        self.catalog = catalog
        context = .init(target: subject.target, auth: subject.auth)
    }

    func loadComments(force: Bool = false) {
        request(append: false, force: force)
    }
    func loadMoreComments() {
        guard canLoadMoreComments else { return }
        request(append: true, force: false)
    }
    func cancel() {
        isActive = false
        requestGate.cancel()
        loadTask?.cancel(); loadTask = nil
        previewGeneration &+= 1
        previewHydrator.reset()
    }

    private func request(append: Bool, force: Bool) {
        guard isCurrent else {
            if isActive { commentsIssue = CatalogError.changedScope.localizedDescription }
            return
        }
        let sort = selectedCommentSort
        let changedSort = loadedSort != sort
        if append && changedSort { return }
        if !force && !changedSort && (loadTask != nil || (!append && fetched)) { return }
        let requestedCursor = append ? cursor : nil
        if append && requestedCursor == nil { return }
        if !append {
            loadTask?.cancel(); loadTask = nil
            previewGeneration &+= 1
            previewHydrator.reset()
            if changedSort { comments = []; commentInputDisabled = false; commentsClosed = false }
            cursor = nil; canLoadMoreComments = false; fetched = false
        }
        guard let id = requestGate.begin(reset: !append) else { return }
        loadedSort = sort; commentsLoading = true; commentsIssue = nil
        loadTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            defer {
                if self.requestGate.isCurrent(id) {
                    self.requestGate.finish(id)
                    self.commentsLoading = false
                    self.loadTask = nil
                }
            }
            do {
                let existing = append ? self.comments : []
                let result = try await self.catalog.commentBatch(target: self.context.target, sort: sort,
                    cursor: requestedCursor, existingIDs: Set(existing.map(\.id)), expectedAuth: self.context.auth)
                try Task.checkCancellation()
                guard self.requestGate.isCurrent(id), self.isCurrent, self.selectedCommentSort == sort else { return }
                self.comments = existing + result.items
                if !append {
                    self.commentInputDisabled = result.inputDisabled
                    self.commentsClosed = false
                    self.commentsRefreshRevision &+= 1
                }
                self.cursor = result.next
                self.canLoadMoreComments = self.cursor != nil
                self.fetched = true
                if result.needsContinue { self.commentsIssue = "暂未加载到更多评论，轻点继续" }
            } catch {
                guard !Task.isCancelled, self.requestGate.isCurrent(id), self.isCurrent else { return }
                if case BiliAPIError.api(code: 12002, message: let message) = error {
                    self.comments = []; self.cursor = nil; self.canLoadMoreComments = false
                    self.commentsClosed = true; self.commentInputDisabled = true; self.fetched = true
                    self.commentsIssue = message?.trimmedNil ?? "UP 主已关闭评论区"
                } else {
                    self.commentsIssue = MacDetailInteractionContext.message(for: error)
                }
            }
        }
    }
    func hydratePreview(_ row: MacCommentPreview, threshold: Int) {
        let visibleCount = CommentInlineReplyExpandPolicy.effectiveReplyCount(
            reportedReplyCount: row.rcount, embeddedReplyCount: row.replies.count)
        guard isCurrent, CommentInlineReplyExpandPolicy.needsPreviewHydration(
            embeddedReplyCount: row.replies.count, visibleReplyCount: visibleCount,
            threshold: threshold) else { return }
        let generation = previewGeneration, sort = selectedCommentSort
        let replySort = CommentSort.readDefaultReply()
        previewHydrator.enqueue(rootID: row.id) { [weak self] in
            guard let self, self.isCurrent, !Task.isCancelled, self.previewGeneration == generation,
                CommentSort.readDefaultReply() == replySort else { return }
            guard let result = try? await self.catalog.commentReplies(target: self.context.target, rootID: row.id,
                page: 1, sort: replySort, expectedAuth: self.context.auth), !Task.isCancelled, self.isCurrent,
                self.previewGeneration == generation, self.selectedCommentSort == sort,
                CommentSort.readDefaultReply() == replySort,
                let index = self.comments.firstIndex(where: { $0.id == row.id }) else { return }
            var seen = Set<Int>()
            let children = (result.replies ?? []).filter { $0.id != row.id && seen.insert($0.id).inserted }
            if children.count > self.comments[index].replies.count {
                self.comments[index].replies = Array(children.prefix(CommentInlineReplyExpandPolicy.maximumEmbeddedPreviewCount))
            }
        }
    }
    deinit { loadTask?.cancel() }
}

@MainActor struct MacDynamicCommentsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var feed: MacDynamicCommentFeed
    private var typography = MacReadingTypography()

    init(subject: MacDynamicCommentSubject, catalog: DesktopCatalog) {
        _feed = StateObject(wrappedValue: MacDynamicCommentFeed(subject: subject, catalog: catalog))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(feed.subject.ownerName.map { "\($0) 的动态" } ?? "动态")
                    .font(typography.font(.sectionTitle, weight: .semibold)).lineLimit(1)
                Spacer()
                Button("完成") { dismiss() }
                    .modifier(DesktopGlassControls()).buttonBorderShape(.capsule).keyboardShortcut(.cancelAction)
            }
            MacVideoComments(state: feed, context: feed.context)
        }
        .padding(16).frame(minWidth: 420, idealWidth: 520, minHeight: 420, idealHeight: 620)
        .task { feed.loadComments() }
        .onDisappear { feed.cancel() }
        .accessibilityIdentifier("ui.mac.dynamic.comments")
    }
}
