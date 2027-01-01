import Combine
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
    enum Style { case standard, compact, desktop }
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
            }.font(style == .standard ? .subheadline.weight(.medium) : .caption.weight(.medium)).foregroundStyle(
                CommentControlForegroundPolicy.color(isEnabled: isInteractive, colorScheme: colorScheme)
            ).fixedSize().padding(.horizontal, style == .standard ? CommentHeaderMetrics.sortHorizontalPadding : 10)
                .padding(.vertical, style == .standard ? CommentHeaderMetrics.controlVerticalPadding : 5).frame(
                    minHeight: style == .desktop ? 36 : (style == .compact ? 28 : CommentHeaderMetrics.controlMinHeight)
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
    static func effectiveReplyCount(reportedReplyCount: Int?, embeddedReplyCount: Int) -> Int {
        max(reportedReplyCount ?? 0, max(embeddedReplyCount, 0))
    }
    static func needsPreviewHydration(embeddedReplyCount: Int, visibleReplyCount: Int, threshold: Int) -> Bool {
        let targetCount = min(normalizedThreshold(threshold), max(visibleReplyCount, 0))
        return targetCount > 0 && embeddedReplyCount < targetCount
    }
}

nonisolated struct CommentLikeDisplayState: Equatable, Sendable {
    let isLiked: Bool
    let likeCount: Int
    func toggled() -> Self { Self(isLiked: !isLiked, likeCount: max(0, likeCount + (isLiked ? -1 : 1))) }
}

nonisolated struct CommentLikeEntryKey: Hashable, Sendable {
    let accountScope, oid: String
    let type, rpid: Int
}

@MainActor final class CommentLikeStateStore {
    static let shared = CommentLikeStateStore()
    private static let maximumEntryCount = 512
    private var overrides: [CommentLikeEntryKey: CommentLikeDisplayState] = [:]
    private var insertionOrder: [CommentLikeEntryKey] = []
    private var inFlightKeys: Set<CommentLikeEntryKey> = []
    private var dislikedKeys: Set<CommentLikeEntryKey> = []
    let didChange = PassthroughSubject<(key: CommentLikeEntryKey, state: CommentLikeDisplayState), Never>()
    let didChangeDislike = PassthroughSubject<(key: CommentLikeEntryKey, isDisliked: Bool), Never>()
    init() {}
    func resolvedState(isLiked: Bool, likeCount: Int, key: CommentLikeEntryKey?) -> CommentLikeDisplayState {
        if let key, let override = overrides[key] { return override }
        return CommentLikeDisplayState(isLiked: isLiked, likeCount: max(0, likeCount))
    }
    func resolvedState(for comment: Comment, key: CommentLikeEntryKey?) -> CommentLikeDisplayState {
        resolvedState(isLiked: comment.likeState == 1, likeCount: comment.like ?? 0, key: key)
    }
    func setOverride(_ state: CommentLikeDisplayState, for key: CommentLikeEntryKey) {
        let existed = overrides[key] != nil
        overrides[key] = state
        if state.isLiked { setDisliked(false, for: key, comment: nil) }
        if !existed {
            insertionOrder.append(key)
            if insertionOrder.count > Self.maximumEntryCount {
                let evicted = insertionOrder.removeFirst()
                overrides.removeValue(forKey: evicted)
            }
        }
        didChange.send((key: key, state: state))
    }
    func removeOverride(for key: CommentLikeEntryKey, fallbackState: CommentLikeDisplayState? = nil) {
        let removed = overrides.removeValue(forKey: key) != nil
        if removed { insertionOrder.removeAll { $0 == key } }
        if let fallbackState { didChange.send((key: key, state: fallbackState)) }
    }
    func isDisliked(for key: CommentLikeEntryKey?) -> Bool {
        guard let key else { return false }
        return dislikedKeys.contains(key)
    }
    func setDisliked(_ disliked: Bool, for key: CommentLikeEntryKey, comment: Comment?) {
        let changed: Bool
        if disliked {
            changed = dislikedKeys.insert(key).inserted
            if let comment {
                let current = resolvedState(for: comment, key: key)
                if current.isLiked { setOverride(current.toggled(), for: key) }
            }
        } else {
            changed = dislikedKeys.remove(key) != nil
        }
        if changed { didChangeDislike.send((key: key, isDisliked: disliked)) }
    }
    func beginMutation(for key: CommentLikeEntryKey) -> Bool { inFlightKeys.insert(key).inserted }
    func endMutation(for key: CommentLikeEntryKey) { inFlightKeys.remove(key) }
    func isMutating(_ key: CommentLikeEntryKey?) -> Bool {
        guard let key else { return false }
        return inFlightKeys.contains(key)
    }
    func clear() {
        overrides.removeAll()
        insertionOrder.removeAll()
        inFlightKeys.removeAll()
        dislikedKeys.removeAll()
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

/// Touch presentation retains the original metrics. Only the native Mac
/// comment inspector opts in to the compact pointer-density row.
nonisolated enum CommentRowDensity {
    case touch, desktopCompact
    var avatarSpacing: CGFloat { self == .desktopCompact ? 8 : 10 }
    var verticalPadding: CGFloat { self == .desktopCompact ? 6 : 13 }
    var bodyTop: CGFloat { self == .desktopCompact ? 3 : 4 }
    var badgeTop: CGFloat { self == .desktopCompact ? 4 : 6 }
    var accessoryTop: CGFloat { self == .desktopCompact ? 4 : 8 }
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
    let density: CommentRowDensity
    let showsMedia, showsReply: Bool
    init(
        showsUpLikedBadge: Bool = false, fullRowReplyAction: (() -> Void)? = nil,
        fullRowReplyAccessibilityLabel: String = "回复评论", density: CommentRowDensity = .touch,
        showsMedia: Bool = true, showsReply: Bool = true, @ViewBuilder avatar: () -> Avatar,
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
        self.density = density
        self.showsMedia = showsMedia
        self.showsReply = showsReply
    }
    var body: some View {
        DynamicCommentFullRowReplyTarget(action: fullRowReplyAction, accessibilityLabel: fullRowReplyAccessibilityLabel)
        {
            HStack(alignment: .top, spacing: density.avatarSpacing) {
                avatar
                VStack(alignment: .leading, spacing: 0) {
                    header
                    bodyContent.padding(.top, density.bodyTop)
                    if showsUpLikedBadge { CommentUpLikedBadge().padding(.top, density.badgeTop) }
                    if showsMedia { media.padding(.top, density.accessoryTop) }
                    if showsReply { reply.padding(.top, density.accessoryTop) }
                }.frame(maxWidth: .infinity, alignment: .leading).layoutPriority(1)
            }.padding(.vertical, density.verticalPadding)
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
    init(maxConcurrent: Int = 2, maxQueuedCount: Int = 32, minRequestInterval: Duration = .milliseconds(120)) {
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

/// Match the mobile root-comment expansion preference using native SwiftUI
/// width-aware measurement; the UIKit TextKit renderer remains unchanged.
struct SharedMacCollapsibleCommentText: View {
    let content: String
    @AppStorage(CommentBodyDisplayPreference.storageKey) private var storedLimit = CommentBodyDisplayPreference.defaultLineLimit
    @State private var isExpanded = false
    @State private var collapsedSize: CGSize = .zero
    @State private var fullSize: CGSize = .zero

    private var message: some View {
        SharedMacCommentText(content: content, typographyRole: .commentBody)
            .lineSpacing(MacDetailType.bodyLineSpacing)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
    var body: some View {
        if let limit = CommentBodyDisplayPreference.collapsedLineLimit(storedLimit, canExpand: !isExpanded) {
            VStack(alignment: .leading, spacing: 3) {
                message.lineLimit(limit).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { collapsedSize = $0 }
                    .overlay(alignment: .topLeading) {
                        // Fixed vertical sizing measures the full native text at the visible row width.
                        // The overlay never affects row height, hit-testing or accessibility.
                        message.lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                            .onGeometryChange(for: CGSize.self) { $0.size } action: { fullSize = $0 }
                            .hidden().allowsHitTesting(false).accessibilityHidden(true)
                    }
                if CommentBodyDisplayPreference.isTruncated(collapsed: collapsedSize, full: fullSize) {
                    Button("展开") { isExpanded = true }
                        .buttonStyle(.plain).foregroundStyle(Color.accentColor)
                        .font(MacDetailType.font(.commentMeta)).accessibilityLabel("展开完整评论")
                }
            }
        } else {
            message.fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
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
    var strictPublicAvatar=false
    var avatarPixelLimit:Int?
    init(urlString:String?,owner:VideoOwner?=nil,size:CGFloat,
        strictPublicAvatar:Bool=false,avatarPixelLimit:Int?=nil) {
        self.urlString = urlString
        self.owner = owner
        self.size = size
        self.strictPublicAvatar=strictPublicAvatar
        self.avatarPixelLimit=avatarPixelLimit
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
        MacDetailAvatar(rawURL:urlString,size:size,pixelLimit:avatarPixelLimit ?? 240,strictPublicAvatar:strictPublicAvatar)
        #else
        let pixelSize = avatarPixelLimit ?? Int(size * 3)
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
        if preferredURL.query != nil { return preferredURL }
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
            || preferredURL.map { SharedBiliImageTransport.isGIFURLPath($0.absoluteString) } == true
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
            guard let displayString = item.image.preferredDisplayURL, let url = URL(string: displayString) else {
                return nil
            }
            let fallback = item.image.normalizedURL.flatMap(URL.init(string:)) ?? url
            return ZoomyImagePreviewItem(
                id: item.id, fallbackURL: fallback,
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
private actor MacPublicImageInFlight {
    private var tasks: [String: Task<CGImage, Error>] = [:]

    func run(key: String, operation: @escaping @Sendable () async throws -> CGImage) async throws -> CGImage {
        if let existing = tasks[key] {
            return try await existing.value
        }
        let task = Task<CGImage, Error> {
            try await operation()
        }
        tasks[key] = task
        defer { tasks[key] = nil }
        return try await task.value
    }
}

enum MacPublicImageStore {
    private static let cacheDirectory: URL? = {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("CiliciliMacImageCache", isDirectory: true)
    }()
    private static let cache = URLCache(
        memoryCapacity: SharedBiliImageTransport.desktopMemoryCapacity,
        diskCapacity: 128 * 1024 * 1024,
        directory: cacheDirectory
    )
    private static let decodedCache: NSCache<NSString, CGImage> = {
        let store = NSCache<NSString, CGImage>()
        store.totalCostLimit = 128 * 1024 * 1024
        store.countLimit = 400
        return store
    }()
    private static let animatedDataCache: NSCache<NSString, NSData> = {
        let store = NSCache<NSString, NSData>()
        store.totalCostLimit = 48 * 1024 * 1024
        store.countLimit = 32
        return store
    }()
    private static let inFlight = MacPublicImageInFlight()
    static let session = URLSession(configuration: SharedBiliImageTransport.configuration(cache: cache))
    static func cacheUsage() -> (memoryBytes: Int, diskBytes: Int) {
        (cache.currentMemoryUsage, cache.currentDiskUsage)
    }
    /// Current visible bitmaps and tasks retain their own ownership, and a new
    /// authorized image response may populate this cache again after clearing.
    static func clearCache() {
        decodedCache.removeAllObjects()
        animatedDataCache.removeAllObjects()
        cache.removeAllCachedResponses()
    }
    private final class BoundedMacImageDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let maxBytes: Int
        private let lock = NSLock()
        private var exceededLimit = false
        private var receivedBytes = 0
        init(maxBytes: Int) { self.maxBytes = maxBytes }
        var didExceedLimit: Bool { lock.withLock { exceededLimit } }
        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            guard let http = response as? HTTPURLResponse else {
                completionHandler(.cancel)
                return
            }
            if http.expectedContentLength > 0 && http.expectedContentLength > Int64(maxBytes) {
                lock.withLock { exceededLimit = true }
                completionHandler(.cancel)
                return
            }
            completionHandler(.allow)
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let shouldCancel = lock.withLock { () -> Bool in
                if exceededLimit || receivedBytes + data.count > maxBytes {
                    exceededLimit = true
                    return true
                }
                receivedBytes += data.count
                return false
            }
            if shouldCancel { dataTask.cancel() }
        }
    }
    static func cachedAnimatedData(
        at url: URL?, maxBytes: Int = SharedBiliImageTransport.inlineGIFAutoplayMaxBytes
    ) -> Data? {
        guard let url, url.scheme?.lowercased() == "https", url.host != nil, url.user == nil, url.password == nil,
              let data = animatedDataCache.object(forKey: url.absoluteString as NSString) as Data?,
              data.count <= maxBytes
        else { return nil }
        return data
    }
    static func animatedData(
        at url: URL, maxBytes: Int = SharedBiliImageTransport.inlineGIFAutoplayMaxBytes
    ) async throws -> Data? {
        guard url.scheme?.lowercased() == "https", url.host != nil, url.user == nil, url.password == nil else {
            throw URLError(.unsupportedURL)
        }
        let cacheKey = url.absoluteString as NSString
        if let cached = animatedDataCache.object(forKey: cacheKey) as Data? {
            return cached.count <= maxBytes ? cached : nil
        }
        let delegate = BoundedMacImageDelegate(maxBytes: maxBytes)
        do {
            let (data, response) = try await session.data(from: url, delegate: delegate)
            try Task.checkCancellation()
            if delegate.didExceedLimit || data.count > maxBytes { return nil }
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetCount(source) > 1
            else { return nil }
            animatedDataCache.setObject(data as NSData, forKey: cacheKey, cost: data.count)
            return data
        } catch {
            if delegate.didExceedLimit { return nil }
            throw error
        }
    }
    private static func decodedCacheKey(url: URL, limit: Int, strictPublicAvatar: Bool = false) -> NSString {
        "\(url.absoluteString)|\(limit)|\(strictPublicAvatar ? 1 : 0)" as NSString
    }
    static func cachedImage(at url: URL?, limit: Int, strictPublicAvatar: Bool = false) -> CGImage? {
        guard let url, url.scheme?.lowercased() == "https", url.host != nil, url.user == nil, url.password == nil else {
            return nil
        }
        if strictPublicAvatar, !SharedBiliImageTransport.isEligibleAvatarURL(url) {
            return nil
        }
        return decodedCache.object(forKey: decodedCacheKey(url: url, limit: limit, strictPublicAvatar: strictPublicAvatar))
    }
    private static func bitmapByteCost(_ image: CGImage) -> Int {
        max(1, image.bytesPerRow * image.height)
    }
    static func image(at url:URL,limit:Int,strictPublicAvatar:Bool=false) async throws -> CGImage {
        guard url.scheme?.lowercased() == "https", url.host != nil, url.user == nil, url.password == nil else {
            throw URLError(.unsupportedURL)
        }
        if strictPublicAvatar,!SharedBiliImageTransport.isEligibleAvatarURL(url){throw URLError(.unsupportedURL)}
        let cacheKey = decodedCacheKey(url: url, limit: limit, strictPublicAvatar: strictPublicAvatar)
        if let cached = decodedCache.object(forKey: cacheKey) {
            return cached
        }
        let coalescingKey = cacheKey as String
        let decoded = try await inFlight.run(key: coalescingKey) {
            let (data, response) = try await session.data(
                from: url,
                delegate: strictPublicAvatar ? MacPublicAvatarRedirectFence.shared : nil
            )
            try Task.checkCancellation()
            if strictPublicAvatar, response.url.map(SharedBiliImageTransport.isEligibleAvatarURL) != true {
                throw URLError(.unsupportedURL)
            }
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let result = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceShouldCacheImmediately: true,
                      kCGImageSourceThumbnailMaxPixelSize: limit
                  ] as CFDictionary)
            else { throw URLError(.cannotDecodeContentData) }
            return result
        }
        decodedCache.setObject(decoded, forKey: cacheKey, cost: bitmapByteCost(decoded))
        return decoded
    }
    static func fullImage(at url: URL) async throws -> CGImage {
        guard url.scheme?.lowercased() == "https", url.host != nil, url.user == nil, url.password == nil else {
            throw URLError(.unsupportedURL)
        }
        let cacheKey = decodedCacheKey(url: url, limit: 0)
        if let cached = decodedCache.object(forKey: cacheKey) {
            return cached
        }
        let decoded = try await inFlight.run(key: "\(cacheKey)|full") {
            let (data, response) = try await session.data(from: url)
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let result = CGImageSourceCreateImageAtIndex(source, 0, [
                      kCGImageSourceShouldCacheImmediately: true
                  ] as CFDictionary)
            else { throw URLError(.cannotDecodeContentData) }
            return result
        }
        decodedCache.setObject(decoded, forKey: cacheKey, cost: bitmapByteCost(decoded))
        return decoded
    }
}

private nonisolated final class MacPublicAvatarRedirectFence:NSObject,URLSessionTaskDelegate,@unchecked Sendable{
    static let shared=MacPublicAvatarRedirectFence()
    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,
        newRequest request:URLRequest,completionHandler:@escaping @Sendable(URLRequest?)->Void){
        // No redirect to arbitrary media/credential origins.
        guard let url=request.url,SharedBiliImageTransport.isEligibleAvatarURL(url) else{completionHandler(nil);return}
        var safe=request;safe.httpShouldHandleCookies=false
        safe.setValue(nil,forHTTPHeaderField:"Cookie");safe.setValue(nil,forHTTPHeaderField:"Authorization")
        completionHandler(safe)
    }
}

struct MacAnimatedImageView: NSViewRepresentable {
    let data: Data
    var scaling: NSImageScaling = .scaleProportionallyUpOrDown
    final class Coordinator { var loadedData: Data? }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSImageView {
        let view = NSImageView()
        view.imageScaling = scaling
        view.animates = true
        view.canDrawSubviewsIntoLayer = true
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        view.image = NSImage(data: data)
        context.coordinator.loadedData = data
        return view
    }
    func updateNSView(_ view: NSImageView, context: Context) {
        view.imageScaling = scaling
        view.animates = true
        if context.coordinator.loadedData != data {
            view.image = NSImage(data: data)
            context.coordinator.loadedData = data
        }
    }
}

struct MacPublicMediaImage<Content: View>: View {
    let url: URL?
    var fallback: URL? = nil
    let pixelLimit: Int
    var strictPublicAvatar=false
    @ViewBuilder let content: (AsyncImagePhase) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase=AsyncImagePhase.empty
    @State private var animatedData: Data?
    @State private var presentedKey:Key?
    @State private var loadedKey:Key?
    private struct Key:Hashable{let url,fallback:URL?;let limit:Int;let strict:Bool}
    private var isGIFCandidate: Bool {
        [url, fallback].compactMap { $0 }.contains { SharedBiliImageTransport.isGIFURLPath($0.absoluteString) }
    }
    var body:some View{
        let key=Key(url:url,fallback:fallback,limit:pixelLimit,strict:strictPublicAvatar)
        let syncCached: CGImage? = MacPublicImageStore.cachedImage(at: url, limit: pixelLimit, strictPublicAvatar: strictPublicAvatar)
            ?? MacPublicImageStore.cachedImage(at: fallback, limit: pixelLimit, strictPublicAvatar: strictPublicAvatar)
        let syncAnimated: Data? = (isGIFCandidate && !reduceMotion)
            ? (MacPublicImageStore.cachedAnimatedData(at: url) ?? MacPublicImageStore.cachedAnimatedData(at: fallback))
            : nil
        let activeAnimated = (isGIFCandidate && !reduceMotion) ? (presentedKey == key ? animatedData : syncAnimated) : nil
        let activePhase: AsyncImagePhase = {
            if let syncCached { return .success(Image(decorative: syncCached, scale: 1)) }
            return presentedKey == key ? phase : .empty
        }()
        // Stable non-empty loader host, even when a caller's placeholder is EmptyView.
        ZStack{
            if let activeAnimated {
                MacAnimatedImageView(data: activeAnimated)
            } else {
                content(activePhase)
            }
        }.task(id:key){
            if isGIFCandidate && !reduceMotion && !strictPublicAvatar {
                presentedKey = key
                if let cachedAnim = syncAnimated {
                    animatedData = cachedAnim
                } else {
                    animatedData = nil
                    let target = url ?? fallback
                    if let target, let data = try? await MacPublicImageStore.animatedData(at: target) {
                        guard !Task.isCancelled, presentedKey == key else { return }
                        animatedData = data
                    }
                }
            } else {
                animatedData = nil
            }
            if let syncCached {
                presentedKey = key
                loadedKey = key
                phase = .success(Image(decorative: syncCached, scale: 1))
                return
            }
            guard loadedKey != key || presentedKey != key else{return}
            presentedKey=key;phase = .empty
            do {
                let bitmap: CGImage
                do {
                    guard let url else { throw URLError(.badURL) }
                    bitmap = try await MacPublicImageStore.image(at:url,limit:pixelLimit,strictPublicAvatar:strictPublicAvatar)
                } catch {
                    try Task.checkCancellation()
                    guard let fallback, fallback != url else { throw error }
                    bitmap = try await MacPublicImageStore.image(at:fallback,limit:pixelLimit,strictPublicAvatar:strictPublicAvatar)
                }
                try Task.checkCancellation()
                guard presentedKey==key else{return}
                loadedKey=key;phase = .success(Image(decorative:bitmap,scale:1))
            } catch {
                if !Task.isCancelled,presentedKey==key {phase = .failure(error)}
            }
        }
    }
}

/// Same preview item identity, fallback and paging input as the mobile Zoomy viewer.
/// Only the presentation surface differs: AppKit window sheet instead of a UIKit controller.
private struct MacCommentImageMosaic: View {
    let images: [DynamicImageItem]
    @State private var selected: MacCommentImagePresentation?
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
                    selected = .init(items: items, start: item, size: MacCommentImageViewerGeometry.currentSheetSize())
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
        .sheet(item: $selected) { presentation in
            MacCommentImageViewer(presentation: presentation)
        }
    }
}

private struct MacCommentImagePresentation: Identifiable {
    let items: [ZoomyImagePreviewItem]
    let start: ZoomyImagePreviewItem
    let size: CGSize
    var id: String { start.id }
}

private enum MacCommentImageViewerGeometry {
    static func sheetSize(parent: CGSize, screen: CGSize) -> CGSize {
        // Keep the sheet inside the presenting window and its actual display.
        // A large desktop gets a large picture; a narrow window still fits.
        let visible = CGSize(width: max(screen.width, 1), height: max(screen.height, 1))
        let content = CGSize(width: parent.width > 0 ? parent.width : visible.width,
                             height: parent.height > 0 ? parent.height : visible.height)
        return CGSize(width: floor(min(content.width * 0.94, visible.width * 0.92)),
                      height: floor(min(content.height * 0.90, visible.height * 0.88)))
    }

    @MainActor static func currentSheetSize() -> CGSize {
        var parent = NSApp.keyWindow ?? NSApp.mainWindow
        while let ancestor = parent?.sheetParent { parent = ancestor }
        let screen = parent?.screen?.visibleFrame.size ?? NSScreen.main?.visibleFrame.size
            ?? CGSize(width: 1024, height: 768)
        return sheetSize(parent: parent?.contentLayoutRect.size ?? screen, screen: screen)
    }

    static func fittedImageSize(image: CGSize, viewport: CGSize) -> CGSize {
        guard image.width > 0, image.height > 0, viewport.width > 0, viewport.height > 0 else { return .zero }
        let scale = min(viewport.width / image.width, viewport.height / image.height)
        return CGSize(width: image.width * scale, height: image.height * scale)
    }
}

private struct MacCommentImageViewer: View {
    @Environment(\.dismiss) var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let presentation: MacCommentImagePresentation
    @State private var page: Int
    @State private var bitmap: CGImage?
    @State private var animatedData: Data?
    @State private var loadedID: String?
    @State private var failedID: String?

    init(presentation: MacCommentImagePresentation) {
        self.presentation = presentation
        _page = State(initialValue: presentation.items.firstIndex(where: { $0.id == presentation.start.id }) ?? 0)
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                Button { page -= 1 } label: { Image(systemName: "chevron.left") }
                    .disabled(page == 0).accessibilityLabel("上一张").keyboardShortcut(.leftArrow, modifiers: [])
                Text("\(page + 1) / \(presentation.items.count)").monospacedDigit()
                Button { page += 1 } label: { Image(systemName: "chevron.right") }
                    .disabled(page + 1 >= presentation.items.count).accessibilityLabel("下一张")
                    .keyboardShortcut(.rightArrow, modifiers: [])
                Spacer()
                if #available(macOS 26, *) {
                    Button("完成") { dismiss() }.buttonStyle(.glass).buttonBorderShape(.capsule).keyboardShortcut(.cancelAction)
                } else {
                    Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
            if presentation.items.indices.contains(page) {
                let item = presentation.items[page]
                Group {
                    if let animatedData, loadedID == item.id, !reduceMotion {
                        MacAnimatedImageView(data: animatedData).id(item.id)
                            .accessibilityLabel("GIF 动图 \(page + 1)")
                    } else if let bitmap, loadedID == item.id {
                        MacCommentMagnifiableImage(bitmap: bitmap).id(item.id)
                            .accessibilityLabel("图片 \(page + 1)")
                    } else if failedID == item.id {
                        ContentUnavailableView("图片加载失败", systemImage: "photo")
                    } else { ProgressView() }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    .task(id: item.id) {
                        bitmap = nil; animatedData = nil; loadedID = nil; failedID = nil
                        do {
                            guard let url = item.displayURL else { throw URLError(.badURL) }
                            if item.isAnimatedGIF && !reduceMotion,
                               let data = try? await MacPublicImageStore.animatedData(
                                   at: url, maxBytes: SharedBiliImageTransport.fullscreenGIFMaxBytes),
                               !Task.isCancelled
                            {
                                animatedData = data
                                loadedID = item.id
                                return
                            }
                            // Identical authorized source, shared transport and decoded-size ceiling as before.
                            let decoded = try await MacPublicImageStore.image(at: url, limit: 4096)
                            try Task.checkCancellation()
                            bitmap = decoded; loadedID = item.id
                        } catch {
                            if !Task.isCancelled { failedID = item.id }
                        }
                    }
            }
        }.padding(12).frame(width: presentation.size.width, height: presentation.size.height)
            .onExitCommand { dismiss() }
    }
}

/// AppKit owns cursor-anchored trackpad magnification and two-finger scrolling.
/// The same image data stays in the document view until a new page is selected.
private struct MacCommentMagnifiableImage: NSViewRepresentable {
    let bitmap: CGImage
    func makeNSView(context: Context) -> MacCommentImageScrollView {
        let view = MacCommentImageScrollView(frame: .zero)
        view.setImage(bitmap)
        return view
    }
    func updateNSView(_ view: MacCommentImageScrollView, context: Context) {}
}

private final class MacCommentCenteredClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var constrained = super.constrainBoundsRect(proposedBounds)
        guard let document = documentView else { return constrained }
        let frame = document.frame
        if constrained.width > frame.width { constrained.origin.x = frame.midX - constrained.width / 2 }
        if constrained.height > frame.height { constrained.origin.y = frame.midY - constrained.height / 2 }
        return constrained
    }
}

private final class MacCommentDraggableImageView: NSImageView {
    private var lastDragLocation: NSPoint?
    override func mouseDown(with event: NSEvent) {
        guard let scroll = enclosingScrollView, scroll.magnification > 1.001 else {
            lastDragLocation = nil; return
        }
        lastDragLocation = event.locationInWindow
    }
    override func mouseDragged(with event: NSEvent) {
        guard let scroll = enclosingScrollView, scroll.magnification > 1.001,
              let previous = lastDragLocation else { return }
        let clip = scroll.contentView
        let current = event.locationInWindow
        // Convert the two window points in the same transform, including native zoom.
        let a = clip.convert(previous, from: nil), b = clip.convert(current, from: nil)
        var bounds = clip.bounds
        bounds.origin.x -= b.x - a.x; bounds.origin.y -= b.y - a.y
        clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
        scroll.reflectScrolledClipView(clip)
        lastDragLocation = current
    }
    override func mouseUp(with event: NSEvent) { lastDragLocation = nil }
}

private final class MacCommentImageScrollView: NSScrollView {
    private let mediaView = MacCommentDraggableImageView(frame: .zero)
    private var pixelSize = CGSize.zero
    private var lastViewport = CGSize.zero

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        contentView = MacCommentCenteredClipView(frame: .zero)
        drawsBackground = false; contentView.drawsBackground = false
        borderType = .noBorder
        hasHorizontalScroller = false; hasVerticalScroller = false
        allowsMagnification = true; minMagnification = 1; maxMagnification = 4
        horizontalScrollElasticity = .none; verticalScrollElasticity = .none
        mediaView.imageScaling = .scaleAxesIndependently
        mediaView.imageAlignment = .alignCenter
        documentView = mediaView
    }
    required init?(coder: NSCoder) { fatalError("Use the SwiftUI image viewer") }

    func setImage(_ bitmap: CGImage) {
        pixelSize = CGSize(width: bitmap.width, height: bitmap.height)
        mediaView.image = NSImage(cgImage: bitmap, size: pixelSize)
        magnification = 1; lastViewport = .zero
        needsLayout = true
    }

    override func layout() {
        super.layout()
        // The clip frame is in unzoomed window points; its bounds are magnified.
        let viewport = contentView.frame.size
        guard viewport != lastViewport, viewport.width > 0, viewport.height > 0, pixelSize.width > 0 else { return }
        lastViewport = viewport
        let old = mediaView.frame.size, previous = contentView.bounds
        let relativeCenter = CGPoint(x: old.width > 0 ? previous.midX / old.width : 0.5,
                                     y: old.height > 0 ? previous.midY / old.height : 0.5)
        let fitted = MacCommentImageViewerGeometry.fittedImageSize(image: pixelSize, viewport: viewport)
        mediaView.frame = CGRect(origin: .zero, size: fitted)
        var next = contentView.bounds
        next.origin = CGPoint(x: fitted.width * relativeCenter.x - next.width / 2,
                              y: fitted.height * relativeCenter.y - next.height / 2)
        contentView.scroll(to: contentView.constrainBoundsRect(next).origin)
        reflectScrolledClipView(contentView)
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

/// Common reply content column extracted from the mobile video and dynamic thread rows.
struct CommentReplyRowLayout<Avatar: View, Header: View, BodyContent: View, Media: View, Accessory: View>: View {
    var density: CommentRowDensity = .touch
    var expandsContentColumn = true
    let showsMedia: Bool
    let showsAccessory: Bool
    @ViewBuilder let avatar: () -> Avatar
    @ViewBuilder let header: () -> Header
    @ViewBuilder let bodyContent: () -> BodyContent
    @ViewBuilder let media: () -> Media
    @ViewBuilder let accessory: () -> Accessory

    var body: some View {
        HStack(alignment: .top, spacing: density.avatarSpacing) {
            avatar()
            if expandsContentColumn {
                column.frame(maxWidth: .infinity, alignment: .leading).layoutPriority(1)
            } else {
                column
            }
        }
    }

    private var column: some View {
        VStack(alignment: .leading, spacing: 0) {
            header()
            bodyContent().frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, density.bodyTop).fixedSize(horizontal: false, vertical: true)
            if showsMedia { media().padding(.top, density.accessoryTop) }
            if showsAccessory { accessory() }
        }
    }
}

struct CommentRepliesCountLabel: View {
    let totalCount: Int
    var body: some View {
        Text("全部回复 · \(BiliFormatters.compactCount(max(totalCount, 0)))")
            .font(.footnote.weight(.semibold))
            #if os(macOS)
            .foregroundStyle(.primary)
            #else
            .foregroundStyle(CommentPalette.authorName)
            #endif
            .monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
    }
}

nonisolated enum CommentLikePresentationPolicy {
    static let minimumHitSize: CGFloat = 44
    static func visibleCountText(for likeCount: Int) -> String? {
        guard likeCount > 0 else { return nil }
        return BiliFormatters.compactCount(likeCount)
    }
    static func accessibilityValue(for likeCount: Int) -> String {
        "\(max(0, likeCount)) 个赞"
    }
}

struct CommentLikeBadge: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(macOS)
    private var appTintColor: Color { .accentColor }
    private var secondaryMeta: Color { .secondary }
    #else
    @Environment(\.appThemeTintColor) private var appTintColor
    private var secondaryMeta: Color { CommentPalette.secondaryMeta }
    #endif
    let isLiked: Bool
    let likeCount: Int
    var body: some View {
        let countText = CommentLikePresentationPolicy.visibleCountText(for: likeCount)
        HStack(spacing: 3.5) {
            Image(systemName: isLiked ? "hand.thumbsup.fill" : "hand.thumbsup")
                .imageScale(.small)
            if let countText {
                Text(countText)
                    .monospacedDigit()
                    .contentTransition(reduceMotion ? .identity : .numericText())
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
            }
        }
        #if os(macOS)
        .font(MacDetailType.font(.commentMeta))
        #else
        .appTypography(.commentMeta, fallback: .caption)
        #endif
        .fontWeight(.medium)
        .foregroundStyle(isLiked ? appTintColor : secondaryMeta)
        .frame(minWidth: 32, minHeight: 22, alignment: .trailing)
        .padding(.vertical, 11)
        .padding(.horizontal, 6)
        .contentShape(Rectangle())
        .padding(.vertical, -11)
        .padding(.trailing, -6)
    }
}

nonisolated enum CommentThreadedLayout {
    static let maxVisualDepth = 3
    static func visualDepth(for depth: Int) -> Int { min(max(depth, 0), maxVisualDepth) }
    static func indentWidth(for depth: Int) -> CGFloat {
        let level = visualDepth(for: depth)
        guard level > 0 else { return 0 }
        return 12 + CGFloat(level - 1) * 10
    }
}

struct CommentThreadedNodeRow<RowContent: View>: View {
    #if os(macOS)
    private var appTintColor: Color { .accentColor }
    #else
    @Environment(\.appThemeTintColor) private var appTintColor
    #endif
    let node: CommentReplyTreeNode
    let isCollapsed, isHighlighted: Bool
    var highlightTrigger: Int = 0
    let onToggleCollapse: (() -> Void)?
    let onFocusParent: (() -> Void)?
    var density: CommentRowDensity = .touch
    @ViewBuilder let content: () -> RowContent
    private var separator: Color {
        #if os(macOS)
        Color(nsColor: .separatorColor)
        #else
        Color(uiColor: .separator)
        #endif
    }
    private var secondaryFill: Color {
        #if os(macOS)
        Color(nsColor: .controlBackgroundColor)
        #else
        Color(uiColor: .secondarySystemFill)
        #endif
    }
    private var secondaryMeta: Color {
        #if os(macOS)
        .secondary
        #else
        CommentPalette.secondaryMeta
        #endif
    }
    private var contentLeading: CGFloat {
        let size = node.depth > 0 ? CommentRowMetrics.nestedSubReplyAvatarSize : CommentRowMetrics.subReplyAvatarSize
        return size + density.avatarSpacing
    }
    private var visualDepth: Int { CommentThreadedLayout.visualDepth(for: node.depth) }
    private var indentWidth: CGFloat { CommentThreadedLayout.indentWidth(for: node.depth) }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let reason = node.placeholderReason { placeholderBanner(reason: reason) } else { content() }
            if node.hasChildren || (node.depth > 0 && onFocusParent != nil) {
                branchControls.padding(
                    .leading,
                    contentLeading
                ).padding(.top, 2).padding(.bottom, density == .desktopCompact ? 4 : 8)
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.leading, indentWidth).overlay(alignment: .leading) {
            if visualDepth > 0 {
                Capsule().fill(isHighlighted ? appTintColor.opacity(0.85) : separator.opacity(0.65))
                    .frame(width: 2).padding(.vertical, 8).padding(.leading, max(indentWidth - 8, 2)).padding(
                        .trailing, 4
                    ).frame(maxHeight: .infinity, alignment: .leading).contentShape(Rectangle()).onTapGesture {
                        if let onToggleCollapse { onToggleCollapse() } else { onFocusParent?() }
                    }
            }
        }.commentHighlightFlash(
            isHighlighted: isHighlighted, tintColor: appTintColor, steadyOpacity: 0.0, trigger: highlightTrigger)
    }
    private var branchControls: some View {
        HStack(spacing: 12) {
            if node.hasChildren, let onToggleCollapse {
                Button(action: onToggleCollapse) {
                    if isCollapsed {
                        Label("展开 \(max(node.collapsedChildCount, 1)) 条回复", systemImage: "chevron.right").font(
                            .caption.weight(.medium)
                        ).monospacedDigit().foregroundStyle(.primary).padding(.horizontal, 10).padding(.vertical, 6)
                            .frame(minHeight: 34)
                            .background(secondaryFill, in: Capsule())
                            .padding(.vertical, 5).contentShape(Rectangle()).padding(.vertical, -5)
                    } else {
                        Label("收起", systemImage: "chevron.up").font(.caption2.weight(.medium)).foregroundStyle(
                            secondaryMeta
                        ).padding(.vertical, 8).padding(.trailing, 6).frame(minHeight: 34)
                            .padding(.vertical, 5).contentShape(Rectangle()).padding(.vertical, -5)
                    }
                }.buttonStyle(.plain)
            }
            if node.depth > 0, let onFocusParent {
                Button(action: onFocusParent) {
                    Label("父评论", systemImage: "arrow.turn.left.up").font(.caption2.weight(.medium)).foregroundStyle(
                        secondaryMeta
                    ).padding(.vertical, 8).padding(.horizontal, 4).frame(minHeight: 34)
                        .padding(.vertical, 5).contentShape(Rectangle()).padding(.vertical, -5)
                }.buttonStyle(.plain)
            }
        }
    }
    private func placeholderBanner(reason: CommentTreePlaceholderReason) -> some View {
        let authorName = node.comment.member?.uname?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return HStack(spacing: 6) {
            Image(systemName: reason == .deleted ? "trash" : "eye.slash").font(.caption2)
            Text(authorName.isEmpty ? reason.localizedTitle : "\(authorName)：\(reason.localizedTitle)").font(.caption)
        }.foregroundStyle(.secondary).padding(.horizontal, 10).padding(.vertical, 6).background(
            secondaryFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        ).padding(.vertical, 6)
    }
}

private struct CommentHighlightFlashModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let isHighlighted: Bool
    let tintColor: Color
    let steadyOpacity: Double
    let trigger: Int
    @State private var flashOpacity: Double = 0
    func body(content: Content) -> some View {
        content.background(tintColor.opacity(flashOpacity)).onAppear { triggerFlashIfNeeded() }.onChange(
            of: isHighlighted
        ) { _, _ in triggerFlashIfNeeded() }.onChange(of: trigger) { _, _ in triggerFlashIfNeeded() }
    }
    private func triggerFlashIfNeeded() {
        guard isHighlighted else {
            flashOpacity = 0
            return
        }
        if reduceMotion {
            flashOpacity = max(0.10, steadyOpacity)
            return
        }
        flashOpacity = max(0.18, steadyOpacity)
        withAnimation(.easeOut(duration: 0.95).delay(0.15)) { flashOpacity = steadyOpacity }
    }
}


extension View {
    func commentHighlightFlash(
        isHighlighted: Bool, tintColor: Color, steadyOpacity: Double = 0, trigger: Int = 0
    ) -> some View {
        modifier(
            CommentHighlightFlashModifier(
                isHighlighted: isHighlighted, tintColor: tintColor, steadyOpacity: steadyOpacity, trigger: trigger))
    }
}
