import Foundation
import SwiftUI

extension EnvironmentValues {
    @Entry var isEmbeddedInVideoDetailCommentPopup = false
    @Entry var commentEmbeddedNavigationState: CommentEmbeddedNavigationState? = nil
}

private struct EmbeddedCommentOwnerProfileRoute: Identifiable {
    let owner: VideoOwner
    var id: Int { owner.mid }
}

private struct EmbeddedCommentOwnerProfileSheetContent: View {
    let item: EmbeddedCommentOwnerProfileRoute
    let onClose: () -> Void
    @State private var path = NavigationPath()
    var body: some View {
        NavigationStack(path: $path) {
            UploaderView(owner: item.owner, horizontalInset: 20, isPresentedInSheet: true)
                .environment(\.openVideoOwnerRouteAction, nil)
                .environment(\.openVideoAction, nil)
                .environment(\.openLiveRoomAction, nil)
                .environment(\.openPgcSeasonRouteAction, nil)
                .navigationHistoryTitle(item.owner.name)
                .videoDestinations()
                .appNativeSheetRootChrome(
                    title: item.owner.name,
                    closeAccessibilityIdentifier: "comment.profile.close"
                ) { onClose() }
        }
        .navigationHistoryStack(path: $path, rootTitle: item.owner.name)
        .softTopScrollEdgeContainer()
        .appNativeNonVideoSheetSizing(kind: .detailContent, wideSizing: .page)
        .accessibilityIdentifier("comment.profile.sheet")
    }
}

struct CommentEmbeddedHeaderBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let title: String
    let showsBackButton: Bool
    let refreshAccessibilityLabel: String
    let onLeadingAction: () -> Void
    let onRefresh: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Capsule()
                .fill(Color.secondary.opacity(0.42))
                .frame(width: 36, height: 5)
                .frame(maxWidth: .infinity)
                .frame(height: CommentEmbeddedHeaderMetrics.grabberAreaHeight)
                .accessibilityHidden(true)

            GlassEffectContainer(spacing: 10) {
                ZStack {
                    Text(title)
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .padding(.horizontal, 58)
                        .id(title)
                        .transition(.opacity)
                        .accessibilityAddTraits(.isHeader)

                    HStack(spacing: 10) {
                        Button(action: onLeadingAction) {
                            Image(systemName: showsBackButton ? "chevron.backward" : "xmark")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.primary)
                                .frame(width: 38, height: 38)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .biliGlassEffect(interactive: true, in: Circle())
                        .accessibilityLabel(showsBackButton ? "返回" : "关闭")
                        .accessibilityIdentifier(showsBackButton ? "comment.popup.back" : "comment.popup.close")

                        Spacer(minLength: 8)

                        Button(action: onRefresh) {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.primary)
                                .frame(width: 38, height: 38)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .biliGlassEffect(interactive: true, in: Circle())
                        .accessibilityLabel(refreshAccessibilityLabel)
                        .accessibilityIdentifier("comment.popup.refresh")
                    }
                }
                .padding(.horizontal, 14)
                .frame(height: CommentEmbeddedHeaderMetrics.barRowHeight)
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: showsBackButton)
        }
        .frame(maxWidth: .infinity)
        .frame(height: CommentEmbeddedHeaderMetrics.totalHeaderHeight)
    }
}

private struct CommentEmbeddedSinglePageContainer<Content: View>: View {
    @Environment(\.openAppURLAction) private var openAppURL
    @State private var profileRoute: EmbeddedCommentOwnerProfileRoute?
    let title: String
    let onDismiss: () -> Void
    let onRefresh: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .environment(\.openVideoOwnerRouteAction, openProfile)
            .environment(\.openAppURLAction) { url in
                if let owner = AppLinkRouter.userOwner(from: url) {
                    openProfile(owner)
                } else {
                    openAppURL?(url)
                }
            }
            .environment(\.openVideoAction, nil)
            .environment(\.openLiveRoomAction, nil)
            .environment(\.openPgcSeasonRouteAction, nil)
            .safeAreaInset(edge: .top, spacing: 0) {
                CommentEmbeddedHeaderBar(
                    title: title,
                    showsBackButton: false,
                    refreshAccessibilityLabel: "刷新对话",
                    onLeadingAction: onDismiss,
                    onRefresh: onRefresh
                )
            }
            .softTopScrollEdgeContainer()
            .nativeBottomScrollEdgeBlur(isEnabled: false)
            .sheet(item: $profileRoute) { item in
                EmbeddedCommentOwnerProfileSheetContent(item: item) { profileRoute = nil }
            }
    }

    private func openProfile(_ owner: VideoOwner) {
        if owner.mid > 0 { profileRoute = EmbeddedCommentOwnerProfileRoute(owner: owner) }
    }
}

private struct CommentEmbeddedDialogSlideOverlay<DestinationContent: View>: View {
    @ObservedObject var navState: CommentEmbeddedNavigationState
    let backgroundColor: Color
    @ViewBuilder let content: () -> DestinationContent

    var body: some View {
        content()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(backgroundColor)
            .offset(x: max(navState.interactiveDialogPopOffset, 0))
    }
}

private struct CommentEmbeddedRootParallaxModifier: ViewModifier {
    @ObservedObject var navState: CommentEmbeddedNavigationState
    let isShowingDestination: Bool
    let containerWidth: CGFloat

    func body(content: Content) -> some View {
        let progress =
            containerWidth > 1
            ? min(max(navState.interactiveDialogPopOffset / containerWidth, 0), 1) : 0
        let parallaxOffset = isShowingDestination ? -min(containerWidth * 0.22, 72) * (1 - progress) : 0
        content.offset(x: parallaxOffset)
    }
}

struct CommentEmbeddedThreadContainer<Destination: Hashable, RootContent: View, DestinationContent: View>: View {
    @Environment(\.openAppURLAction) private var openAppURL
    @Environment(\.commentEmbeddedNavigationState) private var embeddedNavigationState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.oledPureBlackEnabled) private var oledPureBlackEnabled
    @Binding var path: [Destination]
    var rootTitle: String = "评论回复"
    var destinationTitle: String = "查看对话"
    let onDismiss: () -> Void
    let onRefreshRoot: () -> Void
    let onRefreshDestination: (Destination) -> Void
    @ViewBuilder let rootContent: () -> RootContent
    @ViewBuilder let destinationContent: (Destination) -> DestinationContent
    @State private var profileRoute: EmbeddedCommentOwnerProfileRoute?

    private var activeDestination: Destination? { path.last }

    private var surfaceBackgroundColor: Color {
        AppOLEDBackgroundPolicy.usesPureBlack(enabled: oledPureBlackEnabled, colorScheme: colorScheme)
            ? .black : VideoDetailTheme.background
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .top) {
                let rootPage = wrappedPage(rootContent())
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityHidden(activeDestination != nil)
                    .allowsHitTesting(activeDestination == nil)
                if let navState = embeddedNavigationState {
                    rootPage.modifier(
                        CommentEmbeddedRootParallaxModifier(
                            navState: navState,
                            isShowingDestination: activeDestination != nil,
                            containerWidth: proxy.size.width
                        )
                    )
                } else {
                    rootPage
                }

                if let destination = activeDestination {
                    Group {
                        if let navState = embeddedNavigationState {
                            CommentEmbeddedDialogSlideOverlay(
                                navState: navState,
                                backgroundColor: surfaceBackgroundColor
                            ) {
                                wrappedPage(destinationContent(destination))
                            }
                        } else {
                            wrappedPage(destinationContent(destination))
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(surfaceBackgroundColor)
                        }
                    }
                    .transition(reduceMotion ? .opacity : .move(edge: .trailing))
                    .zIndex(1)
                }
            }
            .clipped()
            .animation(reduceMotion ? nil : .snappy(duration: 0.28, extraBounce: 0), value: activeDestination != nil)
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            CommentEmbeddedHeaderBar(
                title: activeDestination != nil ? destinationTitle : rootTitle,
                showsBackButton: activeDestination != nil,
                refreshAccessibilityLabel: activeDestination != nil ? "刷新对话" : "刷新评论",
                onLeadingAction: {
                    if !path.isEmpty {
                        popDialog()
                    } else {
                        onDismiss()
                    }
                },
                onRefresh: {
                    if let destination = activeDestination {
                        onRefreshDestination(destination)
                    } else {
                        onRefreshRoot()
                    }
                }
            )
        }
        .softTopScrollEdgeContainer()
        .nativeBottomScrollEdgeBlur(isEnabled: false)
        .sheet(item: $profileRoute) { item in
            EmbeddedCommentOwnerProfileSheetContent(item: item) { profileRoute = nil }
        }
        .onAppear { syncNavigationState() }
        .onChange(of: path.isEmpty) { _, _ in syncNavigationState() }
    }

    @ViewBuilder
    private func wrappedPage<Page: View>(_ page: Page) -> some View {
        page
            .environment(\.openVideoOwnerRouteAction, openProfile)
            .environment(\.openAppURLAction) { url in
                if let owner = AppLinkRouter.userOwner(from: url) {
                    openProfile(owner)
                } else {
                    openAppURL?(url)
                }
            }
            .environment(\.openVideoAction, nil)
            .environment(\.openLiveRoomAction, nil)
            .environment(\.openPgcSeasonRouteAction, nil)
    }

    private func popDialog() {
        guard !path.isEmpty else { return }
        if reduceMotion {
            _ = path.popLast()
        } else {
            withAnimation(.snappy(duration: 0.26, extraBounce: 0)) {
                _ = path.popLast()
            }
        }
    }

    private func syncNavigationState() {
        guard let navState = embeddedNavigationState else { return }
        navState.isShowingDialog = !path.isEmpty
        navState.onPopDialog = { popDialog() }
    }

    private func openProfile(_ owner: VideoOwner) {
        if owner.mid > 0 { profileRoute = EmbeddedCommentOwnerProfileRoute(owner: owner) }
    }
}

nonisolated enum CommentPanelDismissPolicy {
    static let leadingEdgeThreshold: CGFloat = 32
    static let pullDownDistanceThreshold: CGFloat = 110
    static let pullDownProjectedThreshold: CGFloat = 190
    static let rightSwipeDistanceThreshold: CGFloat = 100
    static let rightSwipeProjectedThreshold: CGFloat = 180

    static func canBeginPullDown(isScrollAtTop: Bool, translation: CGSize) -> Bool {
        isScrollAtTop && translation.height > 0 && translation.height > abs(translation.width) * 1.25
    }

    static func shouldDismissPullDown(translationY: CGFloat, velocityY: CGFloat) -> Bool {
        let clampedY = max(translationY, 0)
        return clampedY > pullDownDistanceThreshold
            || (clampedY + max(velocityY, 0) * 0.16) > pullDownProjectedThreshold
    }

    static func canBeginRightSwipe(startX: CGFloat, translation: CGSize) -> Bool {
        startX >= 0 && startX <= leadingEdgeThreshold
            && translation.width > 0
            && translation.width > abs(translation.height) * 1.25
    }

    static func shouldDismissRightSwipe(translationX: CGFloat, velocityX: CGFloat) -> Bool {
        let clampedX = max(translationX, 0)
        return clampedX > rightSwipeDistanceThreshold
            || (clampedX + max(velocityX, 0) * 0.16) > rightSwipeProjectedThreshold
    }
}

private struct CommentSubReplyDismissGestureModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let enablesPullDown: Bool
    let enablesRightSwipe: Bool
    let isScrollAtTop: Bool
    let onDismiss: () -> Void
    @State private var dragOffset: CGSize = .zero
    @State private var gestureLock: GestureLock = .undecided

    private enum GestureLock {
        case undecided
        case pullDown
        case rightSwipe
        case ignored
    }

    @ViewBuilder func body(content: Content) -> some View {
        if !enablesPullDown && !enablesRightSwipe {
            content
        } else {
            content
                .offset(x: dragOffset.width, y: dragOffset.height)
                .simultaneousGesture(
                    DragGesture(minimumDistance: 10, coordinateSpace: .local)
                        .onChanged { value in
                            if gestureLock == .undecided {
                                if enablesRightSwipe,
                                    CommentPanelDismissPolicy.canBeginRightSwipe(
                                        startX: value.startLocation.x, translation: value.translation)
                                {
                                    gestureLock = .rightSwipe
                                } else if enablesPullDown,
                                    CommentPanelDismissPolicy.canBeginPullDown(
                                        isScrollAtTop: isScrollAtTop, translation: value.translation)
                                {
                                    gestureLock = .pullDown
                                } else {
                                    // Lock out dismiss for the rest of this gesture so mid-list scrolls
                                    // reaching the top never hijack the scroll into a panel dismiss.
                                    gestureLock = .ignored
                                }
                            }
                            switch gestureLock {
                            case .rightSwipe:
                                dragOffset = CGSize(width: max(0, value.translation.width), height: 0)
                            case .pullDown:
                                dragOffset = CGSize(width: 0, height: max(0, value.translation.height))
                            case .undecided, .ignored:
                                break
                            }
                        }
                        .onEnded { value in
                            let locked = gestureLock
                            gestureLock = .undecided
                            let velocity = value.velocity
                            let shouldDismiss: Bool
                            switch locked {
                            case .rightSwipe:
                                shouldDismiss = CommentPanelDismissPolicy.shouldDismissRightSwipe(
                                    translationX: value.translation.width, velocityX: velocity.width)
                            case .pullDown:
                                shouldDismiss = CommentPanelDismissPolicy.shouldDismissPullDown(
                                    translationY: value.translation.height, velocityY: velocity.height)
                            case .undecided, .ignored:
                                shouldDismiss = false
                            }
                            if shouldDismiss {
                                withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                                    dragOffset = .zero
                                }
                                onDismiss()
                            } else if dragOffset != .zero {
                                withAnimation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.88)) {
                                    dragOffset = .zero
                                }
                            }
                        }
                )
        }
    }
}

nonisolated struct VideoDetailCommentDialogDisplayItem: Identifiable, Equatable {
    let id: Int
    let reply: Comment
    let display: VideoDetailCommentDisplayModel
    init(reply: Comment) {
        id = reply.id
        self.reply = reply
        display = VideoDetailCommentDisplayModel(comment: reply)
    }
}

private struct CommentReplyItemRowBody: View {
    @Environment(\.commentLongPressActionsEnabled) private var longPressCommentActionsEnabled
    @Environment(\.videoCommentReplyComposerAction) private var replyToComment
    let comment: Comment
    let display: VideoDetailCommentDisplayModel
    let avatarSize: CGFloat
    var usesDialogImageGrid = false
    var expandsContentColumn = true
    var showDialog: (() -> Void)?
    var verticalPadding: CGFloat = 10
    var body: some View {
        DynamicCommentFullRowReplyTarget(action: commentTapAction, accessibilityLabel: "回复 \(display.authorName) 的评论") {
            contentColumn.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.vertical, verticalPadding).commentActionsMenu(
            longPressEnabled: longPressCommentActionsEnabled, text: comment.content?.message, copyTitle: "复制评论",
            replyAction: replyAction, comment: comment)
    }
    @ViewBuilder private var contentColumn: some View {
        CommentReplyRowLayout(expandsContentColumn: expandsContentColumn,
            showsMedia: !display.pictures.isEmpty, showsAccessory: showDialog != nil) {
            CommentAvatar(urlString: display.avatarURLString, owner: display.authorOwner, size: avatarSize)
        } header: {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                CommentAuthorIdentity(name: display.authorName, owner: display.authorOwner, isVIP: display.isVIPAuthor)
                if !display.timeText.isEmpty {
                    Text(display.timeText).appTypography(.commentMeta, fallback: .caption).foregroundStyle(
                        CommentPalette.secondaryMeta
                    ).monospacedDigit().fixedSize(horizontal: true, vertical: false)
                }
                Spacer(minLength: 8)
                CommentLikeButton(comment: comment)
            }
        } bodyContent: {
            CommentTranslatableBodyView(
                comment: comment, font: .subheadline, textColor: CommentPalette.bodyText, emoteSize: 20,
                typographyRole: .commentBody, onNonLinkTap: commentTapAction
            )
        } media: {
            if usesDialogImageGrid {
                DynamicCommentImageGrid(images: display.pictures)
            } else {
                CommentImageButton(images: display.pictures, transitionScope: comment.id.description)
            }
        } accessory: {
            if let showDialog {
                Button(action: showDialog) {
                    CommentInlineActionLabel(
                        title: "查看对话", systemImage: "text.bubble", showsTrailingChevron: true)
                }
                .buttonStyle(.plain).foregroundStyle(CommentPalette.replyAction).padding(.top, 8)
            }
        }
    }
    private var replyAction: (() -> Void)? { replyToComment.map { action in { action(comment) } } }
    private var commentTapAction: (() -> Void)? {
        guard !longPressCommentActionsEnabled, let replyAction else { return nil }
        return replyAction
    }
}

struct CommentReplyRootView: View {
    let comment: Comment
    private let display: CommentRowDisplayModel
    init(comment: Comment, display: CommentRowDisplayModel? = nil) {
        self.comment = comment
        self.display = display ?? CommentRowDisplayModel(comment: comment)
    }
    var body: some View {
        CommentReplyItemRowBody(
            comment: comment, display: display, avatarSize: CommentRowMetrics.replyRootAvatarSize, verticalPadding: 12)
    }
}

struct CommentReplyDetailRow: View {
    @Environment(\.appThemeTintColor) private var appTintColor
    let item: VideoDetailCommentReplyDisplayItem
    let isHighlighted: Bool
    var highlightTrigger: Int = 0
    var avatarSize: CGFloat = CommentRowMetrics.subReplyAvatarSize
    let showDialog: (() -> Void)?
    init(
        item: VideoDetailCommentReplyDisplayItem, isHighlighted: Bool = false, highlightTrigger: Int = 0,
        avatarSize: CGFloat = CommentRowMetrics.subReplyAvatarSize, showDialog: (() -> Void)?
    ) {
        self.item = item
        self.isHighlighted = isHighlighted
        self.highlightTrigger = highlightTrigger
        self.avatarSize = avatarSize
        self.showDialog = showDialog
    }
    var body: some View {
        CommentReplyItemRowBody(
            comment: item.reply, display: item.display, avatarSize: avatarSize, showDialog: showDialog
        ).commentHighlightFlash(
            isHighlighted: isHighlighted, tintColor: appTintColor, steadyOpacity: 0.0, trigger: highlightTrigger)
    }
}

private func dialogReplyChain(
    endingAt target: Comment, store: VideoDetailCommentThreadRenderStore, rootComment: Comment, focusReply: Comment
) -> [Comment] {
    let combined = store.dialogSnapshot(for: rootComment, reply: focusReply).items.map(\.reply) + store.replies(for: rootComment)
    return CommentReplyTreeBuilder.replyChain(endingAt: target, in: combined, rootComment: rootComment)
}

extension View {
    fileprivate func richCommentReplyComposer(
        target: Binding<DynamicCommentComposerTarget?>, drafts: RichCommentDraftStore, dependencies: AppDependencies,
        extras: RichCommentComposerExtras?,
        submitReply: @escaping (DynamicCommentComposerTarget, String, [DynamicCommentImage]?) async throws -> Void,
        submitReplyWithMetadata: (
            (DynamicCommentComposerTarget, String, [DynamicCommentImage]?, RichCommentSubmissionMetadata) async throws
                -> Void
        )?,
        wrapSubmit: @escaping (@escaping () async throws -> Void) async throws -> Void
    ) -> some View {
        background {
            RichCommentComposerPresenter(
                target: target, draft: { drafts.binding(for: $0) }, api: dependencies.api,
                horizontalPadding: dependencies.libraryStore.standardPageHorizontalInset, extras: extras,
                submit: { t, msg, pics in try await wrapSubmit { try await submitReply(t, msg, pics) } },
                submitWithMetadata: { t, msg, pics, meta in
                    try await wrapSubmit {
                        if let submitReplyWithMetadata {
                            try await submitReplyWithMetadata(t, msg, pics, meta)
                        } else {
                            try await submitReply(t, msg, pics)
                        }
                    }
                }
            ).allowsHitTesting(false)
        }
    }
}

struct CommentDialogSheet: View {
    @EnvironmentObject private var dependencies: AppDependencies
    @Environment(\.dismiss) private var dismiss
    @Environment(\.videoDetailSplitSheetDismiss) private var splitSheetDismiss
    @Environment(\.isEmbeddedInVideoDetailCommentPopup) private var isEmbeddedInVideoDetailCommentPopup
    @AppStorage(CommentInteractionSettings.longPressActionsEnabledKey) private var longPressCommentActionsEnabled =
        false
    let rootComment: Comment
    let focusReply: Comment
    let store: VideoDetailCommentThreadRenderStore
    let loadDialog: (Comment, Comment) async -> Void
    let reloadDialog: (Comment, Comment) async -> Void
    var loadMoreDialog: (Comment, Comment) async -> Void = { _, _ in }
    var composerExtras: RichCommentComposerExtras? = nil
    let submitReply: (DynamicCommentComposerTarget, String, [DynamicCommentImage]?) async throws -> Void
    var submitReplyWithMetadata:
        (
            (DynamicCommentComposerTarget, String, [DynamicCommentImage]?, RichCommentSubmissionMetadata) async throws
                -> Void
        )? = nil
    @State private var composerTarget: DynamicCommentComposerTarget?
    @StateObject private var richCommentDrafts = RichCommentDraftStore()
    @StateObject private var commentActionCoordinator = CommentActionCoordinator()
    var body: some View {
        dialogHostContainer
            .environment(\.videoCommentReplyComposerAction) { composerTarget = .reply(root: rootComment, parent: $0) }
            .environment(\.commentLongPressActionsEnabled, longPressCommentActionsEnabled)
            .environment(\.commentReplyChainProvider) {
                dialogReplyChain(endingAt: $0, store: store, rootComment: rootComment, focusReply: focusReply)
            }.commentActionModals(coordinator: commentActionCoordinator, libraryStore: dependencies.libraryStore)
            .richCommentReplyComposer(
                target: $composerTarget, drafts: richCommentDrafts, dependencies: dependencies, extras: composerExtras,
                submitReply: submitReply, submitReplyWithMetadata: submitReplyWithMetadata,
                wrapSubmit: submitAndReloadDialog)
    }
    @ViewBuilder private var dialogHostContainer: some View {
        if isEmbeddedInVideoDetailCommentPopup {
            CommentEmbeddedSinglePageContainer(
                title: "查看对话",
                onDismiss: dismissDialog,
                onRefresh: { Task { await reloadDialog(rootComment, focusReply) } }
            ) {
                CommentDialogPageView(
                    rootComment: rootComment, focusReply: focusReply, store: store, loadDialog: loadDialog,
                    reloadDialog: reloadDialog, loadMoreDialog: loadMoreDialog,
                    enablesPullDownDismiss: false,
                    onPanelDismiss: nil)
            }
        } else {
            CommentOwnerProfileNavigationContainer(title: "查看对话") {
                CommentDialogPageView(
                    rootComment: rootComment, focusReply: focusReply, store: store, loadDialog: loadDialog,
                    reloadDialog: reloadDialog, loadMoreDialog: loadMoreDialog,
                    enablesPullDownDismiss: splitSheetDismiss != nil,
                    onPanelDismiss: dismissDialog)
            }.commentSheetPresentation(
                onDismiss: dismissDialog,
                onRefresh: { Task { await reloadDialog(rootComment, focusReply) } }
            )
        }
    }
    private func dismissDialog() { if let splitSheetDismiss { splitSheetDismiss() } else { dismiss() } }
    private func submitAndReloadDialog(_ action: () async throws -> Void) async throws {
        let previousIDs = store.dialogSnapshot(for: rootComment, reply: focusReply).items.map(\.id)
        try await action()
        if store.dialogSnapshot(for: rootComment, reply: focusReply).items.map(\.id) == previousIDs {
            await reloadDialog(rootComment, focusReply)
        }
    }
}

private struct CommentDialogPageView: View {
    @Environment(\.appThemeTintColor) private var appTintColor
    @Environment(\.videoDetailStandardHorizontalInset) private var standardHorizontalInset
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let rootComment: Comment
    let focusReply: Comment
    let store: VideoDetailCommentThreadRenderStore
    let loadDialog: (Comment, Comment) async -> Void
    let reloadDialog: (Comment, Comment) async -> Void
    let loadMoreDialog: (Comment, Comment) async -> Void
    var enablesPullDownDismiss: Bool = false
    var onPanelDismiss: (() -> Void)? = nil
    private let rootDisplay: CommentRowDisplayModel
    @State private var didScrollOnLoad = false
    @State private var isScrollAtTop = true
    init(
        rootComment: Comment, focusReply: Comment, store: VideoDetailCommentThreadRenderStore,
        loadDialog: @escaping (Comment, Comment) async -> Void,
        reloadDialog: @escaping (Comment, Comment) async -> Void,
        loadMoreDialog: @escaping (Comment, Comment) async -> Void,
        enablesPullDownDismiss: Bool = false, onPanelDismiss: (() -> Void)? = nil
    ) {
        self.rootComment = rootComment
        self.focusReply = focusReply
        self.store = store
        self.loadDialog = loadDialog
        self.reloadDialog = reloadDialog
        self.loadMoreDialog = loadMoreDialog
        self.enablesPullDownDismiss = enablesPullDownDismiss
        self.onPanelDismiss = onPanelDismiss
        self.rootDisplay = CommentRowDisplayModel(comment: rootComment)
    }
    var body: some View {
        let snapshot = store.dialogSnapshot(for: rootComment, reply: focusReply)
        let replyIDs = snapshot.items.map(\.id)
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    CommentReplyRootView(comment: rootComment, display: rootDisplay).padding(.horizontal, standardHorizontalInset).padding(
                        .vertical, 10)
                    CommentSheetSectionBand()
                    if !snapshot.items.isEmpty {
                        Text("对话上下文 · \(BiliFormatters.compactCount(snapshot.items.count))")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(CommentPalette.authorName)
                            .monospacedDigit()
                            .padding(.horizontal, standardHorizontalInset)
                            .padding(.vertical, 10)
                        Divider()
                    }
                    dialogStateBody(snapshot: snapshot)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y <= -geometry.contentInsets.top + 1
            } action: { _, atTop in
                if isScrollAtTop != atTop { isScrollAtTop = atTop }
            }
            .modifier(
                CommentSubReplyDismissGestureModifier(
                    enablesPullDown: enablesPullDownDismiss && onPanelDismiss != nil,
                    enablesRightSwipe: onPanelDismiss != nil,
                    isScrollAtTop: isScrollAtTop,
                    onDismiss: { onPanelDismiss?() }))
            .defersRemoteImageLoadsDuringFastScroll().nativeTopScrollEdgeEffect().task(
                id: store.contentRevision
            ) { await loadDialog(rootComment, focusReply) }.onAppear {
                scrollToFocusedReply(using: proxy, replyIDs: replyIDs, animated: false)
            }.onChange(of: replyIDs) { _, newIDs in scrollToFocusedReply(using: proxy, replyIDs: newIDs, animated: true)
            }.task(id: "\(focusReply.id)-\(snapshot.state)-\(replyIDs.count)") {
                guard !didScrollOnLoad, replyIDs.contains(focusReply.id) else { return }
                let isLoaded = snapshot.state == .loaded
                try? await Task.sleep(for: .milliseconds(isLoaded ? 140 : 90))
                guard !Task.isCancelled else { return }
                if isLoaded { didScrollOnLoad = true }
                scrollToFocusedReply(using: proxy, replyIDs: replyIDs, animated: isLoaded)
            }
        }
    }
    @ViewBuilder private func dialogStateBody(snapshot: VideoDetailCommentThreadDialogSnapshot) -> some View {
        let retry: () -> Void = { Task { await reloadDialog(rootComment, focusReply) } }
        if snapshot.items.isEmpty && snapshot.state.isLoading {
            CommentLoadingSkeletonList().padding(.horizontal, standardHorizontalInset).padding(.vertical, 6)
        } else if snapshot.items.isEmpty, case .failed(let message) = snapshot.state {
            CommentErrorView(message: message, retry: retry).padding(.horizontal, standardHorizontalInset).padding(
                .vertical, 16)
        } else if snapshot.items.isEmpty {
            EmptyStateView(title: "暂无对话", systemImage: "text.bubble", message: "暂时没有找到这条回复的上下文。").padding(
                .horizontal, standardHorizontalInset
            ).padding(.vertical, 16)
        } else {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(snapshot.items) { item in
                    CommentReplyItemRowBody(
                        comment: item.reply, display: item.display, avatarSize: CommentRowMetrics.subReplyAvatarSize,
                        usesDialogImageGrid: true, expandsContentColumn: true
                    ).padding(.horizontal, standardHorizontalInset).frame(maxWidth: .infinity, alignment: .leading)
                        .commentHighlightFlash(
                            isHighlighted: item.id == focusReply.id, tintColor: appTintColor, steadyOpacity: 0.06
                        ).id(item.id)
                    Divider().padding(
                        .leading, standardHorizontalInset + CommentRowMetrics.subReplyContentLeadingOffset)
                }
                if case .failed(let message) = snapshot.state {
                    CommentErrorView(message: message, retry: retry).padding(.horizontal, standardHorizontalInset)
                        .padding(.vertical, 16)
                } else if snapshot.state.isLoading {
                    InlineLoadingStateView(title: "正在加载更多对话").padding(.horizontal, standardHorizontalInset).padding(
                        .vertical, 10)
                } else if snapshot.hasMore {
                    Button {
                        Task { await loadMoreDialog(rootComment, focusReply) }
                    } label: {
                        Label("查看更多对话", systemImage: "chevron.down").font(.caption.weight(.semibold)).frame(
                            maxWidth: .infinity, minHeight: 44, alignment: .leading
                        ).padding(.horizontal, standardHorizontalInset).contentShape(Rectangle())
                    }.buttonStyle(.plain).foregroundStyle(CommentPalette.replyAction)
                }
            }
        }
    }
    private func scrollToFocusedReply(using proxy: ScrollViewProxy, replyIDs: [Int], animated: Bool) {
        guard replyIDs.contains(focusReply.id) else { return }
        DispatchQueue.main.async {
            if animated && !reduceMotion {
                withAnimation(.easeInOut(duration: 0.22)) { proxy.scrollTo(focusReply.id, anchor: .center) }
            } else {
                proxy.scrollTo(focusReply.id, anchor: .center)
            }
        }
    }
}

struct CommentRepliesSheet: View {
    @EnvironmentObject private var dependencies: AppDependencies
    @Environment(\.dismiss) private var dismiss
    @Environment(\.videoDetailSplitSheetDismiss) private var splitSheetDismiss
    @Environment(\.isEmbeddedInVideoDetailCommentPopup) private var isEmbeddedInVideoDetailCommentPopup
    @AppStorage(CommentInteractionSettings.longPressActionsEnabledKey) private var longPressCommentActionsEnabled =
        false
    let rootComment: Comment
    let store: VideoDetailCommentThreadRenderStore
    let initialReplyID: Int?
    let initialDialogReply: Comment?
    let loadReplies: (Comment) async -> Void
    let reloadReplies: (Comment) async -> Void
    let loadMoreReplies: (Comment) async -> Void
    let loadFoldedReplies: (Comment) async -> Void
    let selectReplySort: (CommentSort, Comment) async -> Void
    let loadDialog: (Comment, Comment) async -> Void
    let reloadDialog: (Comment, Comment) async -> Void
    let loadMoreDialog: (Comment, Comment) async -> Void
    let composerExtras: RichCommentComposerExtras?
    let submitReply: (DynamicCommentComposerTarget, String, [DynamicCommentImage]?) async throws -> Void
    let submitReplyWithMetadata:
        (
            (DynamicCommentComposerTarget, String, [DynamicCommentImage]?, RichCommentSubmissionMetadata) async throws
                -> Void
        )?
    @State private var dialogPath: [Comment]
    @State private var composerTarget: DynamicCommentComposerTarget?
    @StateObject private var richCommentDrafts = RichCommentDraftStore()
    @StateObject private var commentActionCoordinator = CommentActionCoordinator()
    init(
        rootComment: Comment, store: VideoDetailCommentThreadRenderStore, initialReplyID: Int? = nil,
        initialDialogReply: Comment? = nil, loadReplies: @escaping (Comment) async -> Void,
        reloadReplies: @escaping (Comment) async -> Void, loadMoreReplies: @escaping (Comment) async -> Void,
        loadFoldedReplies: @escaping (Comment) async -> Void = { _ in },
        selectReplySort: @escaping (CommentSort, Comment) async -> Void = { _, _ in },
        loadDialog: @escaping (Comment, Comment) async -> Void,
        reloadDialog: @escaping (Comment, Comment) async -> Void,
        loadMoreDialog: @escaping (Comment, Comment) async -> Void = { _, _ in },
        composerExtras: RichCommentComposerExtras? = nil,
        submitReply: @escaping (DynamicCommentComposerTarget, String, [DynamicCommentImage]?) async throws -> Void,
        submitReplyWithMetadata: (
            (DynamicCommentComposerTarget, String, [DynamicCommentImage]?, RichCommentSubmissionMetadata) async throws
                -> Void
        )? = nil
    ) {
        self.rootComment = rootComment
        self.store = store
        self.initialReplyID = initialReplyID
        self.initialDialogReply = initialDialogReply
        _dialogPath = State(initialValue: initialDialogReply.map { [$0] } ?? [])
        self.loadReplies = loadReplies
        self.reloadReplies = reloadReplies
        self.loadMoreReplies = loadMoreReplies
        self.loadFoldedReplies = loadFoldedReplies
        self.selectReplySort = selectReplySort
        self.loadDialog = loadDialog
        self.reloadDialog = reloadDialog
        self.loadMoreDialog = loadMoreDialog
        self.composerExtras = composerExtras
        self.submitReply = submitReply
        self.submitReplyWithMetadata = submitReplyWithMetadata
    }
    var body: some View {
        threadContainer
            .environment(\.videoCommentReplyComposerAction) { composerTarget = .reply(root: rootComment, parent: $0) }
            .environment(\.commentLongPressActionsEnabled, longPressCommentActionsEnabled)
            .commentActionModals(coordinator: commentActionCoordinator, libraryStore: dependencies.libraryStore)
            .richCommentReplyComposer(
                target: $composerTarget, drafts: richCommentDrafts, dependencies: dependencies, extras: composerExtras,
                submitReply: submitReply, submitReplyWithMetadata: submitReplyWithMetadata, wrapSubmit: submitAndReload)
    }
    @ViewBuilder private var threadContainer: some View {
        if isEmbeddedInVideoDetailCommentPopup {
            CommentEmbeddedThreadContainer(
                path: $dialogPath, onDismiss: dismissSheet,
                onRefreshRoot: { Task { await reloadReplies(rootComment) } },
                onRefreshDestination: { reply in Task { await reloadDialog(rootComment, reply) } },
                rootContent: {
                    repliesRootContent
                },
                destinationContent: { reply in
                    repliesDestinationContent(for: reply)
                }
            )
        } else {
            CommentThreadNavigationContainer(
                path: $dialogPath, onDismiss: dismissSheet,
                onRefreshRoot: { Task { await reloadReplies(rootComment) } },
                onRefreshDestination: { reply in Task { await reloadDialog(rootComment, reply) } },
                rootContent: {
                    repliesRootContent
                },
                destinationContent: { reply in
                    repliesDestinationContent(for: reply)
                }
            ).commentSheetPresentation(
                onDismiss: dismissSheet,
                onRefresh: {
                    if let activeReply = dialogPath.last {
                        Task { await reloadDialog(rootComment, activeReply) }
                    } else {
                        Task { await reloadReplies(rootComment) }
                    }
                }
            )
        }
    }
    @ViewBuilder private var repliesRootContent: some View {
        let usesSwiftUIDismissGesture = !isEmbeddedInVideoDetailCommentPopup && splitSheetDismiss != nil
        let onDismissAction: (() -> Void)? = usesSwiftUIDismissGesture ? { dismissSheet() } : nil
        CommentRepliesSheetContentHost(
            rootComment: rootComment, store: store, highlightedReplyID: initialReplyID,
            isActiveScreen: dialogPath.isEmpty,
            defaultViewMode: dependencies.libraryStore.defaultCommentReplySheetViewMode,
            reloadReplies: reloadReplies, loadMoreReplies: loadMoreReplies,
            loadFoldedReplies: loadFoldedReplies, selectReplySort: selectReplySort,
            showDialog: { dialogPath.append($0) }, loadReplies: loadReplies,
            enablesPullDownDismiss: usesSwiftUIDismissGesture,
            onPanelDismiss: onDismissAction
        ).environment(\.commentReplyChainProvider) { target in
            CommentReplyTreeBuilder.replyChain(
                endingAt: target, in: store.replies(for: rootComment), rootComment: rootComment)
        }
    }
    @ViewBuilder private func repliesDestinationContent(for reply: Comment) -> some View {
        let usesSwiftUIDismissGesture = !isEmbeddedInVideoDetailCommentPopup
        CommentDialogPageView(
            rootComment: rootComment, focusReply: reply, store: store, loadDialog: loadDialog,
            reloadDialog: reloadDialog, loadMoreDialog: loadMoreDialog,
            enablesPullDownDismiss: usesSwiftUIDismissGesture && splitSheetDismiss != nil,
            onPanelDismiss: usesSwiftUIDismissGesture ? {
                if !dialogPath.isEmpty {
                    _ = dialogPath.popLast()
                } else {
                    dismissSheet()
                }
            } : nil
        ).environment(\.commentReplyChainProvider) {
            dialogReplyChain(endingAt: $0, store: store, rootComment: rootComment, focusReply: reply)
        }
    }
    private func dismissSheet() { if let splitSheetDismiss { splitSheetDismiss() } else { dismiss() } }
    private func submitAndReload(_ action: () async throws -> Void) async throws {
        if let activeReply = dialogPath.last {
            let previousIDs = store.dialogSnapshot(for: rootComment, reply: activeReply).items.map(\.id)
            try await action()
            if store.dialogSnapshot(for: rootComment, reply: activeReply).items.map(\.id) == previousIDs {
                await reloadDialog(rootComment, activeReply)
            }
        } else {
            let previousIDs = store.replies(for: rootComment).map(\.id)
            try await action()
            if store.replies(for: rootComment).map(\.id) == previousIDs { await reloadReplies(rootComment) }
        }
    }
}

private struct CommentRepliesSheetContentHost: View {
    @Environment(\.videoDetailStandardHorizontalInset) private var standardHorizontalInset
    @Environment(\.commentModerationContext) private var moderationContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let rootComment: Comment
    @ObservedObject var store: VideoDetailCommentThreadRenderStore
    let highlightedReplyID: Int?
    let isActiveScreen: Bool
    let reloadReplies: (Comment) async -> Void
    let loadMoreReplies: (Comment) async -> Void
    let loadFoldedReplies: (Comment) async -> Void
    let selectReplySort: (CommentSort, Comment) async -> Void
    let showDialog: (Comment) -> Void
    let loadReplies: (Comment) async -> Void
    let enablesPullDownDismiss: Bool
    let onPanelDismiss: (() -> Void)?
    private let rootDisplay: CommentRowDisplayModel
    @StateObject private var treeCoordinator: CommentReplyTreeCoordinator
    @State private var didCompleteLoadedAnchorScroll = false
    @State private var anchorHighlightTrigger = 0
    @State private var isScrollAtTop = true
    init(
        rootComment: Comment, store: VideoDetailCommentThreadRenderStore, highlightedReplyID: Int? = nil,
        isActiveScreen: Bool = true, defaultViewMode: CommentReplySheetViewMode = .linear,
        reloadReplies: @escaping (Comment) async -> Void, loadMoreReplies: @escaping (Comment) async -> Void,
        loadFoldedReplies: @escaping (Comment) async -> Void = { _ in },
        selectReplySort: @escaping (CommentSort, Comment) async -> Void = { _, _ in },
        showDialog: @escaping (Comment) -> Void, loadReplies: @escaping (Comment) async -> Void,
        enablesPullDownDismiss: Bool = false, onPanelDismiss: (() -> Void)? = nil
    ) {
        self.rootComment = rootComment
        self.store = store
        self.highlightedReplyID = highlightedReplyID
        self.isActiveScreen = isActiveScreen
        self.rootDisplay = CommentRowDisplayModel(comment: rootComment)
        _treeCoordinator = StateObject(wrappedValue: CommentReplyTreeCoordinator(initialMode: defaultViewMode))
        self.reloadReplies = reloadReplies
        self.loadMoreReplies = loadMoreReplies
        self.loadFoldedReplies = loadFoldedReplies
        self.selectReplySort = selectReplySort
        self.showDialog = showDialog
        self.loadReplies = loadReplies
        self.enablesPullDownDismiss = enablesPullDownDismiss
        self.onPanelDismiss = onPanelDismiss
    }
    private func treeStateSnapshot() -> (Int, Bool, Bool, Bool) {
        let current = store.repliesSnapshot(for: rootComment)
        let failed: Bool
        if case .failed = current.state { failed = true } else { failed = false }
        return (current.replies.count, current.hasMoreReplies, current.foldCard != nil, failed)
    }
    var body: some View {
        let pad = standardHorizontalInset
        let snapshot = store.repliesSnapshot(for: rootComment)
        let totalReplyCount = max(rootComment.replyCount ?? 0, snapshot.replies.count)
        let blockedAuthorMIDs = Set(moderationContext?.api.libraryStore.blockedCommentAuthorMIDs.map(Int.init) ?? [])
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    CommentReplyRootView(comment: rootComment, display: rootDisplay).padding(.horizontal, pad).padding(.vertical, 8)
                    CommentSheetSectionBand()
                    CommentRepliesHeaderBar(
                        totalCount: totalReplyCount, selectedSort: store.replySort(for: rootComment),
                        isInteractive: !snapshot.state.isLoading,
                        isTreeMode: treeCoordinator.isTreeMode,
                        isLoadingAllForTree: treeCoordinator.isLoadingAllForTree,
                        treeProgress: treeCoordinator.loadProgress,
                        selectSort: { sort in Task { await selectReplySort(sort, rootComment) } }
                    ).padding(.horizontal, pad).padding(.vertical, 10)
                    repliesContentBody(snapshot: snapshot, blockedAuthorMIDs: blockedAuthorMIDs, pad: pad)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y <= -geometry.contentInsets.top + 1
            } action: { _, atTop in
                if isScrollAtTop != atTop { isScrollAtTop = atTop }
            }
            .modifier(
                CommentSubReplyDismissGestureModifier(
                    enablesPullDown: enablesPullDownDismiss && onPanelDismiss != nil,
                    enablesRightSwipe: onPanelDismiss != nil,
                    isScrollAtTop: isScrollAtTop,
                    onDismiss: { onPanelDismiss?() }))
            .defersRemoteImageLoadsDuringFastScroll().nativeTopScrollEdgeEffect().task(
                id: "\(store.contentRevision)-\(isActiveScreen)"
            ) {
                guard isActiveScreen else { return }
                await loadReplies(rootComment)
            }.task(id: "\(isActiveScreen)-\(highlightedReplyID ?? -1)-\(snapshot.state)-\(snapshot.replies.count)") {
                guard isActiveScreen, let targetID = highlightedReplyID, !didCompleteLoadedAnchorScroll,
                    snapshot.replies.contains(where: { $0.id == targetID })
                else { return }
                let isLoaded = snapshot.state == .loaded
                if treeCoordinator.isTreeMode {
                    treeCoordinator.expandAncestors(of: targetID, in: snapshot.replies, rootID: rootComment.rpid)
                }
                try? await Task.sleep(for: .milliseconds(isLoaded ? 180 : 120))
                guard !Task.isCancelled else { return }
                if isLoaded { didCompleteLoadedAnchorScroll = true }
                if reduceMotion {
                    proxy.scrollTo(targetID, anchor: .center)
                } else {
                    withAnimation(.easeInOut(duration: 0.25)) { proxy.scrollTo(targetID, anchor: .center) }
                }
                if isLoaded {
                    anchorHighlightTrigger &+= 1
                    try? await Task.sleep(for: .milliseconds(220))
                    guard !Task.isCancelled else { return }
                    proxy.scrollTo(targetID, anchor: .center)
                }
            }.onChange(of: treeCoordinator.focusScrollRevision) { _, _ in
                guard let targetID = treeCoordinator.focusedNodeID else { return }
                DispatchQueue.main.async {
                    if reduceMotion {
                        proxy.scrollTo(targetID, anchor: .center)
                    } else {
                        withAnimation(.easeInOut(duration: 0.25)) { proxy.scrollTo(targetID, anchor: .center) }
                    }
                }
            }
        }.commentTreeLoadConfirmation(coordinator: treeCoordinator) {
            treeCoordinator.startLoadingAllAndEnableTree(
                totalCount: totalReplyCount, stateProvider: treeStateSnapshot,
                loadMore: { await loadMoreReplies(rootComment) }, loadFolded: { await loadFoldedReplies(rootComment) })
        }
    }
    @ViewBuilder private func repliesContentBody(
        snapshot: VideoDetailCommentThreadRepliesSnapshot, blockedAuthorMIDs: Set<Int>, pad: CGFloat
    ) -> some View {
        if snapshot.replies.isEmpty && snapshot.state.isLoading {
            CommentLoadingSkeletonList().padding(.horizontal, pad).padding(.vertical, 6)
        } else if snapshot.replies.isEmpty, case .failed(let message) = snapshot.state {
            CommentErrorView(message: message) { Task { await reloadReplies(rootComment) } }.padding(.horizontal, pad)
                .padding(.vertical, 16)
        } else if snapshot.replies.isEmpty {
            EmptyStateView(title: "暂无回复", systemImage: "bubble.left.and.bubble.right", message: "这条评论还没有可展示的回复。")
                .padding(.horizontal, pad).padding(.vertical, 16)
        } else {
            LazyVStack(alignment: .leading, spacing: 0) {
                if treeCoordinator.isTreeMode {
                    let displaysByID = snapshot.replyDisplaysByID
                    let nodes = treeCoordinator.visibleNodes(
                        replies: snapshot.replies, rootID: rootComment.rpid, blockedMIDs: blockedAuthorMIDs)
                    if !nodes.isEmpty && nodes.allSatisfy({ $0.depth == 0 && !$0.hasChildren }) {
                        Text("当前为树状视图（当前回复均为直接回复主评论，暂无嵌套分支）").font(.caption2).foregroundStyle(.secondary).padding(
                            .horizontal, pad
                        ).padding(.vertical, 6)
                    }
                    ForEach(nodes) { node in
                        let item =
                            displaysByID[node.id]
                            ?? VideoDetailCommentReplyDisplayItem(
                                id: node.comment.id, reply: node.comment,
                                display: VideoDetailCommentDisplayModel(comment: node.comment), canShowDialog: false)
                        CommentThreadedNodeRow(
                            node: node, isCollapsed: treeCoordinator.collapsedNodeIDs.contains(node.id),
                            isHighlighted: node.id == highlightedReplyID || node.id == treeCoordinator.focusedNodeID,
                            highlightTrigger: node.id == highlightedReplyID ? anchorHighlightTrigger : treeCoordinator.focusScrollRevision,
                            onToggleCollapse: node.hasChildren
                                ? { treeCoordinator.toggleCollapse(nodeID: node.id) } : nil,
                            onFocusParent: node.parentID != nil ? { treeCoordinator.focusParent(of: node) } : nil
                        ) {
                            CommentReplyDetailRow(
                                item: item, isHighlighted: false,
                                avatarSize: node.depth > 0
                                    ? CommentRowMetrics.nestedSubReplyAvatarSize : CommentRowMetrics.subReplyAvatarSize,
                                showDialog: nil)
                        }.padding(.horizontal, pad).id(node.id)
                        Divider().padding(
                            .leading,
                            pad
                                + (node.depth > 0
                                    ? CommentRowMetrics.nestedSubReplyContentLeadingOffset
                                    : CommentRowMetrics.subReplyContentLeadingOffset)
                                + CommentThreadedLayout.indentWidth(for: node.depth)
                        ).padding(.trailing, pad)
                    }
                } else {
                    ForEach(snapshot.replyDisplays) { replyDisplay in
                        CommentReplyDetailRow(
                            item: replyDisplay, isHighlighted: replyDisplay.id == highlightedReplyID,
                            highlightTrigger: replyDisplay.id == highlightedReplyID ? anchorHighlightTrigger : 0,
                            showDialog: replyDisplay.canShowDialog ? { showDialog(replyDisplay.reply) } : nil
                        ).padding(.horizontal, pad).id(replyDisplay.id)
                        Divider().padding(.leading, pad + CommentRowMetrics.subReplyContentLeadingOffset).padding(
                            .trailing, pad)
                    }
                }
                repliesFooter(snapshot: snapshot).padding(.horizontal, pad).padding(.vertical, 12)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    private func repliesFooter(snapshot: VideoDetailCommentThreadRepliesSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if snapshot.hasLoadedReplies, snapshot.state.isLoading {
                InlineLoadingStateView(title: "加载更多回复")
            } else if case .failed(let message) = snapshot.state {
                CommentErrorView(message: message) { Task { await loadMoreReplies(rootComment) } }
            } else if snapshot.hasMoreReplies {
                footerExpandButton("查看更多回复") { await loadMoreReplies(rootComment) }
            } else if let foldCard = snapshot.foldCard {
                if snapshot.isLoadingFoldedReplies {
                    InlineLoadingStateView(title: "正在展开折叠回复")
                } else {
                    footerExpandButton(foldCard.bottomText) { await loadFoldedReplies(rootComment) }
                }
            }
        }
    }
    private func footerExpandButton(_ title: String, action: @escaping () async -> Void) -> some View {
        Button {
            Task { await action() }
        } label: {
            Label(title, systemImage: "chevron.down")
                .font(.caption.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(CommentPalette.replyAction)
    }
}
