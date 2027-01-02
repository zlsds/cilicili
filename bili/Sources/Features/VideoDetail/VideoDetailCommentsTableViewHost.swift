import Combine
import QuartzCore
import SwiftUI
import UIKit

nonisolated enum CommentShortPullRefreshPolicy {
    /// Direct downward pan translation (pt) matching Home's 42pt finger threshold so 40pt drags
    /// stay below threshold (after ~10-15pt UIScrollView touch slop) and 60pt drags trigger reliably.
    static let minimumFingerTranslation: CGFloat = 42
    /// Scroll view must genuinely start at top (`contentOffset.y + adjustedContentInset.top <= 1pt`).
    static let topOffsetTolerance: CGFloat = 1.0
    /// Horizontal-to-vertical ratio guard matching Home so tab swipes never trigger refresh.
    static let maximumHorizontalRatio: CGFloat = 0.65

    static func isAtTop(contentOffsetY: CGFloat, adjustedTopInset: CGFloat) -> Bool {
        guard contentOffsetY.isFinite, adjustedTopInset.isFinite else { return false }
        return (contentOffsetY + adjustedTopInset) <= topOffsetTolerance
    }

    static func shouldTrigger(
        didBeginAtTop: Bool,
        verticalTranslation: CGFloat,
        horizontalTranslation: CGFloat,
        isAlreadyRefreshing: Bool
    ) -> Bool {
        guard didBeginAtTop,
            !isAlreadyRefreshing,
            verticalTranslation.isFinite,
            horizontalTranslation.isFinite,
            verticalTranslation >= minimumFingerTranslation
        else { return false }
        return abs(horizontalTranslation) <= verticalTranslation * maximumHorizontalRatio
    }
}

@MainActor struct VideoDetailCommentsCellEnvironment {
    let dependencies: AppDependencies
    let libraryStore: LibraryStore
    let appTintColor: Color
    let commentBodyCollapseLineLimit, commentInlineReplyExpandThreshold: Int
    let commentLikeTarget: CommentLikeTarget?
    let commentTimestampJumpContext: CommentTimestampJumpContext?
    let commentModerationContext: CommentModerationContext?
    let commentActionCoordinator: CommentActionCoordinator?
    let openAppURL: ((URL) -> Void)?
    var longPressCommentActionsEnabled: Bool = false
    var interactionAccountScope: String? = nil
    var emoteTapHandler: ((BiliEmotePreviewItem) -> Void)? = nil
    var dynamicTypeSize: DynamicTypeSize = .large
}

@MainActor struct VideoDetailCommentsTableViewHost: UIViewRepresentable {
    let store: VideoDetailCommentsRenderStore
    let actions: VideoDetailCommentsSectionActions
    let horizontalPadding: CGFloat
    var trailingPadding: CGFloat? = nil
    let ownerMID: Int?
    let diagnosticsMetricsID: String
    let cellEnvironment: VideoDetailCommentsCellEnvironment
    let context: VideoDetailCommentsPageContext
    func makeCoordinator() -> Coordinator { Coordinator(props: coordinatorProps) }
    func makeUIView(context: Context) -> VideoDetailCommentsTableContainerView {
        let tableView = Coordinator.makeTableView()
        tableView.delegate = context.coordinator
        tableView.prefetchDataSource = context.coordinator
        let container = VideoDetailCommentsTableContainerView(tableView: tableView)
        context.coordinator.attach(to: tableView, in: container, scrollAdjustment: self.context.scrollAdjustment)
        return container
    }
    func updateUIView(_ view: VideoDetailCommentsTableContainerView, context: Context) {
        context.coordinator.update(
            props: coordinatorProps, container: view, scrollAdjustment: self.context.scrollAdjustment)
    }
    static func dismantleUIView(_ view: VideoDetailCommentsTableContainerView, coordinator: Coordinator) {
        coordinator.detach(from: view)
    }
    private var coordinatorProps: Coordinator.Props {
        let effectiveTrailing = trailingPadding ?? horizontalPadding
        return Coordinator.Props(
            store: store, actions: actions, horizontalPadding: horizontalPadding,
            likeButtonTrailingPadding: max(effectiveTrailing - horizontalPadding, 0), ownerMID: ownerMID,
            diagnosticsMetricsID: diagnosticsMetricsID, cellEnvironment: cellEnvironment, tab: context.tab,
            topInset: context.topInset, bottomInset: context.bottomInset,
            minimumPlayerHeight: context.minimumPlayerHeight, isActive: context.isActive,
            showsInlineHeader: context.showsInlineHeader,
            tabSwipeDriver: context.tabSwipeDriver, sheetDriver: context.sheetDriver,
            showsBottomEdgeEffect: context.showsBottomEdgeEffect, onScrollOffsetChange: context.onScrollOffsetChange,
            onScrollPhaseChange: context.onScrollPhaseChange)
    }
}

@MainActor final class VideoDetailCommentsTableContainerView: UIView {
    let sheetChrome = VideoDetailNestedSheetChrome()
    let slideView = UIView()
    let tableView: VideoDetailCommentsTableView
    init(tableView: VideoDetailCommentsTableView) {
        self.tableView = tableView
        super.init(frame: .zero)
        backgroundColor = .clear
        isOpaque = false
        slideView.backgroundColor = UIColor(VideoDetailTheme.background)
        sheetChrome.install(in: self, wrapping: slideView, innerScrollView: tableView)
        tableView.translatesAutoresizingMaskIntoConstraints = false
        slideView.addSubview(tableView)
        NSLayoutConstraint.activate([
            tableView.leadingAnchor.constraint(equalTo: slideView.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: slideView.trailingAnchor),
            tableView.topAnchor.constraint(equalTo: slideView.topAnchor),
            tableView.bottomAnchor.constraint(equalTo: slideView.bottomAnchor),
        ])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layoutSubviews() {
        super.layoutSubviews()
        sheetChrome.layoutDidChange(bounds: bounds)
    }
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !slideView.isHidden, slideView.isUserInteractionEnabled else { return nil }
        return super.hitTest(point, with: event)
    }
}

@MainActor final class VideoDetailCommentsTableView: UITableView {
    var onLayout: (() -> Void)?
    var onStopDecelerating: (() -> Void)?
    private var lastLayoutBoundsSize: CGSize = .zero
    override init(frame: CGRect, style: UITableView.Style) { super.init(frame: frame, style: style) }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != lastLayoutBoundsSize {
            lastLayoutBoundsSize = bounds.size
            onLayout?()
        }
    }
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGestureRecognizer,
            !VideoDetailContentSheetPolicy.shouldBeginVerticalPan(
                velocity: panGestureRecognizer.velocity(in: self),
                translation: panGestureRecognizer.translation(in: self))
        {
            return false
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        guard isDecelerating else { return }
        setContentOffset(contentOffset, animated: false)
        onStopDecelerating?()
    }
}

extension View {
    fileprivate func applyingCommentsCellEnvironment(_ env: VideoDetailCommentsCellEnvironment, ownerMID: Int?)
        -> some View
    {
        self.fixedSize(horizontal: false, vertical: true).environmentObject(env.dependencies).environmentObject(
            env.libraryStore
        ).environment(\.appThemeTintColor, env.appTintColor).environment(
            \.commentBodyCollapseLineLimit, env.commentBodyCollapseLineLimit
        ).environment(\.commentInlineReplyExpandThreshold, env.commentInlineReplyExpandThreshold).environment(
            \.commentLikeTarget, env.commentLikeTarget
        ).environment(\.commentInteractionAccountScope, env.interactionAccountScope).environment(
            \.commentTimestampJumpContext, env.commentTimestampJumpContext
        ).environment(\.commentModerationContext, env.commentModerationContext).environment(
            \.commentActionCoordinator, env.commentActionCoordinator
        ).environment(
            \.commentEmoteTapHandler, env.emoteTapHandler ?? env.commentActionCoordinator?.emoteTapHandler
        ).environment(\.openAppURLAction, env.openAppURL).environment(\.commentContentOwnerMID, ownerMID)
            .environment(\.dynamicTypeSize, env.dynamicTypeSize)
    }
}

@MainActor private func makeClearHostingController<Root: View>(
    rootView: Root, sizingOptions: UIHostingControllerSizingOptions = []
) -> UIHostingController<Root> {
    let controller = UIHostingController(rootView: rootView)
    controller.sizingOptions = sizingOptions
    controller.safeAreaRegions = []
    controller.view.backgroundColor = .clear
    return controller
}

@MainActor final class VideoDetailHostingTableViewCell<Root: View>: UITableViewCell {
    private var hostingController: UIHostingController<Root>?
    private var edgeConstraints: [NSLayoutConstraint] = []
    private var usesAutoLayoutSizing = false
    private var lastContentKeyMatches: ((Any) -> Bool)?
    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        clipsToBounds = true
        contentView.backgroundColor = .clear
        contentView.clipsToBounds = true
        backgroundConfiguration = .clear()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layoutSubviews() {
        super.layoutSubviews()
        if !usesAutoLayoutSizing, let hostedView = hostingController?.view, hostedView.frame != contentView.bounds {
            hostedView.frame = contentView.bounds
        }
    }
    func configure(rootView: Root, tracksIntrinsicContentSize: Bool = false) {
        lastContentKeyMatches = nil
        apply(rootView: rootView, tracksIntrinsicContentSize: tracksIntrinsicContentSize)
    }
    func configure<Key: Equatable>(
        rootView: Root, contentKey: Key, tracksIntrinsicContentSize: Bool = false
    ) {
        if let hostingController,
            usesAutoLayoutSizing == tracksIntrinsicContentSize,
            lastContentKeyMatches?(contentKey) == true
        {
            if !usesAutoLayoutSizing, hostingController.view.frame != contentView.bounds {
                hostingController.view.frame = contentView.bounds
            }
            return
        }
        lastContentKeyMatches = { ($0 as? Key) == contentKey }
        apply(rootView: rootView, tracksIntrinsicContentSize: tracksIntrinsicContentSize)
    }
    private func apply(rootView: Root, tracksIntrinsicContentSize: Bool) {
        let targetOptions: UIHostingControllerSizingOptions = tracksIntrinsicContentSize ? [.intrinsicContentSize] : []
        if let hostingController {
            if hostingController.sizingOptions != targetOptions {
                hostingController.sizingOptions = targetOptions
            }
            updateLayoutMode(for: hostingController.view, usesAutoLayout: tracksIntrinsicContentSize)
            hostingController.rootView = rootView
            if tracksIntrinsicContentSize {
                hostingController.view.invalidateIntrinsicContentSize()
                hostingController.view.setNeedsLayout()
            } else if hostingController.view.frame != contentView.bounds {
                hostingController.view.frame = contentView.bounds
            }
            return
        }
        let controller = makeClearHostingController(rootView: rootView, sizingOptions: targetOptions)
        contentView.addSubview(controller.view)
        usesAutoLayoutSizing = !tracksIntrinsicContentSize
        updateLayoutMode(for: controller.view, usesAutoLayout: tracksIntrinsicContentSize)
        hostingController = controller
    }
    private func updateLayoutMode(for hostedView: UIView, usesAutoLayout: Bool) {
        guard usesAutoLayoutSizing != usesAutoLayout else { return }
        usesAutoLayoutSizing = usesAutoLayout
        if usesAutoLayout {
            hostedView.translatesAutoresizingMaskIntoConstraints = false
            hostedView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            hostedView.setContentHuggingPriority(.defaultLow, for: .horizontal)
            if edgeConstraints.isEmpty {
                edgeConstraints = [
                    hostedView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
                    hostedView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
                    hostedView.topAnchor.constraint(equalTo: contentView.topAnchor),
                    hostedView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
                ]
            }
            NSLayoutConstraint.activate(edgeConstraints)
        } else {
            if !edgeConstraints.isEmpty {
                NSLayoutConstraint.deactivate(edgeConstraints)
            }
            hostedView.translatesAutoresizingMaskIntoConstraints = true
            hostedView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            hostedView.frame = contentView.bounds
        }
    }
}

private struct VideoDetailCommentRowContentKey: Equatable {
    let storeObjectID: ObjectIdentifier
    let displayItem: VideoDetailCommentDisplayItem
    let horizontalPadding: CGFloat
    let likeButtonTrailingPadding: CGFloat
    let ownerMID: Int?
    let isExpanded: Bool
    let commentBodyCollapseLineLimit: Int
    let commentInlineReplyExpandThreshold: Int
    let commentTimestampDuration: Int?
    let commentLikeTarget: CommentLikeTarget?
    let longPressCommentActionsEnabled: Bool
    let interactionAccountScope: String?
    let appTintColor: Color
    let canReplyToComment: Bool
    let dynamicTypeSize: DynamicTypeSize
}

typealias VideoDetailCommentContentCell = VideoDetailHostingTableViewCell<AnyView>
private typealias VideoDetailCommentRowCell = VideoDetailHostingTableViewCell<VideoDetailCommentRowHostView>

private struct VideoDetailCommentRowHostView: View {
    let displayItem: VideoDetailCommentDisplayItem
    let horizontalPadding: CGFloat
    let likeButtonTrailingPadding: CGFloat
    let ownerMID: Int?
    let cellEnvironment: VideoDetailCommentsCellEnvironment
    let showReplies: () -> Void
    let showReplyInThread: (Comment) -> Void
    let replyToComment: ((Comment) -> Void)?
    let onExpandText: (() -> Void)?
    let fixedWidth: CGFloat?
    let isOffscreenMeasurement: Bool
    var body: some View {
        VStack(spacing: 0) {
            CommentRow(
                item: displayItem, likeButtonTrailingPadding: likeButtonTrailingPadding,
                longPressActionsEnabled: cellEnvironment.longPressCommentActionsEnabled,
                showReplies: showReplies, showReplyInThread: showReplyInThread,
                replyToComment: replyToComment, onExpandText: onExpandText
            ).equatable().padding(.horizontal, horizontalPadding)
            Divider().padding(.leading, horizontalPadding + CommentRowMetrics.contentLeadingOffset).padding(
                .trailing, horizontalPadding)
        }.frame(width: fixedWidth, alignment: .topLeading).applyingCommentsCellEnvironment(
            cellEnvironment, ownerMID: ownerMID
        ).environment(\.isOffscreenCommentHeightMeasurement, isOffscreenMeasurement)
    }
}

@MainActor extension VideoDetailCommentsTableViewHost {
    final class Coordinator: NSObject, UITableViewDelegate, UITableViewDataSourcePrefetching {
        nonisolated enum Item: Hashable {
            case header
            case loading
            case error(String)
            case reloadPrompt
            case empty
            case spacer
            case comment(Int)
            case footer
            var isUnavailableState: Bool {
                switch self {
                case .empty, .reloadPrompt, .error: true
                default: false
                }
            }
        }
        struct Props {
            let store: VideoDetailCommentsRenderStore
            let actions: VideoDetailCommentsSectionActions
            let horizontalPadding: CGFloat
            let likeButtonTrailingPadding: CGFloat
            let ownerMID: Int?
            let diagnosticsMetricsID: String
            let cellEnvironment: VideoDetailCommentsCellEnvironment
            let tab: VideoDetailContentTab
            let topInset, bottomInset, minimumPlayerHeight: CGFloat
            let isActive: Bool
            let showsInlineHeader: Bool
            let tabSwipeDriver: VideoDetailTabSwipeDriver?
            let sheetDriver: VideoDetailContentSheetDriver?
            let showsBottomEdgeEffect: Bool
            let onScrollOffsetChange: ((VideoDetailContentTab, CGFloat) -> Void)?
            let onScrollPhaseChange: ((VideoDetailContentTab, ScrollPhase) -> Void)?
        }
        private enum SectionID { static let main = 0 }
        private struct HeaderSignature: Equatable {
            let replyCountText: String?
            let selectedSort: CommentSort
            let inputDisable: Bool
            let inputDisableText: String?
        }
        private struct FooterSignature: Equatable {
            let loadMoreState: LoadingState
            let hasMoreComments: Bool
            let foldCard: CommentFoldCard?
            let isLoadingFoldedComments: Bool
        }
        private static let listTopPadding: CGFloat = 20
        private static let cellReuseIdentifier = "comments.cell"
        private static let unavailableCellReuseIdentifier = "comments.unavailable.cell"
        private static let commentCellReuseIdentifier = "comments.row.cell"
        private static let defaultEstimatedRowHeight: CGFloat = 96
        static let logsHeightDebug = ProcessInfo.processInfo.arguments.contains("--ui-test-comment-pagination")
        private var props: Props
        private weak var containerView: VideoDetailCommentsTableContainerView?
        private weak var tableView: VideoDetailCommentsTableView?
        private var dataSource: UITableViewDiffableDataSource<Int, Item>?
        private var storeCancellable, translationCancellable: AnyCancellable?
        private var deferredSeedTask: Task<Void, Never>?
        private var prefetchTask: Task<Void, Never>?
        private var refreshTask: Task<Void, Never>?
        private var activeRefreshControlTaskToken: UUID?
        private var didTriggerLowThresholdRefreshForCurrentDrag = false
        private var didBeginDragWithNestedSheetBlocked = false
        private var didBeginRefreshDragAtTop = false
        private var lastRefreshGestureAdmitted = false
        private var didRejectRefreshGestureByDirection = false
        private var pendingDeferredSeedItems: [Item] = []
        private var pendingDeferredSeedWidth: CGFloat = 0
        private var lastPrefetchBatchIDs: [Int] = []
        private var lastErrorItem: Item?
        private var needsRelayoutOnActivation = false
        private var needsInitialSnapshotApply = false
        private var isAttached = false
        private var refreshScheduled = false
        private var layoutAdjustmentScheduled = false
        private var itemsByID: [Int: VideoDetailCommentDisplayItem] = [:]
        private var expandedCommentIDs: Set<Int> = []
        private var lastHeaderSignature: HeaderSignature?
        private var lastFooterSignature: FooterSignature?
        private var lastSelectedSort: CommentSort?
        private var lastLoggedCommentsRefreshSignature: CommentsRefreshLogSignature?
        private struct CommentsRefreshLogSignature: Equatable {
            let metricsID: String
            let sort: String
            let itemCount: Int
            let hasError: Bool
            let isAnomaly: Bool
        }
        private var appliedTopInset: CGFloat = 0
        private var lastAdjustmentToken: Int?
        private var pendingScrollAdjustment: VideoDetailScrollAdjustment?
        private var pendingVirtualOffset: CGFloat?
        private var isApplyingSwipeScrollOffset = false
        private var lastReportedVirtualOffset: CGFloat?
        private var lastPhase: ScrollPhase = .idle
        private var requestedLoadMoreToken: Int?
        private var previousLoadMoreState: LoadingState = .idle
        private var consecutiveLoadMoreFailures = 0
        private var cachedRowHeights: [Item: CGFloat] = [:]
        private var seededHeights: [Item: CGFloat] = [:]
        private var appliedCommentCount = 0
        private var lastHydrationRefreshGeneration = -1
        private var lastAppliedNonAppendRevision = -1
        private var lastCachedWidth: CGFloat = 0
        private var lastWidthChangeTimestamp: CFTimeInterval = 0
        private var widthResizeDebounceTask: Task<Void, Never>?
        private var lastEmptyStateMinimumHeight: CGFloat = 0
        private lazy var sizingHostController = makeClearHostingController(rootView: AnyView(EmptyView()))
        private var sizingCommentHostController: UIHostingController<VideoDetailCommentRowHostView>?
        private var suppressionScopeID = UUID()
        private(set) var diffableApplyCountForTesting = 0
        private(set) var commentReconfigurationCountForTesting = 0
        var seededHeightCountForTesting: Int { seededHeights.count }
        var cachedHeightCountForTesting: Int { cachedRowHeights.count }
        func seededHeightForTesting(commentID: Int) -> CGFloat? { seededHeights[.comment(commentID)] }
        init(props: Props) {
            self.props = props
            super.init()
        }
        static func makeTableView() -> VideoDetailCommentsTableView {
            let view = VideoDetailCommentsTableView(frame: .zero, style: .plain)
            view.backgroundColor = .clear
            view.separatorStyle = .none
            view.rowHeight = UITableView.automaticDimension
            view.estimatedRowHeight = Coordinator.defaultEstimatedRowHeight
            view.sectionHeaderHeight = 0
            view.sectionFooterHeight = 0
            view.contentInsetAdjustmentBehavior = .never
            view.insetsContentViewsToSafeArea = false
            view.alwaysBounceVertical = true
            view.showsVerticalScrollIndicator = false
            view.showsHorizontalScrollIndicator = false
            view.keyboardDismissMode = .onDrag
            view.accessibilityIdentifier = "comments.list"
            return view
        }
        func attach(
            to view: VideoDetailCommentsTableView, in container: VideoDetailCommentsTableContainerView,
            scrollAdjustment: VideoDetailScrollAdjustment?
        ) {
            guard !isAttached else { return }
            isAttached = true
            containerView = container
            tableView = view
            view.prefetchDataSource = self
            view.onLayout = { [weak self] in self?.scheduleLayoutAdjustment() }
            view.onStopDecelerating = { [weak self] in
                self?.containerView?.sheetChrome.handleInnerDidEndScroll()
                self?.reportPhase(.idle)
            }
            view.register(VideoDetailCommentContentCell.self, forCellReuseIdentifier: Self.cellReuseIdentifier)
            view.register(
                VideoDetailCommentContentCell.self, forCellReuseIdentifier: Self.unavailableCellReuseIdentifier)
            view.register(VideoDetailCommentRowCell.self, forCellReuseIdentifier: Self.commentCellReuseIdentifier)
            let dataSource = UITableViewDiffableDataSource<Int, Item>(tableView: view) {
                [weak self] tableView, indexPath, item in
                guard let self else { return nil }
                if case .comment(let id) = item, let displayItem = self.itemsByID[id] {
                    let cell = tableView.dequeueReusableCell(
                        withIdentifier: Self.commentCellReuseIdentifier, for: indexPath)
                    if let rowCell = cell as? VideoDetailCommentRowCell {
                        let needsSelfSizing =
                            self.cachedRowHeights[item] == nil && self.seededHeights[item] == nil
                        rowCell.configure(
                            rootView: self.makeCommentRowHostView(
                                displayItem: displayItem, id: id, fixedWidth: nil, isOffscreenMeasurement: false),
                            contentKey: self.makeCommentRowContentKey(displayItem: displayItem, id: id),
                            tracksIntrinsicContentSize: needsSelfSizing)
                    }
                    return cell
                }
                let reuseIdentifier =
                    item.isUnavailableState ? Self.unavailableCellReuseIdentifier : Self.cellReuseIdentifier
                let cell = tableView.dequeueReusableCell(withIdentifier: reuseIdentifier, for: indexPath)
                if let contentCell = cell as? VideoDetailCommentContentCell {
                    contentCell.configure(
                        rootView: AnyView(self.injectedCellEnvironment(self.cellContent(for: item))),
                        tracksIntrinsicContentSize: true)
                }
                return cell
            }
            self.dataSource = dataSource
            appliedTopInset = props.sheetDriver != nil ? 0 : max(props.topInset, 0)
            view.contentInset = UIEdgeInsets(top: appliedTopInset, left: 0, bottom: max(props.bottomInset, 0), right: 0)
            view.verticalScrollIndicatorInsets.top = appliedTopInset
            view.contentOffset = CGPoint(x: 0, y: -appliedTopInset)
            container.sheetChrome.setActiveTab(props.isActive)
            container.sheetChrome.configureBottomEdgeEffect(
                enabled: props.showsBottomEdgeEffect, isActiveContent: props.isActive)
            container.sheetChrome.attach(to: props.sheetDriver)
            syncTabSwipeRegistration(tableView: view, container: container, resetTransform: false)
            view.panGestureRecognizer.addTarget(self, action: #selector(handleRefreshPan(_:)))
            syncRefreshControlAttachment(on: view)
            subscribeToStore()
            if view.bounds.width > 10 {
                needsInitialSnapshotApply = false
                lastCachedWidth = view.bounds.width
                refreshSnapshot(reloadData: true)
            } else {
                needsInitialSnapshotApply = true
            }
            lastSelectedSort = props.store.selectedSort
            pendingVirtualOffset = 0
            if let scrollAdjustment, scrollAdjustment.tab == props.tab { pendingScrollAdjustment = scrollAdjustment }
            scheduleLayoutAdjustment()
        }
        func detach(from container: VideoDetailCommentsTableContainerView) {
            container.sheetChrome.configureBottomEdgeEffect(enabled: false, isActiveContent: false)
            container.sheetChrome.detach()
            props.tabSwipeDriver?.unregisterCommentsViews(slideView: container.slideView)
            storeCancellable?.cancel()
            storeCancellable = nil
            translationCancellable?.cancel()
            translationCancellable = nil
            deferredSeedTask?.cancel()
            deferredSeedTask = nil
            widthResizeDebounceTask?.cancel()
            widthResizeDebounceTask = nil
            prefetchTask?.cancel()
            prefetchTask = nil
            cancelActiveRefreshControlTask(endRefreshing: true)
            resetRefreshPanTracking()
            tableView?.panGestureRecognizer.removeTarget(self, action: #selector(handleRefreshPan(_:)))
            if let existingRefreshControl = tableView?.refreshControl {
                existingRefreshControl.removeTarget(
                    self, action: #selector(handleRefreshControlTriggered(_:)), for: .valueChanged)
            }
            lastPrefetchBatchIDs = []
            tableView?.onLayout = nil
            tableView?.onStopDecelerating = nil
            tableView?.delegate = nil
            tableView?.prefetchDataSource = nil
            containerView = nil
            isAttached = false
            let scope = suppressionScopeID
            Task { await RemoteImageLoadSuppressionGate.shared.setSuppressed(false, for: scope) }
        }
        func update(
            props: Props, container: VideoDetailCommentsTableContainerView,
            scrollAdjustment: VideoDetailScrollAdjustment?
        ) {
            containerView = container
            let collapseLineLimitChanged =
                self.props.cellEnvironment.commentBodyCollapseLineLimit
                != props.cellEnvironment.commentBodyCollapseLineLimit
                || self.props.cellEnvironment.commentInlineReplyExpandThreshold
                    != props.cellEnvironment.commentInlineReplyExpandThreshold
            let paddingChanged =
                abs(self.props.horizontalPadding - props.horizontalPadding) > 0.5
                || abs(self.props.likeButtonTrailingPadding - props.likeButtonTrailingPadding) > 0.5
            let oldTimestampDuration = self.props.cellEnvironment.commentTimestampJumpContext?.videoDurationSeconds
            let newTimestampDuration = props.cellEnvironment.commentTimestampJumpContext?.videoDurationSeconds
            let affectedDurationItems = Self.timestampDurationAffectedCommentItems(
                oldDuration: oldTimestampDuration, newDuration: newTimestampDuration, itemsByID: itemsByID)
            let ownerMIDChanged = self.props.ownerMID != props.ownerMID
            let previousOwnerMID = self.props.ownerMID
            let currentOwnerMID = props.ownerMID
            let longPressChanged =
                self.props.cellEnvironment.longPressCommentActionsEnabled
                != props.cellEnvironment.longPressCommentActionsEnabled
            let accountScopeChanged =
                self.props.cellEnvironment.interactionAccountScope
                != props.cellEnvironment.interactionAccountScope
            let dynamicTypeSizeChanged =
                self.props.cellEnvironment.dynamicTypeSize
                != props.cellEnvironment.dynamicTypeSize
            let likeTargetChanged =
                self.props.cellEnvironment.commentLikeTarget
                != props.cellEnvironment.commentLikeTarget
            let appTintChanged =
                self.props.cellEnvironment.appTintColor
                != props.cellEnvironment.appTintColor
            let fullReloadLayoutChanged =
                paddingChanged || collapseLineLimitChanged || dynamicTypeSizeChanged
                || longPressChanged || accountScopeChanged || likeTargetChanged || appTintChanged
            let showsInlineHeaderChanged = self.props.showsInlineHeader != props.showsInlineHeader
            let activeChanged = self.props.isActive != props.isActive
            let topInsetChanged = abs(self.props.topInset - props.topInset) > 0.5
            let bottomInsetChanged = abs(self.props.bottomInset - props.bottomInset) > 0.5
            let minPlayerHeightChanged = abs(self.props.minimumPlayerHeight - props.minimumPlayerHeight) > 0.5
            let sheetDriverChanged = self.props.sheetDriver !== props.sheetDriver
            let previousDriver = self.props.tabSwipeDriver
            let previousGrabberPadding = self.props.sheetDriver?.configuration.isCompactStacked == true
            let storeChanged = props.store !== self.props.store
            let metricsIDChanged = props.diagnosticsMetricsID != self.props.diagnosticsMetricsID
            self.props = props
            let currentGrabberPadding = props.sheetDriver?.configuration.isCompactStacked == true
            container.sheetChrome.setActiveTab(props.isActive)
            container.sheetChrome.attach(to: props.sheetDriver)
            let headerPaddingChanged = previousGrabberPadding != currentGrabberPadding
            if previousDriver !== props.tabSwipeDriver {
                previousDriver?.unregisterCommentsViews(slideView: container.slideView)
            }
            syncTabSwipeRegistration(tableView: tableView, container: container, resetTransform: true)
            if props.tabSwipeDriver?.isTransitionActive != true {
                container.sheetChrome.configureBottomEdgeEffect(
                    enabled: props.showsBottomEdgeEffect, isActiveContent: props.isActive)
            }
            if storeChanged {
                cancelActiveRefreshControlTask(endRefreshing: true)
                expandedCommentIDs.removeAll()
                lastHydrationRefreshGeneration = -1
                if Self.logsHeightDebug { NSLog("CILICILI-HEIGHT clearAll storeChanged") }
                deferredSeedTask?.cancel()
                deferredSeedTask = nil
                widthResizeDebounceTask?.cancel()
                widthResizeDebounceTask = nil
                pendingDeferredSeedItems = []
                pendingDeferredSeedWidth = 0
                prefetchTask?.cancel()
                prefetchTask = nil
                lastPrefetchBatchIDs = []
                lastErrorItem = nil
                needsRelayoutOnActivation = !props.isActive
                cachedRowHeights.removeAll()
                seededHeights.removeAll()
                appliedCommentCount = 0
                lastAppliedNonAppendRevision = -1
                subscribeToStore()
                lastSelectedSort = props.store.selectedSort
                lastHeaderSignature = nil
                lastFooterSignature = nil
                lastLoggedCommentsRefreshSignature = nil
                if (tableView?.bounds.width ?? 0) > 10 {
                    needsInitialSnapshotApply = false
                    refreshSnapshot(reloadData: true)
                } else {
                    lastCachedWidth = 0
                    needsInitialSnapshotApply = true
                }
            } else if showsInlineHeaderChanged {
                cachedRowHeights[.header] = nil
                seededHeights[.header] = nil
                lastHeaderSignature = nil
                if metricsIDChanged { lastLoggedCommentsRefreshSignature = nil }
                if !props.isActive { needsRelayoutOnActivation = true }
                if !needsInitialSnapshotApply || (tableView?.bounds.width ?? 0) > 10 {
                    refreshSnapshot(reloadData: true)
                }
            } else if metricsIDChanged {
                lastLoggedCommentsRefreshSignature = nil
                expandedCommentIDs.removeAll()
                cachedRowHeights.removeAll()
                seededHeights.removeAll()
                pendingVirtualOffset = 0
                deferredSeedTask?.cancel()
                deferredSeedTask = nil
                pendingDeferredSeedItems = []
                pendingDeferredSeedWidth = 0
            }
            if fullReloadLayoutChanged {
                if collapseLineLimitChanged || paddingChanged || dynamicTypeSizeChanged {
                    deferredSeedTask?.cancel()
                    deferredSeedTask = nil
                    pendingDeferredSeedItems = []
                    pendingDeferredSeedWidth = 0
                    cachedRowHeights.removeAll()
                    seededHeights.removeAll()
                    if !props.isActive { needsRelayoutOnActivation = true }
                    if !needsInitialSnapshotApply, let tableView, tableView.bounds.width > 10 {
                        let items = makeItems(store: props.store, itemsByID: itemsByID)
                        seedMissingItems(items: items, width: tableView.bounds.width)
                    }
                } else if headerPaddingChanged {
                    cachedRowHeights[.header] = nil
                    seededHeights[.header] = nil
                    if !props.isActive { needsRelayoutOnActivation = true }
                    if !needsInitialSnapshotApply, let tableView, tableView.bounds.width > 10 {
                        seedMissingItems(items: [.header], width: tableView.bounds.width)
                    }
                }
                if !needsInitialSnapshotApply || (tableView?.bounds.width ?? 0) > 10 {
                    if let dataSource {
                        dataSource.applySnapshotUsingReloadData(dataSource.snapshot())
                    } else {
                        tableView?.reloadData()
                    }
                }
            } else if headerPaddingChanged || ownerMIDChanged || !affectedDurationItems.isEmpty {
                if headerPaddingChanged {
                    cachedRowHeights[.header] = nil
                    seededHeights[.header] = nil
                    if !props.isActive { needsRelayoutOnActivation = true }
                }
                if !needsInitialSnapshotApply, let dataSource {
                    var snapshot = dataSource.snapshot()
                    let snapshotIDs = Set(snapshot.itemIdentifiers)
                    var targetsToReconfigure: [Item] = []
                    var seenTargets = Set<Item>()
                    let canSeedNow = VideoDetailCommentHeightSeedingPolicy.shouldSeedOffscreen(
                        isActive: props.isActive || props.tabSwipeDriver?.isTransitionActive == true,
                        width: tableView?.bounds.width ?? 0)
                    if headerPaddingChanged, snapshotIDs.contains(.header), seenTargets.insert(.header).inserted {
                        targetsToReconfigure.append(.header)
                        if canSeedNow, let tableView {
                            measureSeedHeight(for: .header, width: tableView.bounds.width)
                        }
                    }
                    if ownerMIDChanged, !itemsByID.isEmpty {
                        for item in snapshot.itemIdentifiers {
                            guard case .comment(let id) = item, let displayItem = itemsByID[id] else { continue }
                            if Self.commentMatchesOwnerMID(displayItem, ownerMID: previousOwnerMID)
                                || Self.commentMatchesOwnerMID(displayItem, ownerMID: currentOwnerMID)
                            {
                                cachedRowHeights.removeValue(forKey: item)
                                seededHeights.removeValue(forKey: item)
                                if seenTargets.insert(item).inserted {
                                    targetsToReconfigure.append(item)
                                    if canSeedNow, let tableView {
                                        measureSeedHeight(for: item, width: tableView.bounds.width)
                                    }
                                }
                            }
                        }
                    }
                    for item in affectedDurationItems where snapshotIDs.contains(item) {
                        cachedRowHeights.removeValue(forKey: item)
                        seededHeights.removeValue(forKey: item)
                        if seenTargets.insert(item).inserted {
                            targetsToReconfigure.append(item)
                            if canSeedNow, let tableView {
                                measureSeedHeight(for: item, width: tableView.bounds.width)
                            }
                        }
                    }
                    if !targetsToReconfigure.isEmpty {
                        snapshot.reconfigureItems(targetsToReconfigure)
                        dataSource.apply(snapshot, animatingDifferences: false)
                        diffableApplyCountForTesting += 1
                        if let tableView {
                            UIView.performWithoutAnimation {
                                tableView.beginUpdates()
                                tableView.endUpdates()
                            }
                        }
                    }
                }
            }
            if activeChanged {
                if props.isActive {
                    relayoutForVisibilityIfNeeded(forceEvenIfInactive: false)
                } else {
                    cancelActiveRefreshControlTask(endRefreshing: true)
                    deferredSeedTask?.cancel()
                    deferredSeedTask = nil
                    pendingDeferredSeedItems = []
                    pendingDeferredSeedWidth = 0
                    prefetchTask?.cancel()
                    prefetchTask = nil
                    lastPrefetchBatchIDs = []
                }
                if props.tabSwipeDriver == nil { updateAccessibility() }
            }
            if let tableView {
                syncRefreshControlAttachment(on: tableView)
                syncRefreshControlState(on: tableView)
            }
            var hasNewScrollAdjustment = false
            if let scrollAdjustment, scrollAdjustment.tab == props.tab, scrollAdjustment.token != lastAdjustmentToken {
                pendingScrollAdjustment = scrollAdjustment
                hasNewScrollAdjustment = true
            }
            let widthChanged = (tableView?.bounds.width ?? 0) > 10
                && abs((tableView?.bounds.width ?? 0) - lastCachedWidth) > 0.5
            let needsLayoutAdjustment =
                storeChanged || showsInlineHeaderChanged || fullReloadLayoutChanged || headerPaddingChanged
                || activeChanged || topInsetChanged || bottomInsetChanged || minPlayerHeightChanged
                || sheetDriverChanged || hasNewScrollAdjustment || needsInitialSnapshotApply
                || pendingVirtualOffset != nil || widthChanged
            if needsLayoutAdjustment {
                scheduleLayoutAdjustment()
            }
        }
        private func syncTabSwipeRegistration(
            tableView: VideoDetailCommentsTableView?, container: VideoDetailCommentsTableContainerView,
            resetTransform: Bool
        ) {
            if let tableView, let tabSwipeDriver = props.tabSwipeDriver {
                tabSwipeDriver.registerCommentsViews(
                    slideView: container.slideView, tableView: tableView, isActive: props.isActive,
                    alignScrollOffset: { [weak self] offset in self?.alignVirtualScrollOffsetForSwipe(offset) })
            } else {
                if resetTransform { container.slideView.transform = .identity }
                updateAccessibility()
            }
        }
        private func subscribeToStore() {
            storeCancellable = props.store.$snapshot.dropFirst().sink { [weak self] snapshot in
                guard let self else { return }
                self.trackLoadMoreStateTransition(snapshot.loadMoreState)
                if !snapshot.isRefreshingComments {
                    self.syncRefreshControlState(on: self.tableView)
                }
                self.scheduleSnapshotRefresh()
            }
            translationCancellable = CommentTranslationStore.shared.translationToggledPublisher.sink {
                [weak self] rpid in self?.invalidateAndReloadCommentHeight(rpid)
            }
        }
        private func syncRefreshControlAttachment(on tableView: VideoDetailCommentsTableView) {
            if props.actions.refreshComments != nil {
                if tableView.refreshControl == nil {
                    let control = UIRefreshControl()
                    control.accessibilityLabel = "刷新评论"
                    control.accessibilityIdentifier = "comments.refreshControl"
                    control.addTarget(
                        self, action: #selector(handleRefreshControlTriggered(_:)), for: .valueChanged)
                    tableView.refreshControl = control
                }
            } else if let existing = tableView.refreshControl {
                existing.endRefreshing()
                existing.removeTarget(
                    self, action: #selector(handleRefreshControlTriggered(_:)), for: .valueChanged)
                tableView.refreshControl = nil
            }
        }
        private func syncRefreshControlState(on tableView: VideoDetailCommentsTableView?) {
            guard let control = tableView?.refreshControl else { return }
            if !props.store.isRefreshingComments, refreshTask == nil, control.isRefreshing {
                control.endRefreshing()
            }
        }
        private func cancelActiveRefreshControlTask(endRefreshing: Bool) {
            activeRefreshControlTaskToken = nil
            refreshTask?.cancel()
            refreshTask = nil
            resetRefreshPanTracking()
            if endRefreshing, let control = tableView?.refreshControl, control.isRefreshing {
                control.endRefreshing()
            }
        }
        private func canAdmitNativeRefresh() -> Bool {
            props.isActive
                && props.tabSwipeDriver?.isTransitionActive != true
                && lastRefreshGestureAdmitted
                && !didRejectRefreshGestureByDirection
                && !didTriggerLowThresholdRefreshForCurrentDrag
                && !didBeginDragWithNestedSheetBlocked
                && (containerView?.sheetChrome.allowsInnerTopPullToRefresh ?? true)
        }
        @objc private func handleRefreshControlTriggered(_ sender: UIRefreshControl) {
            if refreshTask != nil || props.store.isRefreshingComments {
                // Never end an active refresh indicator while a refresh is genuinely in flight.
                return
            }
            guard canAdmitNativeRefresh(), let refreshAction = props.actions.refreshComments else {
                if sender.isRefreshing { sender.endRefreshing() }
                return
            }
            didTriggerLowThresholdRefreshForCurrentDrag = true
            startRefreshTask(for: sender, action: refreshAction)
        }
        @objc private func handleRefreshPan(_ gesture: UIPanGestureRecognizer) {
            guard let tableView else { return }
            handleRefreshPanStateChange(gesture.state, translation: gesture.translation(in: tableView))
        }
        private func rejectCurrentRefreshGesture() {
            lastRefreshGestureAdmitted = false
            didRejectRefreshGestureByDirection = true
        }
        private func applyLiveGestureGuards(verticalTranslation: CGFloat, horizontalTranslation: CGFloat) -> Bool {
            guard props.isActive,
                props.tabSwipeDriver?.isTransitionActive != true,
                !didBeginDragWithNestedSheetBlocked,
                (containerView?.sheetChrome.allowsInnerTopPullToRefresh ?? true)
            else {
                rejectCurrentRefreshGesture()
                return false
            }
            if verticalTranslation.isFinite, horizontalTranslation.isFinite,
                verticalTranslation >= 12,
                abs(horizontalTranslation) > verticalTranslation * CommentShortPullRefreshPolicy.maximumHorizontalRatio
            {
                rejectCurrentRefreshGesture()
                return false
            }
            return true
        }
        @discardableResult func handleRefreshPanStateChange(
            _ state: UIGestureRecognizer.State, translation: CGPoint
        ) -> Bool {
            switch state {
            case .began:
                resetRefreshPanTracking()
                didBeginDragWithNestedSheetBlocked = !(containerView?.sheetChrome.allowsInnerTopPullToRefresh ?? true)
                didBeginRefreshDragAtTop = tableView.map {
                    CommentShortPullRefreshPolicy.isAtTop(
                        contentOffsetY: $0.contentOffset.y,
                        adjustedTopInset: $0.adjustedContentInset.top)
                } ?? false
                let tabBlocked = props.tabSwipeDriver?.isTransitionActive == true
                if didBeginRefreshDragAtTop && !didBeginDragWithNestedSheetBlocked && !tabBlocked && props.isActive {
                    lastRefreshGestureAdmitted = true
                } else {
                    rejectCurrentRefreshGesture()
                }
                return false
            case .changed:
                guard let tableView else {
                    rejectCurrentRefreshGesture()
                    return false
                }
                return evaluateLowThresholdPull(
                    in: tableView, verticalTranslation: translation.y, horizontalTranslation: translation.x)
            case .ended:
                // Re-check final translation & active guards on .ended so extreme diagonal/tab/sheet
                // endings permanently reject late UIRefreshControl .valueChanged events.
                _ = applyLiveGestureGuards(verticalTranslation: translation.y, horizontalTranslation: translation.x)
                return false
            case .cancelled, .failed:
                // Cancelled/failed gestures are never admissible for late native .valueChanged events.
                rejectCurrentRefreshGesture()
                return false
            default:
                return false
            }
        }
        private func resetRefreshPanTracking() {
            didTriggerLowThresholdRefreshForCurrentDrag = false
            didBeginDragWithNestedSheetBlocked = false
            didBeginRefreshDragAtTop = false
            lastRefreshGestureAdmitted = false
            didRejectRefreshGestureByDirection = false
        }
        private func evaluateLowThresholdPull(
            in tableView: UITableView, verticalTranslation: CGFloat, horizontalTranslation: CGFloat
        ) -> Bool {
            guard applyLiveGestureGuards(
                verticalTranslation: verticalTranslation, horizontalTranslation: horizontalTranslation)
            else { return false }
            guard didBeginRefreshDragAtTop,
                lastRefreshGestureAdmitted,
                !didRejectRefreshGestureByDirection,
                !didTriggerLowThresholdRefreshForCurrentDrag,
                refreshTask == nil,
                !props.store.isRefreshingComments,
                let refreshAction = props.actions.refreshComments,
                let refreshControl = tableView.refreshControl
            else { return false }
            guard CommentShortPullRefreshPolicy.shouldTrigger(
                didBeginAtTop: didBeginRefreshDragAtTop,
                verticalTranslation: verticalTranslation,
                horizontalTranslation: horizontalTranslation,
                isAlreadyRefreshing: refreshControl.isRefreshing || refreshTask != nil
                    || props.store.isRefreshingComments)
            else { return false }
            didTriggerLowThresholdRefreshForCurrentDrag = true
            Haptics.light()
            refreshControl.beginRefreshing()
            startRefreshTask(for: refreshControl, action: refreshAction)
            return true
        }
        private func startRefreshTask(
            for sender: UIRefreshControl, action refreshAction: @escaping @MainActor () async -> Bool
        ) {
            let token = UUID()
            activeRefreshControlTaskToken = token
            refreshTask = Task { @MainActor [weak self, weak sender] in
                _ = await refreshAction()
                guard let self, self.activeRefreshControlTaskToken == token else { return }
                self.refreshTask = nil
                self.activeRefreshControlTaskToken = nil
                self.syncRefreshControlState(on: self.tableView)
                if let sender, !self.props.store.isRefreshingComments, sender.isRefreshing {
                    sender.endRefreshing()
                }
            }
        }
        private func trackLoadMoreStateTransition(_ state: LoadingState) {
            let previous = previousLoadMoreState
            previousLoadMoreState = state
            guard state != previous else { return }
            if state.isLoading { return }
            if case .failed = state, previous.isLoading {
                consecutiveLoadMoreFailures += 1
                if Self.logsHeightDebug {
                    NSLog("CILICILI-HEIGHT loadMore failed streak=%d", consecutiveLoadMoreFailures)
                }
            } else if state == .loaded, previous.isLoading {
                consecutiveLoadMoreFailures = 0
            }
            requestedLoadMoreToken = nil
        }
        private func scheduleSnapshotRefresh() {
            guard !refreshScheduled else { return }
            refreshScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.refreshScheduled = false
                self.refreshSnapshot()
            }
        }
        private func evictStructuralHeights(headerChanged: Bool, footerChanged: Bool) {
            let beforeCount = cachedRowHeights.count
            cachedRowHeights.removeValue(forKey: .loading)
            cachedRowHeights.removeValue(forKey: .empty)
            cachedRowHeights.removeValue(forKey: .reloadPrompt)
            cachedRowHeights.removeValue(forKey: .spacer)
            seededHeights.removeValue(forKey: .loading)
            seededHeights.removeValue(forKey: .empty)
            seededHeights.removeValue(forKey: .reloadPrompt)
            seededHeights.removeValue(forKey: .spacer)
            if let lastErrorItem {
                cachedRowHeights.removeValue(forKey: lastErrorItem)
                seededHeights.removeValue(forKey: lastErrorItem)
                self.lastErrorItem = nil
            }
            if headerChanged {
                cachedRowHeights.removeValue(forKey: .header)
                seededHeights.removeValue(forKey: .header)
            }
            if footerChanged {
                cachedRowHeights.removeValue(forKey: .footer)
                seededHeights.removeValue(forKey: .footer)
            }
            if Self.logsHeightDebug, cachedRowHeights.count != beforeCount {
                NSLog("CILICILI-HEIGHT evictedStructural %d -> %d", beforeCount, cachedRowHeights.count)
            }
        }
        private func refreshSnapshot(reloadData: Bool = false) {
            guard let dataSource else { return }
            var effectiveReloadData = reloadData
            if needsInitialSnapshotApply {
                guard let tableView, tableView.bounds.width > 10 else { return }
                needsInitialSnapshotApply = false
                lastCachedWidth = tableView.bounds.width
                effectiveReloadData = true
            }
            let reloadData = effectiveReloadData
            let store = props.store
            let sortChanged = lastSelectedSort != nil && lastSelectedSort != store.selectedSort
            let refreshGenerationChanged = lastHydrationRefreshGeneration != store.commentRefreshGeneration
            if (sortChanged || (refreshGenerationChanged && lastHydrationRefreshGeneration >= 0)),
                !expandedCommentIDs.isEmpty
            {
                expandedCommentIDs.removeAll()
            }
            let headerSignature = HeaderSignature(
                replyCountText: store.replyCountText, selectedSort: store.selectedSort,
                inputDisable: store.inputDisable, inputDisableText: store.inputDisableText)
            let footerSignature = FooterSignature(
                loadMoreState: store.loadMoreState, hasMoreComments: store.hasMoreComments,
                foldCard: store.foldCard, isLoadingFoldedComments: store.isLoadingFoldedComments)
            let headerChanged = lastHeaderSignature != nil && lastHeaderSignature != headerSignature
            let footerChanged = lastFooterSignature != nil && lastFooterSignature != footerSignature
            let hasCommentTarget = store.detail.map { VideoDetailCommentTarget(detail: $0) != nil } ?? true
            let shouldShowLoadingPlaceholder =
                store.state.isLoading || (store.state == .idle && !store.didCompleteInitialLoad && hasCommentTarget)
            let contentState = CommentsSectionContentState(
                store: store, shouldShowLoadingPlaceholder: shouldShowLoadingPlaceholder)

            // O(1) header/footer-only fast path when comment list is unchanged (e.g., loadMoreState transitions).
            if !reloadData, !sortChanged, contentState == .loaded,
                lastAppliedNonAppendRevision == store.commentsNonAppendRevision,
                appliedCommentCount > 0, store.commentItems.count == appliedCommentCount,
                headerChanged || footerChanged
            {
                var currentSnapshot = dataSource.snapshot()
                var reconfiguredTargets: [Item] = []
                if props.showsInlineHeader, headerChanged, currentSnapshot.indexOfItem(.header) != nil {
                    reconfiguredTargets.append(.header)
                }
                if footerChanged, currentSnapshot.indexOfItem(.footer) != nil {
                    reconfiguredTargets.append(.footer)
                }
                if !reconfiguredTargets.isEmpty {
                    evictStructuralHeights(headerChanged: headerChanged, footerChanged: footerChanged)
                    currentSnapshot.reconfigureItems(reconfiguredTargets)
                    dataSource.apply(currentSnapshot, animatingDifferences: false)
                    diffableApplyCountForTesting += 1
                    if let tableView, !tableView.isDragging, !tableView.isDecelerating {
                        UIView.performWithoutAnimation {
                            tableView.beginUpdates()
                            tableView.endUpdates()
                        }
                    }
                }
                lastHeaderSignature = headerSignature
                lastFooterSignature = footerSignature
                lastSelectedSort = store.selectedSort
                return
            }

            // O(Δ) incremental append fast path for `loadMore` pagination.
            if !reloadData, !sortChanged, contentState == .loaded,
                lastAppliedNonAppendRevision == store.commentsNonAppendRevision,
                appliedCommentCount > 0, store.commentItems.count > appliedCommentCount
            {
                var currentSnapshot = dataSource.snapshot()
                if currentSnapshot.indexOfItem(.footer) != nil {
                    var appendedItems: [Item] = []
                    appendedItems.reserveCapacity(store.commentItems.count - appliedCommentCount)
                    for displayItem in store.commentItems.dropFirst(appliedCommentCount) {
                        if itemsByID[displayItem.id] == nil {
                            itemsByID[displayItem.id] = displayItem
                            appendedItems.append(.comment(displayItem.id))
                        }
                    }
                    appliedCommentCount = store.commentItems.count
                    evictStructuralHeights(headerChanged: headerChanged, footerChanged: footerChanged)
                    lastEmptyStateMinimumHeight = emptyStateMinimumHeight
                    var reconfiguredTargets: [Item] = []
                    if props.showsInlineHeader, headerChanged, currentSnapshot.indexOfItem(.header) != nil {
                        reconfiguredTargets.append(.header)
                    }
                    if footerChanged {
                        reconfiguredTargets.append(.footer)
                    }
                    if !appendedItems.isEmpty {
                        currentSnapshot.insertItems(appendedItems, beforeItem: .footer)
                    }
                    if !reconfiguredTargets.isEmpty {
                        currentSnapshot.reconfigureItems(reconfiguredTargets)
                    }
                    if !appendedItems.isEmpty || !reconfiguredTargets.isEmpty {
                        dataSource.apply(currentSnapshot, animatingDifferences: false)
                        diffableApplyCountForTesting += 1
                        if !reconfiguredTargets.isEmpty, let tableView,
                            !tableView.isDragging, !tableView.isDecelerating
                        {
                            UIView.performWithoutAnimation {
                                tableView.beginUpdates()
                                tableView.endUpdates()
                            }
                        }
                    }
                    lastHeaderSignature = headerSignature
                    lastFooterSignature = footerSignature
                    lastSelectedSort = store.selectedSort
                    if !appendedItems.isEmpty, let tableView, tableView.bounds.width > 10,
                        !tableView.isDragging, !tableView.isDecelerating
                    {
                        seedMissingItems(
                            items: currentSnapshot.itemIdentifiers, width: tableView.bounds.width,
                            forceEvenIfInactive: props.tabSwipeDriver?.isTransitionActive == true)
                    }
                    return
                }
            }

            let newItemsByID = Self.makeItemsByID(store.commentItems)
            let previousItemsByID = itemsByID
            itemsByID = newItemsByID
            appliedCommentCount = store.commentItems.count
            lastAppliedNonAppendRevision = store.commentsNonAppendRevision
            let items = makeItems(store: store, itemsByID: newItemsByID)
            let contentOffsetY = Int(tableView?.contentOffset.y ?? 0)
            let contentHeight = Int(tableView?.contentSize.height ?? 0)
            let boundsHeight = Int(tableView?.bounds.height ?? 0)
            let insetTop = Int(tableView?.contentInset.top ?? 0)
            let boundsWidth = Int(tableView?.bounds.width ?? 0)
            let hasErrorItem = items.contains {
                if case .error = $0 { return true }
                return false
            }
            let isLayoutAnomaly =
                (boundsWidth > 0 && contentHeight == 0 && !items.isEmpty)
                || (contentOffsetY < -insetTop - 200)
            let refreshLogSignature = CommentsRefreshLogSignature(
                metricsID: props.diagnosticsMetricsID,
                sort: store.selectedSort.rawValue,
                itemCount: items.count,
                hasError: hasErrorItem,
                isAnomaly: isLayoutAnomaly)
            if refreshLogSignature != lastLoggedCommentsRefreshSignature {
                lastLoggedCommentsRefreshSignature = refreshLogSignature
                PlayerMetricsLog.record(
                    .manifestStage, metricsID: props.diagnosticsMetricsID,
                    message: "commentsRefresh sort=\(store.selectedSort.rawValue)" + " items=\(items.count)"
                        + " offset=\(contentOffsetY)"
                        + " size=\(contentHeight)"
                        + " bounds=\(boundsHeight)"
                        + " insetTop=\(insetTop)"
                        + " width=\(boundsWidth)"
                        + (isLayoutAnomaly ? " anomaly=1" : ""))
            }
            evictStructuralHeights(
                headerChanged: reloadData || sortChanged || headerChanged || !props.showsInlineHeader,
                footerChanged: reloadData || sortChanged || footerChanged)
            lastErrorItem = items.first {
                if case .error = $0 { return true }
                return false
            }
            lastEmptyStateMinimumHeight = emptyStateMinimumHeight
            let reconfiguredTargets: [Item]
            var previousTargetHeights: [Item: CGFloat] = [:]
            var needsHeightInvalidation = false
            if reloadData || sortChanged {
                reconfiguredTargets = []
            } else {
                let previousSnapshotIDs = Set(dataSource.snapshot().itemIdentifiers)
                var targets: [Item] = []
                if !previousItemsByID.isEmpty {
                    for item in items {
                        guard case .comment(let id) = item, previousSnapshotIDs.contains(item),
                            let previous = previousItemsByID[id], let current = newItemsByID[id],
                            previous != current
                        else { continue }
                        targets.append(item)
                        commentReconfigurationCountForTesting += 1
                    }
                }
                if props.showsInlineHeader, headerChanged, previousSnapshotIDs.contains(.header),
                    items.contains(.header)
                {
                    targets.append(.header)
                }
                if footerChanged, previousSnapshotIDs.contains(.footer), items.contains(.footer) {
                    targets.append(.footer)
                }
                for target in targets {
                    if let previousHeight = cachedRowHeights[target] ?? seededHeights[target] {
                        previousTargetHeights[target] = previousHeight
                    }
                    cachedRowHeights.removeValue(forKey: target)
                    seededHeights.removeValue(forKey: target)
                    if target == .header || target == .footer { needsHeightInvalidation = true }
                }
                reconfiguredTargets = targets
            }
            let canSeedNow = VideoDetailCommentHeightSeedingPolicy.shouldSeedOffscreen(
                isActive: props.isActive || props.tabSwipeDriver?.isTransitionActive == true,
                width: tableView?.bounds.width ?? 0)
            if !canSeedNow {
                needsRelayoutOnActivation = true
            }
            if let tableView, tableView.bounds.width > 10 {
                seedMissingItems(
                    items: items, width: tableView.bounds.width,
                    forceEvenIfInactive: props.tabSwipeDriver?.isTransitionActive == true)
                if canSeedNow {
                    let isActivelyScrolling = tableView.isDragging || tableView.isDecelerating
                    let visibleItemSet: Set<Item> = isActivelyScrolling
                        ? Set((tableView.indexPathsForVisibleRows ?? []).compactMap { dataSource.itemIdentifier(for: $0) })
                        : []
                    var deferredReconfiguredTargets: [Item] = []
                    for target in reconfiguredTargets {
                        if seededHeights[target] == nil {
                            switch target {
                            case .comment:
                                if isActivelyScrolling && !visibleItemSet.contains(target) {
                                    deferredReconfiguredTargets.append(target)
                                } else {
                                    measureSeedHeight(for: target, width: tableView.bounds.width)
                                }
                            case .header, .footer:
                                measureSeedHeight(for: target, width: tableView.bounds.width)
                            default: break
                            }
                        }
                        if case .comment = target {
                            if isActivelyScrolling && !visibleItemSet.contains(target) {
                                continue
                            }
                            let oldHeight = previousTargetHeights[target]
                            let newHeight = seededHeights[target]
                            if oldHeight == nil || newHeight == nil || abs((oldHeight ?? 0) - (newHeight ?? 0)) > 0.5 {
                                needsHeightInvalidation = true
                            }
                        }
                    }
                    if !deferredReconfiguredTargets.isEmpty {
                        let existing = Set(pendingDeferredSeedItems)
                        let toAppend = deferredReconfiguredTargets.filter { !existing.contains($0) }
                        if !toAppend.isEmpty {
                            pendingDeferredSeedItems.append(contentsOf: toAppend)
                            pendingDeferredSeedWidth = tableView.bounds.width
                        }
                    }
                }
            }
            var snapshot = NSDiffableDataSourceSnapshot<Int, Item>()
            snapshot.appendSections([SectionID.main])
            snapshot.appendItems(items)
            if sortChanged {
                pendingVirtualOffset = 0
            }
            if reloadData || sortChanged {
                dataSource.applySnapshotUsingReloadData(snapshot)
                diffableApplyCountForTesting += 1
            } else {
                if !reconfiguredTargets.isEmpty {
                    snapshot.reconfigureItems(reconfiguredTargets)
                }
                dataSource.apply(snapshot, animatingDifferences: false)
                diffableApplyCountForTesting += 1
                if needsHeightInvalidation, let tableView, !tableView.isDragging, !tableView.isDecelerating {
                    UIView.performWithoutAnimation {
                        tableView.beginUpdates()
                        tableView.endUpdates()
                    }
                }
            }
            lastHeaderSignature = headerSignature
            lastFooterSignature = footerSignature
            if sortChanged { scheduleLayoutAdjustment() }
            lastSelectedSort = store.selectedSort
            if refreshGenerationChanged || reloadData || sortChanged || !reconfiguredTargets.isEmpty {
                lastHydrationRefreshGeneration = store.commentRefreshGeneration
                if let tableView {
                    hydrateVisibleCommentReplyPreviews(in: tableView)
                }
            }
        }
        private func hydrateVisibleCommentReplyPreviews(in tableView: UITableView) {
            guard let dataSource else { return }
            let visibleIndexPaths = tableView.indexPathsForVisibleRows ?? []
            let threshold = props.cellEnvironment.commentInlineReplyExpandThreshold
            var pendingComments: [Comment] = []
            for indexPath in visibleIndexPaths {
                guard case .comment(let id) = dataSource.itemIdentifier(for: indexPath),
                    let displayItem = itemsByID[id],
                    CommentInlineReplyExpandPolicy.needsPreviewHydration(
                        embeddedReplyCount: displayItem.display.replyPreviews.count,
                        visibleReplyCount: displayItem.display.visibleReplyCount,
                        threshold: threshold)
                else { continue }
                pendingComments.append(displayItem.comment)
            }
            guard !pendingComments.isEmpty else { return }
            let hydrate = props.actions.hydrateReplyPreviews
            Task { @MainActor in
                for comment in pendingComments { hydrate?(comment) }
            }
        }
        private static func makeItemsByID(_ commentItems: [VideoDetailCommentDisplayItem]) -> [Int:
            VideoDetailCommentDisplayItem]
        {
            var result: [Int: VideoDetailCommentDisplayItem] = [:]
            result.reserveCapacity(commentItems.count)
            for item in commentItems where result[item.id] == nil { result[item.id] = item }
            return result
        }
        private func makeItems(store: VideoDetailCommentsRenderStore, itemsByID: [Int: VideoDetailCommentDisplayItem])
            -> [Item]
        {
            var items: [Item] = props.showsInlineHeader ? [.header] : []
            let hasCommentTarget = store.detail.map { VideoDetailCommentTarget(detail: $0) != nil } ?? true
            let shouldShowLoadingPlaceholder =
                store.state.isLoading || (store.state == .idle && !store.didCompleteInitialLoad && hasCommentTarget)
            let contentState = CommentsSectionContentState(
                store: store, shouldShowLoadingPlaceholder: shouldShowLoadingPlaceholder)
            switch contentState {
            case .loading: items.append(.loading)
            case .failed(let message): items.append(.error(message))
            case .empty: items.append(.empty)
            case .reloadPrompt: items.append(.reloadPrompt)
            case .spacer: items.append(.spacer)
            case .loaded:
                var seen = Set<Int>()
                seen.reserveCapacity(itemsByID.count)
                for item in store.commentItems where seen.insert(item.id).inserted { items.append(.comment(item.id)) }
                items.append(.footer)
            }
            return items
        }
        private var currentLayoutWidth: CGFloat {
            let boundsWidth = tableView?.bounds.width ?? 0
            return boundsWidth > 10 ? boundsWidth : lastCachedWidth
        }
        private func effectiveCommentInsets(
            forContainerWidth width: CGFloat
        ) -> (horizontalPadding: CGFloat, likeButtonTrailingPadding: CGFloat) {
            CommentReadingMeasurePolicy.resolvedInsets(
                containerWidth: width,
                baseHorizontalPadding: props.horizontalPadding,
                baseLikeButtonTrailingPadding: props.likeButtonTrailingPadding)
        }
        @ViewBuilder private func cellContent(for item: Item) -> some View {
            let props = props
            let insets = effectiveCommentInsets(forContainerWidth: currentLayoutWidth)
            switch item {
            case .header:
                CommentHeaderBar(
                    selectedSort: props.store.selectedSort,
                    replyCountText: props.store.replyCountText,
                    isInputDisabled: props.store.inputDisable,
                    disabledPlaceholder: props.store.inputDisableText,
                    onOpenCommentComposer: props.actions.openCommentComposer,
                    selectSort: props.actions.selectCommentSortAction
                ).padding(.horizontal, insets.horizontalPadding).padding(.top, Self.listTopPadding).padding(.bottom, 10)
            case .loading:
                CommentsSkeletonContent(
                    horizontalPadding: insets.horizontalPadding,
                    likeButtonTrailingPadding: insets.likeButtonTrailingPadding
                )
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("正在加载评论")
                    .accessibilityIdentifier("comments.loading")
            case .error(let message):
                CommentUnavailableStateView(kind: .failed(message: message, retry: props.actions.retryCommentsAction))
                    .padding(.horizontal, insets.horizontalPadding).frame(
                        minHeight: emptyStateMinimumHeight, alignment: .center)
            case .reloadPrompt:
                CommentUnavailableStateView(kind: .reloadPrompt(retry: props.actions.retryCommentsAction)).padding(
                    .horizontal, insets.horizontalPadding
                ).frame(minHeight: emptyStateMinimumHeight, alignment: .center)
            case .empty:
                CommentUnavailableStateView(
                    kind: .empty(openCommentComposer: props.store.inputDisable ? nil : props.actions.openCommentComposer)
                )
                    .padding(.horizontal, insets.horizontalPadding).frame(
                        minHeight: emptyStateMinimumHeight, alignment: .center
                    ).accessibilityIdentifier("comments.empty")
            case .spacer: Color.clear.frame(height: 1)
            case .comment: Color.clear.frame(height: 1)
            case .footer:
                CommentsTableFooterContent(
                    loadMoreState: props.store.loadMoreState, hasMoreComments: props.store.hasMoreComments,
                    foldCard: props.store.foldCard, isLoadingFoldedComments: props.store.isLoadingFoldedComments,
                    horizontalPadding: insets.horizontalPadding, loadMore: props.actions.loadMoreCommentsAction,
                    loadFoldedComments: props.actions.loadFoldedCommentsAction)
            }
        }
        private func expandCommentText(_ id: Int) {
            guard expandedCommentIDs.insert(id).inserted else { return }
            invalidateAndReloadCommentHeight(id)
        }
        private func invalidateAndReloadCommentHeight(_ id: Int) {
            let item = Item.comment(id)
            guard let dataSource, let tableView, dataSource.indexPath(for: item) != nil else { return }
            cachedRowHeights[item] = nil
            seededHeights[item] = nil
            if VideoDetailCommentHeightSeedingPolicy.shouldSeedOffscreen(
                isActive: props.isActive, width: tableView.bounds.width)
            {
                measureSeedHeight(for: item, width: tableView.bounds.width)
            }
            var snapshot = dataSource.snapshot()
            snapshot.reloadItems([item])
            dataSource.apply(snapshot, animatingDifferences: false)
            diffableApplyCountForTesting += 1
        }
        private func injectedCellEnvironment(_ content: some View) -> some View {
            content.applyingCommentsCellEnvironment(props.cellEnvironment, ownerMID: props.ownerMID)
        }
        private var emptyStateMinimumHeight: CGFloat {
            guard let tableView, tableView.bounds.height > 120 else { return 240 }
            return max(tableView.bounds.height - props.bottomInset - 120, 240)
        }
        private func updateAccessibility() {
            if props.tabSwipeDriver?.isTransitionActive == true { return }
            containerView?.slideView.isHidden = !props.isActive
            containerView?.slideView.isUserInteractionEnabled = props.isActive
            tableView?.isHidden = !props.isActive
            tableView?.isUserInteractionEnabled = props.isActive
            tableView?.accessibilityElementsHidden = !props.isActive
        }
        private func alignVirtualScrollOffsetForSwipe(_ offset: CGFloat) {
            isApplyingSwipeScrollOffset = true
            defer { isApplyingSwipeScrollOffset = false }
            relayoutForVisibilityIfNeeded(forceEvenIfInactive: true)
            setVirtualOffset(offset)
        }
        private func relayoutForVisibilityIfNeeded(forceEvenIfInactive: Bool) {
            guard let tableView, tableView.bounds.width > 10 else { return }
            let items = dataSource?.snapshot().itemIdentifiers ?? makeItems(store: props.store, itemsByID: itemsByID)
            guard !items.isEmpty else { return }
            let hadUnseededVisibleRows = (tableView.indexPathsForVisibleRows ?? []).contains { indexPath in
                guard let item = dataSource?.itemIdentifier(for: indexPath) else { return false }
                return seededHeights[item] == nil
            }
            seedMissingItems(items: items, width: tableView.bounds.width, forceEvenIfInactive: forceEvenIfInactive)
            let hasMismatchedVisibleCellHeight = (tableView.indexPathsForVisibleRows ?? []).contains { indexPath in
                guard let item = dataSource?.itemIdentifier(for: indexPath),
                    let targetHeight = cachedRowHeights[item] ?? seededHeights[item],
                    let cell = tableView.cellForRow(at: indexPath)
                else { return false }
                return abs(cell.frame.height - targetHeight) > 0.5
            }
            guard needsRelayoutOnActivation || hadUnseededVisibleRows || hasMismatchedVisibleCellHeight else { return }
            needsRelayoutOnActivation = false
            UIView.performWithoutAnimation {
                tableView.beginUpdates()
                tableView.endUpdates()
                tableView.layoutIfNeeded()
            }
        }
        private func scheduleLayoutAdjustment() {
            guard !layoutAdjustmentScheduled else { return }
            layoutAdjustmentScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.layoutAdjustmentScheduled = false
                self.applyLayoutAdjustments()
            }
        }
        private func applyLayoutAdjustments() {
            guard let tableView, tableView.bounds.height > 0 else { return }
            handleWidthChangeIfAny(in: tableView)
            handleEmptyStateHeightChangeIfAny(in: tableView)
            applyTopInsetIfNeeded()
            if let pendingScrollAdjustment {
                self.pendingScrollAdjustment = nil
                lastAdjustmentToken = pendingScrollAdjustment.token
                pendingVirtualOffset = pendingScrollAdjustment.offset
            }
            updateBottomInsetForMinimumContentHeight(in: tableView)
            if let pendingVirtualOffset { setVirtualOffset(pendingVirtualOffset) }
        }
        private func handleWidthChangeIfAny(in tableView: UITableView) {
            let width = tableView.bounds.width
            guard width > 10 else { return }
            let widthChanged = abs(width - lastCachedWidth) > 0.5
            guard needsInitialSnapshotApply || widthChanged else { return }
            if needsInitialSnapshotApply || lastCachedWidth <= 10 {
                widthResizeDebounceTask?.cancel()
                widthResizeDebounceTask = nil
                commitWidthChange(width: width, in: tableView)
                return
            }
            let now = CACurrentMediaTime()
            let isContinuousResize = (now - lastWidthChangeTimestamp) < 0.18 || widthResizeDebounceTask != nil
            lastWidthChangeTimestamp = now
            if isContinuousResize {
                widthResizeDebounceTask?.cancel()
                widthResizeDebounceTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    guard let self, !Task.isCancelled, self.isAttached, let currentTableView = self.tableView else {
                        return
                    }
                    self.widthResizeDebounceTask = nil
                    let settledWidth = currentTableView.bounds.width
                    guard settledWidth > 10, abs(settledWidth - self.lastCachedWidth) > 0.5 else { return }
                    self.commitWidthChange(width: settledWidth, in: currentTableView)
                }
                return
            }
            commitWidthChange(width: width, in: tableView)
        }
        private func commitWidthChange(width: CGFloat, in tableView: UITableView) {
            let widthChanged = abs(width - lastCachedWidth) > 0.5
            lastCachedWidth = width
            lastEmptyStateMinimumHeight = emptyStateMinimumHeight
            if Self.logsHeightDebug, widthChanged { NSLog("CILICILI-HEIGHT clearAll width=%.1f", width) }
            cachedRowHeights.removeAll()
            seededHeights.removeAll()
            if !props.isActive && props.tabSwipeDriver?.isTransitionActive != true {
                needsRelayoutOnActivation = true
            }
            if needsInitialSnapshotApply {
                needsInitialSnapshotApply = false
                refreshSnapshot(reloadData: true)
                return
            }
            let items = makeItems(store: props.store, itemsByID: itemsByID)
            seedMissingItems(
                items: items, width: width, forceEvenIfInactive: props.tabSwipeDriver?.isTransitionActive == true)
            if let dataSource {
                dataSource.applySnapshotUsingReloadData(dataSource.snapshot())
            } else {
                tableView.reloadData()
            }
        }
        private func handleEmptyStateHeightChangeIfAny(in tableView: UITableView) {
            let targetHeight = emptyStateMinimumHeight
            guard abs(targetHeight - lastEmptyStateMinimumHeight) > 0.5 else { return }
            lastEmptyStateMinimumHeight = targetHeight
            guard let dataSource, tableView.bounds.width > 10 else { return }
            let unavailableItems = dataSource.snapshot().itemIdentifiers.filter(\.isUnavailableState)
            guard !unavailableItems.isEmpty else { return }
            for item in unavailableItems {
                cachedRowHeights[item] = nil
                seededHeights[item] = nil
                measureSeedHeight(for: item, width: tableView.bounds.width)
            }
            var snapshot = dataSource.snapshot()
            snapshot.reloadItems(unavailableItems)
            dataSource.apply(snapshot, animatingDifferences: false)
        }
        private func updateBottomInsetForMinimumContentHeight(in tableView: UITableView) {
            let baseBottomInset = max(props.bottomInset, 0)
            let targetBottomInset: CGFloat
            if props.sheetDriver != nil {
                targetBottomInset = baseBottomInset
            } else {
                let minimumContentExtent = max(tableView.bounds.height - props.minimumPlayerHeight, 0)
                let extraBottomInset = max(0, minimumContentExtent - tableView.contentSize.height - baseBottomInset)
                targetBottomInset = baseBottomInset + extraBottomInset
            }
            guard abs(tableView.contentInset.bottom - targetBottomInset) > 0.5 else { return }
            var inset = tableView.contentInset
            inset.bottom = targetBottomInset
            if Self.logsHeightDebug {
                NSLog(
                    "CILICILI-HEIGHT inset.bottom %.1f -> %.1f size=%.1f bounds=%.1f", tableView.contentInset.bottom,
                    targetBottomInset, tableView.contentSize.height, tableView.bounds.height)
            }
            tableView.contentInset = inset
            tableView.verticalScrollIndicatorInsets.bottom = baseBottomInset
        }
        private func applyTopInsetIfNeeded() {
            guard props.sheetDriver == nil, let tableView else { return }
            let newTopInset = max(props.topInset, 0)
            guard abs(newTopInset - appliedTopInset) > 0.5 else { return }
            appliedTopInset = newTopInset
            tableView.contentInset.top = newTopInset
            setVirtualOffset(max(0, lastReportedVirtualOffset ?? 0))
        }
        private func scrollOffsetBounds(in scrollView: UIScrollView) -> (minY: CGFloat, maxY: CGFloat) {
            let minY = -scrollView.contentInset.top
            return (minY, max(minY, scrollView.contentSize.height + scrollView.contentInset.bottom - scrollView.bounds.height))
        }
        private func setVirtualOffset(_ offset: CGFloat) {
            guard let tableView else { return }
            guard tableView.bounds.height > 0 else {
                pendingVirtualOffset = offset
                return
            }
            let (minY, maxY) = scrollOffsetBounds(in: tableView)
            let targetY = offset - tableView.contentInset.top
            guard targetY <= maxY + 0.5 else {
                pendingVirtualOffset = offset
                return
            }
            pendingVirtualOffset = nil
            let clampedY = min(max(targetY, minY), maxY)
            lastReportedVirtualOffset = max(0, clampedY - minY)
            guard abs(tableView.contentOffset.y - clampedY) > 0.5 else { return }
            tableView.setContentOffset(CGPoint(x: tableView.contentOffset.x, y: clampedY), animated: false)
        }
        private func reportScrollOffset(in scrollView: UIScrollView) {
            let (minY, maxY) = scrollOffsetBounds(in: scrollView)
            let clampedY = min(max(scrollView.contentOffset.y, minY), maxY)
            let virtualOffset = max(0, clampedY - minY)
            if let lastReportedVirtualOffset, abs(lastReportedVirtualOffset - virtualOffset) <= 0.5 { return }
            lastReportedVirtualOffset = virtualOffset
            if scrollView.isDragging || scrollView.isDecelerating {
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) { props.onScrollOffsetChange?(props.tab, virtualOffset) }
            } else {
                props.onScrollOffsetChange?(props.tab, virtualOffset)
            }
        }
        private func reportPhase(_ phase: ScrollPhase) {
            guard phase != lastPhase || phase == .interacting else { return }
            lastPhase = phase
            props.onScrollPhaseChange?(props.tab, phase)
            let isSuppressed = FastScrollImageLoadSuppressionPolicy.suppressesNetworkLoads(phase: phase)
            let scope = suppressionScopeID
            Task { await RemoteImageLoadSuppressionGate.shared.setSuppressed(isSuppressed, for: scope) }
        }
        private func requestLoadMorePage() {
            let store = props.store
            guard !store.isRefreshingComments, !store.loadMoreState.isLoading else { return }
            let token = store.comments.count
            guard requestedLoadMoreToken != token else { return }
            requestedLoadMoreToken = token
            if Self.logsHeightDebug { NSLog("CILICILI-HEIGHT loadMoreRequest count=%d", token) }
            props.actions.loadMoreCommentsAction { [weak self] in
                if self?.requestedLoadMoreToken == token {
                    self?.requestedLoadMoreToken = nil
                }
            }
        }
        func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
            guard let item = dataSource?.itemIdentifier(for: indexPath) else { return UITableView.automaticDimension }
            if let cachedHeight = cachedRowHeights[item] { return cachedHeight }
            if let seededHeight = seededHeights[item] { return seededHeight }
            return UITableView.automaticDimension
        }
        func tableView(_ tableView: UITableView, estimatedHeightForRowAt indexPath: IndexPath) -> CGFloat {
            guard let item = dataSource?.itemIdentifier(for: indexPath) else { return Self.defaultEstimatedRowHeight }
            if let cached = cachedRowHeights[item] { return cached }
            if let seeded = seededHeights[item] { return seeded }
            switch item {
            case .comment(let id):
                guard let displayItem = itemsByID[id] else { return Self.defaultEstimatedRowHeight }
                return Self.estimatedCommentRowHeight(
                    for: displayItem,
                    isExpanded: expandedCommentIDs.contains(id),
                    tableWidth: tableView.bounds.width,
                    horizontalPadding: props.horizontalPadding,
                    collapseLineLimit: props.cellEnvironment.commentBodyCollapseLineLimit,
                    inlineReplyExpandThreshold: props.cellEnvironment.commentInlineReplyExpandThreshold)
            case .header: return 72
            case .footer: return 64
            case .loading: return 320
            case .empty, .error, .reloadPrompt: return emptyStateMinimumHeight
            case .spacer: return 1
            }
        }
        private static func estimatedCommentRowHeight(
            for displayItem: VideoDetailCommentDisplayItem,
            isExpanded: Bool,
            tableWidth: CGFloat,
            horizontalPadding: CGFloat,
            collapseLineLimit: Int,
            inlineReplyExpandThreshold: Int
        ) -> CGFloat {
            let effectiveWidth = tableWidth > 10 ? tableWidth : 390
            let contentWidth = CommentReadingMeasurePolicy.bodyContentWidth(
                containerWidth: effectiveWidth,
                baseHorizontalPadding: horizontalPadding,
                leadingOffset: CommentRowMetrics.contentLeadingOffset)
            let charsPerLine = max(Int(contentWidth / 15.0), 10)
            let message = displayItem.comment.content?.message ?? ""
            let rawLines = max(1, (message.utf16.count + charsPerLine - 1) / charsPerLine)
            let effectiveLines: Int
            if !isExpanded, collapseLineLimit > 0 {
                effectiveLines = min(rawLines, collapseLineLimit)
            } else {
                effectiveLines = min(rawLines, 16)
            }
            var height: CGFloat = 54 + CGFloat(effectiveLines) * 21
            let pictureCount = displayItem.display.pictures.count
            if pictureCount == 1 {
                height += 136
            } else if pictureCount > 1 {
                let cappedWidth = min(contentWidth, CompactDynamicImageMosaicMetrics.maxMultiImageWidth)
                if pictureCount <= 4 {
                    height += cappedWidth * 9 / 16 + 10
                } else {
                    let displayCount = min(pictureCount, 9)
                    let rows = CGFloat((displayCount + 2) / 3)
                    let side = max(0, (cappedWidth - DynamicImageGridMetrics.spacing * 2) / 3)
                    height += rows * side + max(0, rows - 1) * DynamicImageGridMetrics.spacing + 10
                }
            }
            if displayItem.display.visibleReplyCount > 0 {
                let previewCount = min(
                    displayItem.display.replyPreviews.count,
                    CommentInlineReplyExpandPolicy.normalizedThreshold(inlineReplyExpandThreshold))
                height += 34 + CGFloat(previewCount) * 26
            }
            return max(68, ceil(height))
        }
        func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
            guard let item = dataSource?.itemIdentifier(for: indexPath) else { return }
            let isActivelyScrolling = tableView.isDragging || tableView.isDecelerating
            if case .comment(let id) = item {
                if !isActivelyScrolling, let displayItem = itemsByID[id],
                    CommentInlineReplyExpandPolicy.needsPreviewHydration(
                        embeddedReplyCount: displayItem.display.replyPreviews.count,
                        visibleReplyCount: displayItem.display.visibleReplyCount,
                        threshold: props.cellEnvironment.commentInlineReplyExpandThreshold)
                {
                    props.actions.hydrateReplyPreviews?(displayItem.comment)
                }
            } else {
                PlayerMetricsLog.record(
                    .manifestStage, metricsID: props.diagnosticsMetricsID,
                    message: "commentsRow \(String(describing: item)) height=\(cell.frame.height)")
            }
            if case .footer = item { requestLoadMorePage() }
            guard case .comment = item, props.isActive else { return }
            let height = cell.frame.height
            guard height > 1 else { return }
            if let seed = seededHeights[item] {
                if abs(height - seed) > max(80, seed * 0.6) {
                    if Self.logsHeightDebug, case .comment(let id) = item {
                        NSLog("CILICILI-HEIGHT rejected id=%d frame=%.1f seed=%.1f", id, height, seed)
                    }
                    return
                }
                if let previousHeight = cachedRowHeights[item], Self.logsHeightDebug, case .comment(let id) = item,
                    abs(previousHeight - height) > 0.5
                {
                    NSLog("CILICILI-HEIGHT changed id=%d cached=%.1f now=%.1f", id, previousHeight, height)
                }
                cachedRowHeights[item] = height
            } else if !isActivelyScrolling, height >= 44 {
                cachedRowHeights[item] = ceil(height)
            }
        }
        private func makeCommentRowContentKey(
            displayItem: VideoDetailCommentDisplayItem, id: Int
        ) -> VideoDetailCommentRowContentKey {
            let insets = effectiveCommentInsets(forContainerWidth: currentLayoutWidth)
            return VideoDetailCommentRowContentKey(
                storeObjectID: ObjectIdentifier(props.store),
                displayItem: displayItem,
                horizontalPadding: insets.horizontalPadding,
                likeButtonTrailingPadding: insets.likeButtonTrailingPadding,
                ownerMID: props.ownerMID,
                isExpanded: expandedCommentIDs.contains(id),
                commentBodyCollapseLineLimit: props.cellEnvironment.commentBodyCollapseLineLimit,
                commentInlineReplyExpandThreshold: props.cellEnvironment.commentInlineReplyExpandThreshold,
                commentTimestampDuration: props.cellEnvironment.commentTimestampJumpContext?.videoDurationSeconds,
                commentLikeTarget: props.cellEnvironment.commentLikeTarget,
                longPressCommentActionsEnabled: props.cellEnvironment.longPressCommentActionsEnabled,
                interactionAccountScope: props.cellEnvironment.interactionAccountScope,
                appTintColor: props.cellEnvironment.appTintColor,
                canReplyToComment: props.actions.replyToComment != nil,
                dynamicTypeSize: props.cellEnvironment.dynamicTypeSize)
        }
        private func makeCommentRowHostView(
            displayItem: VideoDetailCommentDisplayItem, id: Int, fixedWidth: CGFloat?, isOffscreenMeasurement: Bool
        ) -> VideoDetailCommentRowHostView {
            let actions = props.actions
            let insets = effectiveCommentInsets(forContainerWidth: fixedWidth ?? currentLayoutWidth)
            return VideoDetailCommentRowHostView(
                displayItem: displayItem, horizontalPadding: insets.horizontalPadding,
                likeButtonTrailingPadding: insets.likeButtonTrailingPadding,
                ownerMID: props.ownerMID, cellEnvironment: props.cellEnvironment,
                showReplies: { actions.showReplies(displayItem.comment) },
                showReplyInThread: { targetReply in actions.showReply(displayItem.comment, targetReply: targetReply) },
                replyToComment: actions.replyToComment,
                onExpandText: expandedCommentIDs.contains(id) ? nil : { [weak self] in self?.expandCommentText(id) },
                fixedWidth: fixedWidth, isOffscreenMeasurement: isOffscreenMeasurement)
        }
        private func measureSeedHeight(for item: Item, width: CGFloat) {
            guard width > 10 else { return }
            let preferredCategory = tableView?.traitCollection.preferredContentSizeCategory
                ?? props.cellEnvironment.dynamicTypeSize.uiContentSizeCategory
            if case .comment(let id) = item, let displayItem = itemsByID[id] {
                let hostView = makeCommentRowHostView(
                    displayItem: displayItem, id: id, fixedWidth: width, isOffscreenMeasurement: true)
                let controller: UIHostingController<VideoDetailCommentRowHostView>
                if let existing = sizingCommentHostController {
                    existing.rootView = hostView
                    controller = existing
                } else {
                    let created = makeClearHostingController(rootView: hostView)
                    sizingCommentHostController = created
                    controller = created
                }
                if !controller.traitOverrides.contains(UITraitPreferredContentSizeCategory.self)
                    || controller.traitOverrides.preferredContentSizeCategory != preferredCategory
                {
                    controller.traitOverrides.preferredContentSizeCategory = preferredCategory
                }
                let fittingSize = controller.sizeThatFits(in: CGSize(width: width, height: 0))
                seededHeights[item] = max(fittingSize.height.rounded(.up), 1)
                return
            }
            if !sizingHostController.traitOverrides.contains(UITraitPreferredContentSizeCategory.self)
                || sizingHostController.traitOverrides.preferredContentSizeCategory != preferredCategory
            {
                sizingHostController.traitOverrides.preferredContentSizeCategory = preferredCategory
            }
            sizingHostController.rootView = AnyView(
                injectedCellEnvironment(cellContent(for: item)).environment(\.isOffscreenCommentHeightMeasurement, true)
                    .frame(width: width, alignment: .topLeading))
            let fittingSize = sizingHostController.sizeThatFits(in: CGSize(width: width, height: 0))
            seededHeights[item] = max(fittingSize.height.rounded(.up), 1)
        }
        private func seedMissingItems(items: [Item], width: CGFloat, forceEvenIfInactive: Bool = false) {
            deferredSeedTask?.cancel()
            deferredSeedTask = nil
            pendingDeferredSeedItems = []
            pendingDeferredSeedWidth = 0
            guard VideoDetailCommentHeightSeedingPolicy.shouldSeedOffscreen(
                isActive: props.isActive || forceEvenIfInactive, width: width)
            else { return }
            let visibleRows = tableView?.indexPathsForVisibleRows?.map(\.row) ?? []
            let visibleRange: ClosedRange<Int>? = {
                guard let minRow = visibleRows.min(), let maxRow = visibleRows.max() else { return nil }
                return minRow...maxRow
            }()
            let partition = VideoDetailCommentHeightSeedPlanner.partition(
                items: items, alreadySeeded: Set(seededHeights.keys), visibleIndices: visibleRange,
                immediateBudget: VideoDetailCommentHeightSeedingPolicy.immediateSeedBudget,
                viewportBuffer: 4)
            // Audit (Wave 3): partition.immediate mixes visible anchor rows (inside visibleRange) with
            // invisible off-screen buffer rows (or pre-layout rows when visibleRange is nil). Visible
            // rows always measure synchronously to preserve exact heights and scroll-anchor stability;
            // invisible off-screen rows are strictly capped at immediateInvisibleSeedFrameBudgetSeconds
            // (4.0ms) per pass (or 0ms during active drag/deceleration) and any remainder defers to
            // scheduleDeferredSeedingIfIdle().
            let isActivelyScrolling = tableView?.isDragging == true || tableView?.isDecelerating == true
            VideoDetailCommentHeightSeedingPolicy.seedImmediateItemsBounded(
                immediate: partition.immediate,
                items: items,
                visibleIndices: visibleRange,
                offscreenBudgetSeconds: isActivelyScrolling
                    ? 0 : VideoDetailCommentHeightSeedingPolicy.immediateInvisibleSeedFrameBudgetSeconds
            ) { item in
                measureSeedHeight(for: item, width: width)
            }
            guard props.isActive else { return }
            let deferredWindow = VideoDetailCommentHeightSeedingPolicy.selectDeferredWindow(
                items: items, alreadySeeded: Set(seededHeights.keys), visibleIndices: visibleRange)
            guard !deferredWindow.isEmpty else { return }
            pendingDeferredSeedItems = deferredWindow
            pendingDeferredSeedWidth = width
            scheduleDeferredSeedingIfIdle()
        }
        private func scheduleDeferredSeedingIfIdle() {
            guard props.isActive, deferredSeedTask == nil, !pendingDeferredSeedItems.isEmpty, let tableView,
                !tableView.isDragging, !tableView.isDecelerating
            else { return }
            let targetWidth = pendingDeferredSeedWidth
            let targetHorizontalPadding = props.horizontalPadding
            let targetLikeButtonTrailingPadding = props.likeButtonTrailingPadding
            deferredSeedTask = Task { @MainActor [weak self] in
                defer { self?.deferredSeedTask = nil }
                while let self, !Task.isCancelled, self.isAttached, self.props.isActive,
                    !self.pendingDeferredSeedItems.isEmpty,
                    abs(self.lastCachedWidth - targetWidth) <= 0.5,
                    abs(self.props.horizontalPadding - targetHorizontalPadding) <= 0.5,
                    abs(self.props.likeButtonTrailingPadding - targetLikeButtonTrailingPadding) <= 0.5,
                    let tableView = self.tableView,
                    !tableView.isDragging, !tableView.isDecelerating
                {
                    try? await Task.sleep(nanoseconds: VideoDetailCommentHeightSeedingPolicy.deferredChunkSleepNanoseconds)
                    guard !Task.isCancelled, self.isAttached, self.props.isActive,
                        abs(self.lastCachedWidth - targetWidth) <= 0.5,
                        abs(self.props.horizontalPadding - targetHorizontalPadding) <= 0.5,
                        abs(self.props.likeButtonTrailingPadding - targetLikeButtonTrailingPadding) <= 0.5,
                        !tableView.isDragging, !tableView.isDecelerating
                    else { return }
                    let frameBudgetStart = CACurrentMediaTime()
                    var measuredInChunk = 0
                    while measuredInChunk < VideoDetailCommentHeightSeedingPolicy.deferredChunkSize,
                        !self.pendingDeferredSeedItems.isEmpty
                    {
                        let item = self.pendingDeferredSeedItems.removeFirst()
                        if self.seededHeights[item] == nil { self.measureSeedHeight(for: item, width: targetWidth) }
                        measuredInChunk += 1
                        if CACurrentMediaTime() - frameBudgetStart
                            >= VideoDetailCommentHeightSeedingPolicy.deferredChunkFrameBudgetSeconds
                        {
                            break
                        }
                    }
                }
            }
        }
        private func reseedAroundCurrentViewportIfIdle() {
            guard let tableView,
                VideoDetailCommentHeightSeedingPolicy.shouldSeedOffscreen(
                    isActive: props.isActive, width: tableView.bounds.width),
                !tableView.isDragging, !tableView.isDecelerating,
                let items = dataSource?.snapshot().itemIdentifiers, !items.isEmpty
            else { return }
            seedMissingItems(items: items, width: tableView.bounds.width)
        }
        func tableView(_ tableView: UITableView, prefetchRowsAt indexPaths: [IndexPath]) {
            guard props.isActive, !FastScrollImageLoadSuppressionPolicy.suppressesNetworkLoads(phase: lastPhase),
                let dataSource
            else { return }
            var commentIDs: [Int] = []
            var comments: [Comment] = []
            commentIDs.reserveCapacity(min(indexPaths.count, VideoDetailCommentTablePrefetchPolicy.maxRowsPerBatch))
            comments.reserveCapacity(min(indexPaths.count, VideoDetailCommentTablePrefetchPolicy.maxRowsPerBatch))
            for indexPath in indexPaths {
                guard comments.count < VideoDetailCommentTablePrefetchPolicy.maxRowsPerBatch else { break }
                guard let item = dataSource.itemIdentifier(for: indexPath), case .comment(let id) = item,
                    let displayItem = itemsByID[id]
                else { continue }
                commentIDs.append(id)
                comments.append(displayItem.comment)
            }
            guard !commentIDs.isEmpty, commentIDs != lastPrefetchBatchIDs else { return }
            let batch = VideoDetailCommentTablePrefetchPolicy.extractMedia(from: comments)
            guard !batch.isEmpty else { return }
            lastPrefetchBatchIDs = commentIDs
            prefetchTask?.cancel()
            prefetchTask = Task(priority: .utility) {
                async let avatarsTask: Void = {
                    guard !batch.avatarSources.isEmpty else { return }
                    await RemoteImageCache.shared.prefetch(
                        batch.avatarSources, targetPixelSize: batch.avatarTargetPixelSize, maximumConcurrentLoads: 3)
                }()
                async let emotesTask: Void = {
                    guard !batch.emoteURLs.isEmpty else { return }
                    await BiliEmoteImageStore.shared.prefetch(batch.emoteURLs, maximumConcurrentLoads: 3)
                }()
                async let picturesTask: Void = {
                    guard !batch.pictureSources.isEmpty else { return }
                    await RemoteImageCache.shared.prefetch(
                        batch.pictureSources, targetPixelSize: batch.pictureTargetPixelSize, maximumConcurrentLoads: 2)
                }()
                _ = await (avatarsTask, emotesTask, picturesTask)
            }
        }
        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard !isApplyingSwipeScrollOffset else { return }
            if containerView?.sheetChrome.coordinateInnerDidScroll(scrollView) == true { return }
            reportScrollOffset(in: scrollView)
        }
        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            containerView?.sheetChrome.handleInnerWillBeginDragging(scrollView)
            reportPhase(.interacting)
        }
        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate {
                containerView?.sheetChrome.handleInnerDidEndScroll()
                reseedAroundCurrentViewportIfIdle()
            }
            reportPhase(decelerate ? .decelerating : .idle)
        }
        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            containerView?.sheetChrome.handleInnerDidEndScroll()
            reseedAroundCurrentViewportIfIdle()
            reportPhase(.idle)
        }
        func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) { reportPhase(.idle) }
        private static func commentMatchesOwnerMID(_ displayItem: VideoDetailCommentDisplayItem, ownerMID: Int?)
            -> Bool
        {
            guard let ownerMID, ownerMID > 0 else { return false }
            if displayItem.display.authorOwner?.mid == ownerMID
                || displayItem.comment.member?.videoOwner?.mid == ownerMID
            {
                return true
            }
            return displayItem.display.replyPreviews.contains { $0.member?.videoOwner?.mid == ownerMID }
        }
        static func timestampDurationAffectedCommentItems(
            oldDuration: Int?, newDuration: Int?, itemsByID: [Int: VideoDetailCommentDisplayItem]
        ) -> [Item] {
            guard oldDuration != newDuration, !itemsByID.isEmpty else { return [] }
            var affected: [Item] = []
            for (id, item) in itemsByID {
                var messages: [String] = []
                if let text = item.comment.content?.message, !text.isEmpty { messages.append(text) }
                if let replies = item.comment.replies {
                    for reply in replies {
                        if let text = reply.content?.message, !text.isEmpty { messages.append(text) }
                    }
                }
                if VideoDetailCommentTimestampDurationPolicy.changeAffectsMessages(
                    oldDuration: oldDuration, newDuration: newDuration, messages: messages)
                {
                    affected.append(.comment(id))
                }
            }
            return affected
        }
    }
}

nonisolated enum VideoDetailCommentTimestampDurationPolicy {
    static func changeAffectsMessages(oldDuration: Int?, newDuration: Int?, messages: [String]) -> Bool {
        guard oldDuration != newDuration, !messages.isEmpty else { return false }
        guard let oldDuration, let newDuration, oldDuration > 0, newDuration > 0 else {
            let reference = max(oldDuration ?? 0, newDuration ?? 0)
            guard reference > 0 else { return false }
            return messages.contains {
                !BiliCommentTimestampExtractor.matches(in: $0, maxDurationSeconds: reference).isEmpty
            }
        }
        let low = min(oldDuration, newDuration)
        let high = max(oldDuration, newDuration)
        return messages.contains { text in
            BiliCommentTimestampExtractor.matches(in: text, maxDurationSeconds: high).contains {
                $0.seconds > low && $0.seconds <= high
            }
        }
    }
}

nonisolated enum CommentListFooterDisplayState: Equatable, Sendable {
    case loadingMore
    case failedMore(String)
    case loadMore
    case loadingFolded
    case expandFolded(String)
    case noMore
    static func resolve(
        loadMoreState: LoadingState, hasMoreComments: Bool, foldCard: CommentFoldCard?, isLoadingFoldedComments: Bool
    ) -> Self {
        if loadMoreState.isLoading { return .loadingMore }
        if case .failed(let message) = loadMoreState { return .failedMore(message) }
        if hasMoreComments { return .loadMore }
        if let foldCard {
            return isLoadingFoldedComments ? .loadingFolded : .expandFolded(foldCard.bottomText)
        }
        return .noMore
    }
}

private struct CommentsTableFooterContent: View {
    let loadMoreState: LoadingState
    let hasMoreComments: Bool
    let foldCard: CommentFoldCard?
    let isLoadingFoldedComments: Bool
    let horizontalPadding: CGFloat
    let loadMore: () -> Void
    let loadFoldedComments: () -> Void
    var body: some View {
        let displayState = CommentListFooterDisplayState.resolve(
            loadMoreState: loadMoreState, hasMoreComments: hasMoreComments, foldCard: foldCard,
            isLoadingFoldedComments: isLoadingFoldedComments)
        VStack(spacing: 4) {
            switch displayState {
            case .loadingMore:
                InlineLoadingStateView(title: "正在加载评论")
            case .failedMore(let message):
                Button(action: loadMore) {
                    Label("评论加载失败，轻点重试", systemImage: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(message)
            case .loadMore:
                Text("继续下滑加载更多评论").font(.caption).foregroundStyle(CommentPalette.tertiaryMeta).frame(
                    maxWidth: .infinity, minHeight: 44
                ).padding(.vertical, 12).contentShape(Rectangle()).onTapGesture(perform: loadMore)
                    .accessibilityIdentifier("comments.loadMore")
            case .loadingFolded:
                InlineLoadingStateView(title: "正在展开折叠评论").padding(.vertical, 10)
            case .expandFolded(let title):
                Button(action: loadFoldedComments) {
                    Label(title, systemImage: "chevron.down").font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(CommentPalette.replyAction)
                    .accessibilityIdentifier("comments.expandFolded")
            case .noMore:
                Text("没有更多评论了").font(.caption).foregroundStyle(CommentPalette.tertiaryMeta).frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            }
        }.padding(.horizontal, horizontalPadding).padding(.top, 8)
    }
}

nonisolated enum VideoDetailCommentHeightSeedPlanner {
    static let defaultImmediateBudget = 24
    static let defaultViewportBuffer = 12
    static func partition<T: Hashable>(
        items: [T], alreadySeeded: Set<T>, visibleIndices: ClosedRange<Int>?,
        immediateBudget: Int = defaultImmediateBudget, viewportBuffer: Int = defaultViewportBuffer
    ) -> (immediate: [T], deferred: [T]) {
        let missingWithIndex: [(offset: Int, item: T)] = items.enumerated().compactMap { index, item in
            alreadySeeded.contains(item) ? nil : (index, item)
        }
        guard !missingWithIndex.isEmpty else { return ([], []) }
        let targetRange: ClosedRange<Int> = {
            if let visibleIndices, !items.isEmpty {
                let lower = max(visibleIndices.lowerBound - viewportBuffer, 0)
                let upper = min(visibleIndices.upperBound + viewportBuffer, items.count - 1)
                return lower <= upper ? lower...upper : 0...0
            }
            let upper = min(max(immediateBudget - 1, 0), max(items.count - 1, 0))
            return 0...upper
        }()
        var immediate: [T] = []
        var deferred: [T] = []
        immediate.reserveCapacity(min(missingWithIndex.count, immediateBudget))
        for entry in missingWithIndex {
            if targetRange.contains(entry.offset), immediate.count < immediateBudget {
                immediate.append(entry.item)
            } else {
                deferred.append(entry.item)
            }
        }
        return (immediate, deferred)
    }
}

nonisolated enum VideoDetailCommentHeightSeedingPolicy {
    static let immediateSeedBudget = 5
    static let immediateInvisibleSeedFrameBudgetSeconds: CFTimeInterval = 0.004
    static let maxDeferredSeedCount = 24
    static let deferredChunkSize = 4
    static let deferredChunkSleepNanoseconds: UInt64 = 16_000_000
    static let deferredChunkFrameBudgetSeconds: CFTimeInterval = 0.003

    struct ImmediateSeedSplit<T: Hashable>: Equatable {
        let visible: [T]
        let offscreen: [T]
    }

    static func splitImmediateByVisibility<T: Hashable>(
        immediate: [T],
        items: [T],
        visibleIndices: ClosedRange<Int>?
    ) -> ImmediateSeedSplit<T> {
        guard let visibleIndices, !immediate.isEmpty, !items.isEmpty else {
            return ImmediateSeedSplit(visible: [], offscreen: immediate)
        }
        var visibleSet = Set<T>()
        let lower = max(visibleIndices.lowerBound, 0)
        let upper = min(visibleIndices.upperBound, items.count - 1)
        if lower <= upper {
            visibleSet.reserveCapacity(upper - lower + 1)
            for index in lower...upper {
                visibleSet.insert(items[index])
            }
        }
        var visible: [T] = []
        var offscreen: [T] = []
        visible.reserveCapacity(min(immediate.count, visibleSet.count))
        offscreen.reserveCapacity(immediate.count)
        for item in immediate {
            if visibleSet.contains(item) {
                visible.append(item)
            } else {
                offscreen.append(item)
            }
        }
        return ImmediateSeedSplit(visible: visible, offscreen: offscreen)
    }

    @discardableResult
    static func seedImmediateItemsBounded<T: Hashable>(
        immediate: [T],
        items: [T],
        visibleIndices: ClosedRange<Int>?,
        offscreenBudgetSeconds: CFTimeInterval = immediateInvisibleSeedFrameBudgetSeconds,
        now: () -> CFTimeInterval = { CACurrentMediaTime() },
        measure: (T) -> Void
    ) -> (measuredVisible: [T], measuredOffscreen: [T], deferredOffscreen: [T]) {
        let split = splitImmediateByVisibility(
            immediate: immediate, items: items, visibleIndices: visibleIndices)
        let start = now()
        for item in split.visible {
            measure(item)
        }
        let budget = max(0, offscreenBudgetSeconds)
        var measuredOffscreen: [T] = []
        var deferredOffscreen: [T] = []
        var exhausted = false
        for item in split.offscreen {
            if exhausted || (now() - start) >= budget {
                exhausted = true
                deferredOffscreen.append(item)
                continue
            }
            measure(item)
            measuredOffscreen.append(item)
            if (now() - start) >= budget {
                exhausted = true
            }
        }
        return (split.visible, measuredOffscreen, deferredOffscreen)
    }

    static func shouldSeedOffscreen(isActive: Bool, width: CGFloat) -> Bool {
        isActive && width > 10
    }
    static func selectDeferredWindow<T: Hashable>(
        items: [T], alreadySeeded: Set<T>, visibleIndices: ClosedRange<Int>?,
        maxCount: Int = maxDeferredSeedCount
    ) -> [T] {
        guard !items.isEmpty, maxCount > 0 else { return [] }
        var result: [T] = []
        result.reserveCapacity(min(items.count, maxCount))
        let forwardStart: Int
        if let visibleIndices {
            forwardStart = min(max(visibleIndices.upperBound + 1, 0), items.count)
        } else {
            forwardStart = 0
        }
        if forwardStart < items.count {
            for index in forwardStart..<items.count {
                let item = items[index]
                if !alreadySeeded.contains(item) {
                    result.append(item)
                    if result.count >= maxCount { return result }
                }
            }
        }
        if let visibleIndices {
            let backwardStart = min(visibleIndices.lowerBound - 1, items.count - 1)
            if backwardStart >= 0 {
                for index in stride(from: backwardStart, through: 0, by: -1) {
                    let item = items[index]
                    if !alreadySeeded.contains(item) {
                        result.append(item)
                        if result.count >= maxCount { return result }
                    }
                }
            }
        }
        return result
    }
}

nonisolated enum VideoDetailCommentTablePrefetchPolicy {
    static let maxRowsPerBatch = 8
    static let maxAvatarsPerBatch = 10
    static let maxEmotesPerBatch = 12
    static let maxPicturesPerBatch = 4
    struct MediaBatch: Equatable, Sendable {
        let avatarSources: [RemoteImageSource]
        let emoteURLs: [URL]
        let pictureSources: [RemoteImageSource]
        let avatarTargetPixelSize: Int
        let pictureTargetPixelSize: Int
        var isEmpty: Bool { avatarSources.isEmpty && emoteURLs.isEmpty && pictureSources.isEmpty }
    }
    static func extractMedia(
        from comments: [Comment],
        usesCompactImages: Bool = PlaybackEnvironment.current.shouldPreferConservativePlayback
    ) -> MediaBatch {
        let avatarPixelSize = CommentMediaThumbnailSizing.avatarPixelSize
        let picturePixelSize = CommentMediaThumbnailSizing.pictureTargetPixelSize(usesCompactImages: usesCompactImages)
        guard !comments.isEmpty else {
            return MediaBatch(
                avatarSources: [], emoteURLs: [], pictureSources: [],
                avatarTargetPixelSize: avatarPixelSize, pictureTargetPixelSize: picturePixelSize)
        }
        var seenAvatars = Set<String>()
        var avatarSources: [RemoteImageSource] = []
        var seenEmotes = Set<String>()
        var emoteURLs: [URL] = []
        var seenPictures = Set<String>()
        var pictureSources: [RemoteImageSource] = []
        func collect(from comment: Comment) {
            if avatarSources.count < maxAvatarsPerBatch,
                let rawAvatar = comment.member?.avatar?.normalizedBiliURL(),
                seenAvatars.insert(rawAvatar).inserted,
                let source = CommentMediaThumbnailSizing.avatarSource(from: rawAvatar)
            {
                avatarSources.append(source)
            }
            if emoteURLs.count < maxEmotesPerBatch, let emotes = comment.content?.emotes {
                for key in emotes.keys.sorted() {
                    guard emoteURLs.count < maxEmotesPerBatch,
                        let rawURL = emotes[key]?.displayURL,
                        seenEmotes.insert(rawURL).inserted,
                        let url = URL(string: rawURL)
                    else { continue }
                    emoteURLs.append(url)
                }
            }
            if pictureSources.count < maxPicturesPerBatch, let pictures = comment.content?.pictures {
                for picture in pictures {
                    guard pictureSources.count < maxPicturesPerBatch else { break }
                    let rawPic = picture.preferredDisplayURL ?? picture.url.normalizedBiliURL()
                    guard seenPictures.insert(rawPic).inserted,
                        let source = CommentMediaThumbnailSizing.pictureSource(
                            from: rawPic, usesCompactImages: usesCompactImages)
                    else { continue }
                    pictureSources.append(source)
                }
            }
        }
        for comment in comments.prefix(maxRowsPerBatch) {
            collect(from: comment)
            for preview in (comment.replies ?? []).prefix(2) { collect(from: preview) }
        }
        return MediaBatch(
            avatarSources: avatarSources, emoteURLs: emoteURLs, pictureSources: pictureSources,
            avatarTargetPixelSize: avatarPixelSize, pictureTargetPixelSize: picturePixelSize)
    }
}
