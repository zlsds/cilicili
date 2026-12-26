import SwiftUI
#if os(macOS)
import ImageIO
#endif

enum CommentHeaderMetrics {
    static let controlMinHeight: CGFloat = 44
    static let controlVerticalPadding: CGFloat = 11
    static let composerHorizontalPadding: CGFloat = 14
    static let sortHorizontalPadding: CGFloat = 13
    static let spacing: CGFloat = 10
}

nonisolated enum CommentComposerAccessPolicy {
    static let defaultDisabledPlaceholder = "当前评论区暂不支持发表评论"
    static func resolvedDisabledPlaceholder(rootText: String?) -> String {
        let trimmed = rootText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? defaultDisabledPlaceholder : trimmed
    }
    static func normalizedCountText(_ raw: String?) -> String? {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
    static func normalizedActiveCountText(_ raw: String?) -> String? {
        guard let normalized = normalizedCountText(raw), normalized != "0" else { return nil }
        return normalized
    }
    static func resolvedComposerPlaceholder(
        replyCountText: String?, isInputDisabled: Bool = false, disabledPlaceholder: String? = nil
    ) -> String {
        if isInputDisabled {
            return resolvedDisabledPlaceholder(rootText: disabledPlaceholder)
        }
        if let countText = normalizedActiveCountText(replyCountText) {
            return "\(countText)条评论，\(CommentComposerTriggerButton.placeholder)"
        }
        return CommentComposerTriggerButton.placeholder
    }
}

/// Active comment actions use the same neutral, high-contrast ink on all
/// three Apple platforms. Disabled input stays visibly disabled.
enum CommentControlForegroundPolicy {
    static func color(isEnabled: Bool, colorScheme: ColorScheme) -> Color {
        guard isEnabled else { return .secondary }
        return colorScheme == .dark ? .white : .black
    }
}

/// Canonical label content reused by the mobile table, the iPad split
/// toolbar and the Mac comment inspector, while each host owns its glass.
struct CommentComposerTriggerLabel: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let placeholderText: String
    var isInteractive = true
    var isInputDisabled = false
    var showsComposeIcon = false

    var body: some View {
        HStack(spacing: showsComposeIcon ? 8 : 6) {
            if isInputDisabled {
                Image(systemName: "lock.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            if isInputDisabled {
                Text(placeholderText)
                    .font(.subheadline)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else {
                Text(placeholderText)
                    .font(.subheadline)
                    .foregroundStyle(CommentControlForegroundPolicy.color(isEnabled: isInteractive, colorScheme: colorScheme))
                    .monospacedDigit()
                    .contentTransition(reduceMotion ? .identity : .numericText())
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            if showsComposeIcon {
                Spacer(minLength: 4)
                if !isInputDisabled {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(CommentControlForegroundPolicy.color(isEnabled: isInteractive, colorScheme: colorScheme))
                        .accessibilityHidden(true)
                }
            }
        }
    }
}

struct CommentComposerTriggerButton: View {
    nonisolated static let placeholder = "加入评论大军……"
    static let minHeight: CGFloat = CommentHeaderMetrics.controlMinHeight
    var replyCountText: String? = nil
    var isInteractive = true
    var isInputDisabled = false
    var disabledPlaceholder: String? = nil
    let action: () -> Void
    private var displayPlaceholder: String {
        CommentComposerAccessPolicy.resolvedComposerPlaceholder(
            replyCountText: replyCountText, isInputDisabled: isInputDisabled, disabledPlaceholder: disabledPlaceholder)
    }
    var body: some View {
        Button(action: action) {
            CommentComposerTriggerLabel(placeholderText: displayPlaceholder,
                isInteractive: isInteractive, isInputDisabled: isInputDisabled)
            .padding(.horizontal, CommentHeaderMetrics.composerHorizontalPadding)
            .padding(.vertical, CommentHeaderMetrics.controlVerticalPadding)
            .frame(maxWidth: .infinity, minHeight: Self.minHeight, alignment: .leading)
            .biliRegularGlassEffect(interactive: isInteractive && !isInputDisabled, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!isInteractive || isInputDisabled)
        .accessibilityIdentifier("comments.header")
        .accessibilityLabel(displayPlaceholder)
        .accessibilityHint(isInputDisabled ? "评论区已关闭输入" : "轻点打开评论输入弹窗")
    }
}

struct CommentHeaderBar: View {
    let selectedSort: CommentSort
    var replyCountText: String? = nil
    var isInteractive = true
    var canCompose = true
    var isInputDisabled = false
    var disabledPlaceholder: String? = nil
    let onOpenCommentComposer: (() -> Void)?
    let selectSort: (CommentSort) -> Void
    var body: some View {
        HStack(alignment: .center, spacing: CommentHeaderMetrics.spacing) {
            CommentComposerTriggerButton(
                replyCountText: replyCountText,
                isInteractive: isInteractive && canCompose && onOpenCommentComposer != nil,
                isInputDisabled: isInputDisabled,
                disabledPlaceholder: disabledPlaceholder,
                action: { onOpenCommentComposer?() })
            CommentSortControl(selectedSort: selectedSort, isInteractive: isInteractive, selectSort: selectSort)
        }
    }
}

struct CommentSortControl: View {
    enum Style { case standard, compact }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    let selectedSort: CommentSort
    var isInteractive = true
    var style: Style = .standard
    let selectSort: (CommentSort) -> Void
    var body: some View {
        let hitExpansion: CGFloat = style == .compact ? 8 : 0
        Menu {
            Picker("评论排序", selection: Binding(get: { selectedSort }, set: { if $0 != selectedSort { selectSort($0) } }))
            { ForEach(CommentSort.allCases) { Label($0.menuItemTitle, systemImage: $0.symbolName).tag($0) } }
        } label: {
            Label {
                Text(selectedSort.shortSortLabel).contentTransition(reduceMotion ? .identity : .numericText())
            } icon: {
                Image(systemName: "arrow.up.arrow.down").imageScale(.small)
            }.font(style == .compact ? .caption.weight(.medium) : .subheadline.weight(.medium)).foregroundStyle(
                CommentControlForegroundPolicy.color(isEnabled: isInteractive, colorScheme: colorScheme)
            ).fixedSize().padding(.horizontal, style == .compact ? 10 : CommentHeaderMetrics.sortHorizontalPadding)
                .padding(.vertical, style == .compact ? 5 : CommentHeaderMetrics.controlVerticalPadding).frame(
                    minHeight: style == .compact ? 28 : CommentHeaderMetrics.controlMinHeight
                ).biliRegularGlassEffect(interactive: isInteractive, in: Capsule())
                .padding(.vertical, hitExpansion).contentShape(Rectangle()).padding(.vertical, -hitExpansion)
                .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: selectedSort)
        } primaryAction: {
            selectSort(selectedSort.toggled)
        }.buttonStyle(.plain).menuIndicator(.hidden).disabled(!isInteractive).sensoryFeedback(
            .selection, trigger: selectedSort
        ).accessibilityIdentifier("comments.sort").accessibilityLabel("评论排序").accessibilityValue(selectedSort.title)
            .accessibilityHint("轻点切换最热或最新评论，长按打开排序菜单")
    }
}

nonisolated enum CommentInlineReplyExpandPolicy {
    static let storageKey = "cc.bili.comments.inlineReplyExpandThreshold.v1"
    static let maximumEmbeddedPreviewCount = 3
    static let supportedThresholds = [1, 2, 3]
    static let defaultThreshold = 2
    struct Resolution<Reply> {
        let visibleReplies: [Reply]
        let isFullyExpandedInline, showsReplyCountAction: Bool
    }
    static func normalizedThreshold(_ value: Int?) -> Int {
        guard let value, supportedThresholds.contains(value) else { return defaultThreshold }
        return value
    }
    static func resolve<Reply>(embeddedReplies: [Reply], visibleReplyCount: Int, threshold: Int) -> Resolution<Reply> {
        let previewLimit = normalizedThreshold(threshold)
        let clampedCount = max(visibleReplyCount, 0)
        let visibleReplies = Array(embeddedReplies.prefix(previewLimit))
        let isFullyExpandedInline =
            clampedCount > 0 && clampedCount <= previewLimit && !embeddedReplies.isEmpty
            && embeddedReplies.count >= clampedCount
        return Resolution(
            visibleReplies: visibleReplies, isFullyExpandedInline: isFullyExpandedInline,
            showsReplyCountAction: !isFullyExpandedInline && clampedCount > 0)
    }
    static func needsPreviewHydration(embeddedReplyCount: Int, visibleReplyCount: Int, threshold: Int) -> Bool {
        let targetCount = min(normalizedThreshold(threshold), max(visibleReplyCount, 0))
        return targetCount > 0 && embeddedReplyCount < targetCount
    }
}

nonisolated enum CommentReplyPreviewContainerMetrics {
    static let cornerRadius: CGFloat = 12
    static let horizontalPadding: CGFloat = 11
    static let verticalPadding: CGFloat = 8
    static let minimumHitHeight: CGFloat = 44
}

struct CommentReplyPreviewContainer<Content: View>: View {
    #if os(macOS)
    private var appTintColor: Color { .accentColor }
    #else
    @Environment(\.appThemeTintColor) private var appTintColor
    #endif
    let replyCount: Int
    let isUpReplied, showsPreview, showsReplyCountAction: Bool
    let showReplies: (() -> Void)?
    let content: Content
    init(
        replyCount: Int, isUpReplied: Bool = false, showsPreview: Bool, showsReplyCountAction: Bool = true,
        showReplies: (() -> Void)? = nil, @ViewBuilder content: () -> Content
    ) {
        self.replyCount = replyCount
        self.isUpReplied = isUpReplied
        self.showsPreview = showsPreview
        self.showsReplyCountAction = showsReplyCountAction
        self.showReplies = showReplies
        self.content = content()
    }
    var body: some View {
        let shape = RoundedRectangle(
            cornerRadius: CommentReplyPreviewContainerMetrics.cornerRadius, style: .continuous)
        VStack(alignment: .leading, spacing: showsPreview && showsReplyCountAction ? 4 : 0) {
            if showsPreview {
                VStack(alignment: .leading, spacing: 4) { content }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if showsReplyCountAction { replyCountAction }
        }
        .padding(.horizontal, CommentReplyPreviewContainerMetrics.horizontalPadding)
        .padding(.top, showsPreview ? CommentReplyPreviewContainerMetrics.verticalPadding : 2)
        .padding(.bottom, showsReplyCountAction ? 3 : CommentReplyPreviewContainerMetrics.verticalPadding)
        .background(previewFill.opacity(0.62), in: shape)
        .contentShape(shape)
    }
    private var previewFill: Color {
        #if os(macOS)
        Color(nsColor: .controlBackgroundColor)
        #else
        Color(uiColor: .secondarySystemFill)
        #endif
    }
    @ViewBuilder private var replyCountAction: some View {
        #if os(macOS)
        let actionColor: Color = isUpReplied ? appTintColor : .secondary
        #else
        let actionColor = isUpReplied ? appTintColor : CommentPalette.replyAction
        #endif
        let label = CommentInlineActionLabel(
            title: replyCountTitle,
            systemImage: "bubble.left.and.bubble.right",
            showsTrailingChevron: true,
            fillsMaxWidth: true
        ).foregroundStyle(actionColor)
        if let showReplies {
            Button(action: showReplies) { label }.buttonStyle(.plain)
        } else {
            label
        }
    }
    private var replyCountTitle: String { Self.replyCountTitle(replyCount: replyCount, isUpReplied: isUpReplied) }
    nonisolated static func replyCountTitle(replyCount: Int, isUpReplied: Bool) -> String {
        if isUpReplied { return replyCount > 1 ? "UP主等人 · 共 \(replyCount) 条回复" : "UP主 · 共 1 条回复" }
        return "共 \(replyCount) 条回复"
    }
}

struct CommentInlineActionLabel: View {
    static let minimumHitHeight: CGFloat = 44
    let title, systemImage: String
    var showsTrailingChevron = false
    var fillsMaxWidth = false
    var body: some View {
        HStack(spacing: 4) {
            Label(title, systemImage: systemImage)
                .font(.footnote.weight(.medium))
                .monospacedDigit()
                .labelStyle(.titleAndIcon)
                .lineLimit(1)
                .minimumScaleFactor(0.86)
            if showsTrailingChevron {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
            if fillsMaxWidth {
                Spacer(minLength: 4)
            }
        }
        .frame(maxWidth: fillsMaxWidth ? .infinity : nil, minHeight: 34, alignment: .leading)
        .padding(.vertical, 5)
        .contentShape(Rectangle())
        .padding(.vertical, -5)
    }
}

enum CommentRowMetrics {
    static let avatarSize: CGFloat = 34
    static let replyRootAvatarSize: CGFloat = 36
    static let subReplyAvatarSize: CGFloat = 30
    static let nestedSubReplyAvatarSize: CGFloat = 28
    static let avatarSpacing: CGFloat = 10
    static let contentLeadingOffset: CGFloat = avatarSize + avatarSpacing
    static let subReplyContentLeadingOffset: CGFloat = subReplyAvatarSize + avatarSpacing
    static let nestedSubReplyContentLeadingOffset: CGFloat = nestedSubReplyAvatarSize + avatarSpacing
}

struct CommentPinnedBadge: View {
    #if os(macOS)
    private var appTintColor: Color { .accentColor }
    #else
    @Environment(\.appThemeTintColor) private var appTintColor
    #endif
    var body: some View {
        Text("置顶").font(.caption2.weight(.semibold)).foregroundStyle(appTintColor).padding(.horizontal, 5).padding(
            .vertical, 1.5
        ).background(appTintColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .accessibilityLabel("置顶评论")
    }
}

struct CommentUpLikedBadge: View {
    #if os(macOS)
    private var appTintColor: Color { .accentColor }
    #else
    @Environment(\.appThemeTintColor) private var appTintColor
    #endif
    var body: some View {
        Text("UP主觉得很赞").font(.caption2.weight(.medium)).foregroundStyle(appTintColor).padding(.horizontal, 7).padding(
            .vertical, 2.5
        ).background(appTintColor.opacity(0.1), in: Capsule())
    }
}

struct CommentRowLayout<Avatar: View, Header: View, BodyContent: View, Media: View, Reply: View>: View {
    let avatar: Avatar
    let header: Header
    let bodyContent: BodyContent
    let media: Media
    let reply: Reply
    let showsUpLikedBadge: Bool
    let fullRowReplyAction: (() -> Void)?
    let fullRowReplyAccessibilityLabel: String
    init(
        showsUpLikedBadge: Bool = false, fullRowReplyAction: (() -> Void)? = nil,
        fullRowReplyAccessibilityLabel: String = "回复评论", @ViewBuilder avatar: () -> Avatar,
        @ViewBuilder header: () -> Header, @ViewBuilder bodyContent: () -> BodyContent, @ViewBuilder media: () -> Media,
        @ViewBuilder reply: () -> Reply
    ) {
        self.avatar = avatar()
        self.header = header()
        self.bodyContent = bodyContent()
        self.media = media()
        self.reply = reply()
        self.showsUpLikedBadge = showsUpLikedBadge
        self.fullRowReplyAction = fullRowReplyAction
        self.fullRowReplyAccessibilityLabel = fullRowReplyAccessibilityLabel
    }
    var body: some View {
        DynamicCommentFullRowReplyTarget(action: fullRowReplyAction, accessibilityLabel: fullRowReplyAccessibilityLabel)
        {
            HStack(alignment: .top, spacing: CommentRowMetrics.avatarSpacing) {
                avatar
                VStack(alignment: .leading, spacing: 0) {
                    header
                    bodyContent.padding(.top, 4)
                    if showsUpLikedBadge { CommentUpLikedBadge().padding(.top, 6) }
                    media.padding(.top, 8)
                    reply.padding(.top, 8)
                }.frame(maxWidth: .infinity, alignment: .leading).layoutPriority(1)
            }.padding(.vertical, 13)
        }
    }
}

struct DynamicCommentFullRowReplyTarget<Content: View>: View {
    let action: (() -> Void)?
    let accessibilityLabel: String
    @ViewBuilder let content: () -> Content
    init(action: (() -> Void)?, accessibilityLabel: String, @ViewBuilder content: @escaping () -> Content) {
        self.action = action
        self.accessibilityLabel = accessibilityLabel
        self.content = content
    }
    var body: some View {
        ZStack(alignment: .topLeading) {
            if let action {
                Button(action: action) {
                    HStack(spacing: 0) { Spacer(minLength: 0) }.frame(
                        maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading
                    ).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel(accessibilityLabel).accessibilityHint("轻点以回复")
                    .accessibilityIdentifier("dynamic.comment.reply.fullRow")
            }
            content().zIndex(1)
        }.frame(maxWidth: .infinity, minHeight: action == nil ? nil : 44, alignment: .topLeading)
        #if !os(macOS)
        .dynamicCommentHitArea(.reply)
        #endif
    }
}


extension CommentInlineReplyExpandPolicy.Resolution: Equatable where Reply: Equatable {}

#if os(macOS)
private extension View {
    @ViewBuilder func biliRegularGlassEffect<S: Shape>(interactive: Bool, in shape: S) -> some View {
        modifier(MacCommentGlassAdapter(shape: shape, interactive: interactive))
    }
}
private struct MacCommentGlassAdapter<S: Shape>: ViewModifier {
    let shape: S, interactive: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    func body(content: Content) -> some View {
        if #available(macOS 26, *), !reduceTransparency {
            content.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        } else {
            content.background(Color(nsColor: .controlBackgroundColor), in: shape)
                .overlay(shape.strokeBorderIfPossible(contrast == .increased ? 0.65 : 0.25))
        }
    }
}
private extension Shape {
    func strokeBorderIfPossible(_ opacity: Double) -> some View {
        stroke(Color.secondary.opacity(opacity), lineWidth: 1).allowsHitTesting(false)
    }
}
#endif

@MainActor final class CommentReplyPreviewHydrator {
    let maxConcurrent: Int
    let maxQueuedCount: Int
    let minRequestInterval: Duration
    private var generation: Int = 0
    private var attemptedIDs: Set<Int> = []
    private var pendingQueue: [(id: Int, work: @MainActor () async -> Void)] = []
    private var activeTasks: [Int: Task<Void, Never>] = [:]
    private var lastLaunchInstant: ContinuousClock.Instant?
    init(maxConcurrent: Int = 2, maxQueuedCount: Int = 8, minRequestInterval: Duration = .milliseconds(120)) {
        self.maxConcurrent = max(1, maxConcurrent)
        self.maxQueuedCount = max(1, maxQueuedCount)
        self.minRequestInterval = minRequestInterval
    }
    deinit { for task in activeTasks.values { task.cancel() } }
    func enqueue(rootID: Int, work: @escaping @MainActor () async -> Void) {
        guard rootID > 0, !attemptedIDs.contains(rootID) else { return }
        if pendingQueue.count >= maxQueuedCount {
            let dropped = pendingQueue.removeFirst()
            attemptedIDs.remove(dropped.id)
        }
        attemptedIDs.insert(rootID)
        pendingQueue.append((id: rootID, work: work))
        drainIfNeeded()
    }
    func reset() {
        generation &+= 1
        for task in activeTasks.values { task.cancel() }
        activeTasks.removeAll()
        pendingQueue.removeAll()
        attemptedIDs.removeAll()
        lastLaunchInstant = nil
    }
    private func drainIfNeeded() {
        let clock = ContinuousClock()
        while activeTasks.count < maxConcurrent, !pendingQueue.isEmpty {
            let entry = pendingQueue.removeFirst()
            let currentGeneration = generation
            let now = clock.now
            let delay: Duration
            if let lastLaunchInstant {
                let earliestNext = lastLaunchInstant + minRequestInterval
                delay = earliestNext > now ? (earliestNext - now) : .zero
            } else {
                delay = .zero
            }
            lastLaunchInstant = now + delay
            activeTasks[entry.id] = Task { @MainActor [weak self] in
                defer {
                    if let self, self.generation == currentGeneration {
                        self.activeTasks[entry.id] = nil
                        self.drainIfNeeded()
                    }
                }
                if delay > .zero { try? await Task.sleep(for: delay) }
                guard let self, self.generation == currentGeneration, !Task.isCancelled else { return }
                await entry.work()
            }
        }
    }
}

/// Scroll container visibility, never lazy prefetch/onAppear, triggers at most one request per page token.
struct SharedCommentPageGate<Token: Equatable> {
    private var lastRequested: Token?
    mutating func requestIfVisible(_ visible: Bool, token: Token, canLoad: Bool) -> Bool {
        guard visible, canLoad, lastRequested != token else { return false }
        lastRequested = token
        return true
    }
}

struct CommentVisibleTail<Token: Equatable>: View {
    let token: Token
    var canLoad: Bool
    let load: () -> Void
    @State private var visible = false
    @State private var gate = SharedCommentPageGate<Token>()
    var body: some View {
        Color.clear.frame(height: 20).accessibilityHidden(true)
            .onScrollVisibilityChange(threshold: 0.10) { isVisible in
                visible = isVisible
                trigger()
            }
            .onChange(of: token) { _, _ in trigger() }
            .onChange(of: canLoad) { _, _ in trigger() }
    }
    private func trigger() {
        if gate.requestIfVisible(visible, token: token, canLoad: canLoad) { load() }
    }
}
struct ReplyPreviewRow: View {
    #if os(macOS)
    var contentOwnerMID: Int? = nil
    #else
    @Environment(\.commentContentOwnerMID) private var contentOwnerMID
    #endif
    let reply: SharedTreeReply
    var isFullyExpandedInline = false
    var longPressActionsEnabled = false
    let replyToComment: ((SharedTreeReply) -> Void)?
    let showReplies: () -> Void
    var body: some View {
        #if os(macOS)
        let isOwner = (contentOwnerMID ?? 0) > 0 && reply.member?.mid.flatMap(Int.init) == contentOwnerMID
        Button(action: showReplies) {
            SharedMacCommentText(content: reply.content?.message, leadingName: reply.member?.uname ?? "未知用户",
                showsLeadingUPBadge: isOwner, typographyRole: .metadata)
                .lineLimit(isFullyExpandedInline ? nil : 2).fixedSize(horizontal: false, vertical: true)
        }.buttonStyle(.plain)
            .contextMenu {
                if let replyToComment { Button("回复") { replyToComment(reply) } }
                if let message = reply.content?.message { Button("复制评论") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(message, forType: .string) } }
            }
        #else
        let isOwner = (contentOwnerMID ?? 0) > 0 && reply.member?.videoOwner?.mid == contentOwnerMID
        let replyAction = replyToComment.map { action in { action(reply) } }
        CommentBodyText(
            content: reply.content, font: .caption, textColor: CommentPalette.bodyText, emoteSize: 18,
            leadingName: reply.member?.uname ?? "未知用户", leadingNameColor: CommentPalette.previewAuthorName,
            showsLeadingUPBadge: isOwner, showsLinkButtons: false, typographyRole: .metadata,
            leadingNameTypographyRole: .commentPreviewAuthor, onNonLinkTap: showReplies
        ).lineLimit(isFullyExpandedInline ? nil : 2).fixedSize(horizontal: false, vertical: true).commentActionsMenu(
            longPressEnabled: longPressActionsEnabled, text: reply.content?.message, copyTitle: "复制评论",
            replyAction: replyAction, comment: reply)
        #endif
    }
}


#if os(macOS)
/// Native AppKit fallback for UIKit's attributed/emote display: preserve name/content
/// typography roles, accent badge, links, and selection rather than a single plain string.
struct SharedMacCommentText: View {
    let content: String?
    var leadingName: String? = nil
    var showsLeadingUPBadge = false
    let typographyRole: AppTypography.Role
    var body: some View {
        let name = leadingName.map { Text($0 + "：").font(MacDetailType.font(.commentPreviewAuthor, weight: .medium)).foregroundColor(.secondary) } ?? Text("")
        let badge = showsLeadingUPBadge ? Text("UP ").foregroundColor(.accentColor) : Text("")
        let message = Text(content ?? "").font(MacDetailType.font(typographyRole))
        (name + badge + message).multilineTextAlignment(.leading)
    }
}
#endif

struct CommentAvatar: View {
    #if !os(macOS)
    @Environment(\.isOffscreenCommentHeightMeasurement) private var isOffscreenMeasurement
    #endif
    let urlString: String?
    let owner: VideoOwner?
    let size: CGFloat
    init(urlString: String?, owner: VideoOwner? = nil, size: CGFloat) {
        self.urlString = urlString
        self.owner = owner
        self.size = size
    }
    var body: some View {
        #if os(macOS)
        if let owner, owner.mid > 0, let url = URL(string: "https://space.bilibili.com/\(owner.mid)") {
            Link(destination: url) { avatarImage }.buttonStyle(.plain).accessibilityLabel("查看 \(owner.name) 的个人主页")
        } else { avatarImage }
        #else
        if isOffscreenMeasurement {
            Color.clear.frame(width: size, height: size)
        } else {
            Group {
                if let owner {
                    VideoOwnerRouteLink(owner: owner) { avatarImage }.accessibilityLabel("查看 \(owner.name) 的个人主页")
                } else {
                    avatarImage
                }
            }.dynamicCommentHitArea(.control)
        }
        #endif
    }
    private var avatarImage: some View {
        #if os(macOS)
        MacDetailAvatar(rawURL: urlString, size: size)
        #else
        let pixelSize = Int(size * 3)
        return AvatarRemoteImage(urlString: urlString, pixelSize: pixelSize, displayCachePolicy: .retained) {
            Image(systemName: "person.crop.circle.fill").font(.system(size: size * 0.9)).foregroundStyle(.tertiary)
        }.frame(width: size, height: size).clipShape(Circle())
        #endif
    }
}

struct CommentAuthorIdentity: View {
    #if os(macOS)
    var contentOwnerMID: Int? = nil
    private var appTintColor: Color { .accentColor }
    #else
    @Environment(\.commentContentOwnerMID) private var contentOwnerMID
    @Environment(\.appThemeTintColor) private var appTintColor
    #endif
    let name: String
    let owner: VideoOwner?
    var isVIP: Bool = false
    private var showsUPBadge: Bool {
        guard let contentOwnerMID, contentOwnerMID > 0 else { return false }
        return owner?.mid == contentOwnerMID
    }
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            #if os(macOS)
            Text(name).font(MacDetailType.font(.commentAuthor, weight: .semibold)).lineLimit(1).truncationMode(.tail)
            if showsUPBadge { Text("UP").font(.caption2.weight(.semibold)).foregroundStyle(appTintColor) }
            #else
            Text(name).appTypography(.commentAuthor, fallback: .subheadline.weight(.semibold)).foregroundStyle(
                CommentPalette.authorName
            ).lineLimit(1).truncationMode(.tail)
            if showsUPBadge {
                BilibiliUPBadge(size: 15, color: appTintColor).alignmentGuide(.firstTextBaseline) { dimensions in
                    dimensions[.bottom] - 3
                }
            }
            #endif
        }
    }
}

enum CompactDynamicImageMosaicMetrics {
    static let spacing: CGFloat = 6
    static let compactWidth: CGFloat = 270
    /// 评论区多图缩略图最大宽度上限：防止在 Duo 内屏竖屏（~585pt）或 iPad 宽屏上按整栏宽度等比放大至占满半屏，
    /// 同时保证在窄栏/普通竖屏下按可用宽度自适应收缩。
    static let maxMultiImageWidth: CGFloat = 300
    static let groupCornerRadius: CGFloat = 8
}

struct CommentImageButton: View {
    private let visibleImages: [DynamicImageItem]
    init(images: [DynamicImageItem], transitionScope: String) {
        self.visibleImages = images.filter { $0.normalizedURL != nil }
        _ = transitionScope
    }
    var body: some View {
        if !visibleImages.isEmpty {
            #if os(macOS)
            MacCommentImageMosaic(images: visibleImages).padding(.top, 2)
            #else
            CompactDynamicImageMosaicGrid(
                images: visibleImages, accessibilityName: "图片", placeholderFill: VideoDetailTheme.secondarySurface
            ).padding(.top, 2)
            #endif
        }
    }
}


struct ZoomyImagePreviewItem: Identifiable, Equatable {
    let id: String
    let thumbnailURL, fallbackURL, viewerURL: URL?
    let mediaBadgeText: String?
    let liveVideoURL: URL?
    let aspectRatio: CGFloat?
    let originalPixelSize: CGSize?
    init(
        id: String, thumbnailURL: URL? = nil, fallbackURL: URL? = nil, viewerURL: URL? = nil,
        mediaBadgeText: String? = nil, liveVideoURL: URL? = nil, aspectRatio: CGFloat? = nil,
        originalPixelSize: CGSize? = nil
    ) {
        self.id = id
        self.thumbnailURL = thumbnailURL
        self.fallbackURL = fallbackURL
        self.viewerURL = viewerURL
        self.mediaBadgeText = mediaBadgeText
        self.liveVideoURL = liveVideoURL
        self.aspectRatio = aspectRatio
        self.originalPixelSize = originalPixelSize.flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil }
    }
    private var preferredURL: URL? { viewerURL ?? fallbackURL ?? thumbnailURL }
    var displayURL: URL? {
        guard let preferredURL else { return nil }
        return URL(string: preferredURL.absoluteString.biliImageOriginalURL()) ?? preferredURL
    }
    func loadingURL(targetPixelSize: Int, requestsOriginal: Bool = false) -> URL? {
        guard let originalURL = displayURL else { return nil }
        guard !requestsOriginal, !needsOriginalMedia,
            originalPixelSize.map({ max($0.width, $0.height) > CGFloat(targetPixelSize) }) != false,
            let host = originalURL.host?.lowercased(), host == "hdslb.com" || host.hasSuffix(".hdslb.com")
        else { return originalURL }
        let limit = max(targetPixelSize, 1)
        return URL(string: originalURL.absoluteString + "@\(limit)w_\(limit)h_0e.webp") ?? originalURL
    }
    var resolvedAspectRatio: CGFloat? {
        if let aspectRatio, aspectRatio > 0 { return aspectRatio }
        guard let ratio = preferredURL?.absoluteString.biliImageURLAspectRatio, ratio > 0 else { return nil }
        return CGFloat(ratio)
    }
    var isAnimatedGIF: Bool {
        mediaBadgeText?.caseInsensitiveCompare("GIF") == .orderedSame
            || preferredURL?.absoluteString.lowercased().contains(".gif") == true
    }
    var isLiveImage: Bool { mediaBadgeText?.caseInsensitiveCompare("LIVE") == .orderedSame || liveVideoURL != nil }
    var needsOriginalMedia: Bool { isAnimatedGIF || isLiveImage }
}

struct CompactDynamicImageDisplayItem: Identifiable {
    let id: String
    let index: Int
    let image: DynamicImageItem
    let aspectRatio: CGFloat
    var isLongImage: Bool { image.isLongImage || aspectRatio < 0.62 }
}

enum CompactDynamicImageDisplayItems {
    static func make(from images: [DynamicImageItem], limit: Int? = nil) -> [CompactDynamicImageDisplayItem] {
        let source = limit.map { Array(images.prefix($0)) } ?? images
        var seenIDs = [String: Int]()
        return source.enumerated().map { index, image in
            let normalized = image.normalizedURL
            let trimmed = image.url.trimmingCharacters(in: .whitespacesAndNewlines)
            let baseID = normalized ?? (!trimmed.isEmpty ? trimmed : "compact-image-\(index)")
            let occurrence = seenIDs[baseID, default: 0]
            seenIDs[baseID] = occurrence + 1
            let ratio: CGFloat = {
                if let width = image.width, let height = image.height, width > 0, height > 0 {
                    return max(CGFloat(width) / CGFloat(height), 0.1)
                }
                if let parsed = normalized?.biliImageURLAspectRatio { return max(CGFloat(parsed), 0.1) }
                return 1
            }()
            return CompactDynamicImageDisplayItem(
                id: occurrence == 0 ? baseID : "\(baseID)#\(occurrence)", index: index, image: image, aspectRatio: ratio
            )
        }
    }
    static func previewItems(from displayItems: [CompactDynamicImageDisplayItem]) -> [ZoomyImagePreviewItem] {
        displayItems.compactMap { item in
            guard let normalized = item.image.normalizedURL, let url = URL(string: normalized) else { return nil }
            return ZoomyImagePreviewItem(
                id: item.id, fallbackURL: url,
                viewerURL: item.image.normalizedAnimatedImageURL.flatMap(URL.init(string:)) ?? url,
                mediaBadgeText: item.image.mediaBadgeText,
                liveVideoURL: item.image.normalizedLiveVideoURL.flatMap(URL.init(string:)),
                aspectRatio: item.aspectRatio, originalPixelSize: item.image.originalPixelSize)
        }
    }
}

#if os(macOS)
/// AppKit presentation only. Use the same URL/cache/headers as the mobile image loader
/// rather than AsyncImage's implicit session. Never retain account credentials.
private enum MacPublicImageStore {
    static let session = URLSession(configuration: SharedBiliImageTransport.configuration(
        cache: URLCache(memoryCapacity: 32 * 1024 * 1024, diskCapacity: 0, directory: nil)))
    static func image(at url: URL, limit: Int) async throws -> CGImage {
        guard url.scheme?.lowercased() == "https", url.host != nil, url.user == nil, url.password == nil else {
            throw URLError(.unsupportedURL)
        }
        let (data, response) = try await session.data(from: url)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
            let source = CGImageSourceCreateWithData(data as CFData, nil),
            let result = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: limit] as CFDictionary) else { throw URLError(.cannotDecodeContentData) }
        return result
    }
}

struct MacPublicMediaImage<Content: View>: View {
    let url: URL?
    var fallback: URL? = nil
    let pixelLimit: Int
    @ViewBuilder let content: (AsyncImagePhase) -> Content
    @State private var phase = AsyncImagePhase.empty
    private struct Key: Hashable { let url, fallback: URL?; let limit: Int }
    var body: some View {
        content(phase).task(id: Key(url: url, fallback: fallback, limit: pixelLimit)) {
            phase = .empty
            do {
                let bitmap: CGImage
                do {
                    guard let url else { throw URLError(.badURL) }
                    bitmap = try await MacPublicImageStore.image(at: url, limit: pixelLimit)
                } catch {
                    try Task.checkCancellation()
                    guard let fallback, fallback != url else { throw error }
                    bitmap = try await MacPublicImageStore.image(at: fallback, limit: pixelLimit)
                }
                try Task.checkCancellation()
                phase = .success(Image(decorative: bitmap, scale: 1))
            } catch {
                if !Task.isCancelled { phase = .failure(error) }
            }
        }
    }
}

/// Same preview item identity, fallback and paging input as the mobile Zoomy viewer.
/// Only the presentation surface differs: AppKit window sheet instead of a UIKit controller.
private struct MacCommentImageMosaic: View {
    let images: [DynamicImageItem]
    @State private var selected: ZoomyImagePreviewItem?
    private var all: [ZoomyImagePreviewItem] {
        CompactDynamicImageDisplayItems.previewItems(from: CompactDynamicImageDisplayItems.make(from: images))
            .filter { $0.displayURL?.scheme?.lowercased() == "https" }
    }
    var body: some View {
        let items = all
        let count = min(items.count, 9)
        let columns = count == 1 ? 1 : count <= 4 ? 2 : 3
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: CompactDynamicImageMosaicMetrics.spacing), count: columns),
            alignment: .leading, spacing: CompactDynamicImageMosaicMetrics.spacing) {
            ForEach(Array(items.prefix(9))) { item in
                Button {
                    selected = item
                } label: {
                    MacPublicMediaImage(url: item.loadingURL(targetPixelSize: 320), fallback: item.displayURL, pixelLimit: 320) { phase in
                        switch phase {
                        case .success(let image): image.resizable().scaledToFit()
                        case .failure: Label("图片加载失败", systemImage: "exclamationmark.triangle").font(.caption)
                        default: Color.secondary.opacity(0.12).overlay(Image(systemName: "photo"))
                        }
                    }.frame(maxWidth: .infinity).frame(height: count == 1 ? 144 : 82)
                        .clipShape(RoundedRectangle(cornerRadius: CompactDynamicImageMosaicMetrics.groupCornerRadius))
                }.buttonStyle(.plain).accessibilityLabel("查看图片")
            }
        }.frame(maxWidth: CompactDynamicImageMosaicMetrics.maxMultiImageWidth, alignment: .leading)
        .sheet(item: $selected) { item in
            MacCommentImageViewer(items: items, start: item)
        }
    }
}

private struct MacCommentImageViewer: View {
    @Environment(\.dismiss) var dismiss
    let items: [ZoomyImagePreviewItem]
    let start: ZoomyImagePreviewItem
    @State private var page = 0
    @State private var zoom = false
    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Button { page -= 1 } label: { Image(systemName: "chevron.left") }.disabled(page == 0).accessibilityLabel("上一张")
                Text("\(page + 1) / \(items.count)").monospacedDigit()
                Button { page += 1 } label: { Image(systemName: "chevron.right") }.disabled(page + 1 >= items.count).accessibilityLabel("下一张")
                Spacer()
                Button(zoom ? "适合窗口" : "放大") { zoom.toggle() }
                if #available(macOS 26, *) {
                    Button("完成") { dismiss() }.buttonStyle(.glass).buttonBorderShape(.capsule).keyboardShortcut(.cancelAction)
                } else {
                    Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
            if items.indices.contains(page) {
                let item = items[page]
                GeometryReader { proxy in
                    ScrollView([.horizontal, .vertical]) {
                        MacPublicMediaImage(url: item.displayURL, pixelLimit: 4096) { phase in
                            switch phase {
                            case .success(let image): image.resizable().scaledToFit()
                            case .failure: ContentUnavailableView("图片加载失败", systemImage: "photo")
                            default: ProgressView()
                            }
                        }.frame(width: proxy.size.width * (zoom ? 2 : 1), height: proxy.size.height * (zoom ? 2 : 1))
                    }
                }
            }
        }.padding().frame(minWidth: 380, idealWidth: 640, minHeight: 280, idealHeight: 480)
        .onAppear { page = items.firstIndex(where: { $0.id == start.id }) ?? 0 }
        .onChange(of: page) { _, _ in zoom = false }
    }
}
#endif

struct SharedArticlePreviewText: View {
    let article: DynamicArticle
    var body: some View {
        Group {
            Text(article.title).font(.headline).foregroundStyle(.primary).lineLimit(2)
            if let summary = article.summary, summary != article.title {
                Text(summary).font(.subheadline).foregroundStyle(.secondary).lineLimit(3)
            }
        }
    }
}

struct DynamicForwardUnavailableView: View {
    private var surface: Color {
        #if os(macOS)
        Color(nsColor: .controlBackgroundColor)
        #else
        Color(.tertiarySystemGroupedBackground)
        #endif
    }
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle").font(.caption.weight(.semibold))
            Text("原动态不可见或已删除").font(.footnote)
        }.foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(9).background(
            surface
        ).clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}
