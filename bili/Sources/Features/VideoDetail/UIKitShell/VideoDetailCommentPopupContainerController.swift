import Combine
import SwiftUI
import UIKit

nonisolated enum CommentEmbeddedHeaderMetrics {
    static let grabberAreaHeight: CGFloat = 16
    static let barRowHeight: CGFloat = 46
    static let totalHeaderHeight: CGFloat = grabberAreaHeight + barRowHeight
}

@MainActor final class CommentEmbeddedNavigationState: ObservableObject {
    @Published var isShowingDialog = false
    @Published var interactiveDialogPopOffset: CGFloat = 0
    var onPopDialog: (() -> Void)?
    var onDismissPopup: (() -> Void)?
}

nonisolated struct VideoDetailCommentPopupGeometrySnapshot: Equatable, Sendable {
    var containerSize: CGSize
    var adaptiveMode: VideoDetailAdaptiveMode
    var usesFullscreenLayout: Bool
    var playerFrame: CGRect
    var contentFrame: CGRect
    var topSafeAreaInset: CGFloat
    var bottomSafeAreaInset: CGFloat
    var videoAspectRatio: CGFloat
    var collapsedBarHeight: CGFloat = VideoDetailCommentPopupGeometryPolicy.defaultPausedCollapsedBarHeight
    var liveCommentsTopY: CGFloat?

    static let empty = VideoDetailCommentPopupGeometrySnapshot(
        containerSize: .zero,
        adaptiveMode: .compactStacked,
        usesFullscreenLayout: false,
        playerFrame: .zero,
        contentFrame: .zero,
        topSafeAreaInset: 0,
        bottomSafeAreaInset: 0,
        videoAspectRatio: 16.0 / 9.0,
        collapsedBarHeight: VideoDetailCommentPopupGeometryPolicy.defaultPausedCollapsedBarHeight,
        liveCommentsTopY: nil
    )
}

nonisolated struct VideoDetailCommentPopupResolvedGeometry: Equatable, Sendable {
    let clipFrame: CGRect
    let popupCardFrame: CGRect
    let topCornerRadius: CGFloat
    let bottomSafeAreaInset: CGFloat
    let allowsHorizontalSwipeDismissAtRoot: Bool
    let isHidden: Bool

    static let hidden = VideoDetailCommentPopupResolvedGeometry(
        clipFrame: .zero,
        popupCardFrame: .zero,
        topCornerRadius: VideoDetailCommentPopupGeometryPolicy.compactTopCornerRadius,
        bottomSafeAreaInset: 0,
        allowsHorizontalSwipeDismissAtRoot: false,
        isHidden: true
    )
}

nonisolated enum VideoDetailCommentPopupGeometryPolicy {
    static let defaultPausedCollapsedBarHeight: CGFloat = 54
    static let minimumPopupHeight: CGFloat = 180
    static let compactTopCornerRadius: CGFloat = 24
    static let splitTopCornerRadius: CGFloat = 22
    static let shadowBleedTop: CGFloat = 24

    static func resolve(_ snapshot: VideoDetailCommentPopupGeometrySnapshot) -> VideoDetailCommentPopupResolvedGeometry {
        guard !snapshot.usesFullscreenLayout,
            snapshot.containerSize.width > 1,
            snapshot.containerSize.height > 1
        else {
            return .hidden
        }

        let topSafeArea = max(snapshot.topSafeAreaInset, 0)
        let bottomSafeArea = max(snapshot.bottomSafeAreaInset, 0)

        switch snapshot.adaptiveMode {
        case .fullscreen:
            return .hidden

        case .twoColumnSplit:
            let contentFrame = snapshot.contentFrame
            guard contentFrame.width > 1, contentFrame.height > 1 else {
                return .hidden
            }
            let topY = min(max(contentFrame.minY, topSafeArea), max(contentFrame.maxY - minimumPopupHeight, 0))
            let height = max(contentFrame.maxY - topY, min(minimumPopupHeight, contentFrame.height))
            let clipFrame = CGRect(x: contentFrame.minX, y: topY, width: contentFrame.width, height: height)
            return VideoDetailCommentPopupResolvedGeometry(
                clipFrame: clipFrame,
                popupCardFrame: CGRect(origin: .zero, size: clipFrame.size),
                topCornerRadius: splitTopCornerRadius,
                bottomSafeAreaInset: bottomSafeArea,
                allowsHorizontalSwipeDismissAtRoot: true,
                isHidden: false
            )

        case .compactStacked:
            let containerWidth = snapshot.containerSize.width
            let containerHeight = snapshot.containerSize.height
            let minCollapsedTopY = topSafeArea + max(snapshot.collapsedBarHeight, 0)
            let baseCommentsTopY: CGFloat
            if let liveTopY = snapshot.liveCommentsTopY, liveTopY > 0.5 {
                baseCommentsTopY = max(liveTopY, minCollapsedTopY)
            } else if snapshot.playerFrame.maxY > 0.5 {
                baseCommentsTopY = snapshot.playerFrame.maxY
            } else if snapshot.contentFrame.minY > 0.5 {
                baseCommentsTopY = snapshot.contentFrame.minY
            } else {
                baseCommentsTopY = minCollapsedTopY
            }

            let availableBelowVideo = containerHeight - baseCommentsTopY
            let isPortraitVideo =
                snapshot.videoAspectRatio > 0
                && snapshot.videoAspectRatio < AppSheetSizingPolicy.portraitVideoAspectThreshold
            let rawTopY: CGFloat
            if isPortraitVideo,
                availableBelowVideo < containerHeight * AppSheetSizingPolicy.portraitBelowVideoMinimumFraction
            {
                let fallbackTopY = (containerHeight * (1 - AppSheetSizingPolicy.portraitVideoSheetMaxFraction))
                    .rounded(.down)
                rawTopY = max(fallbackTopY, topSafeArea)
            } else {
                rawTopY = max(baseCommentsTopY, topSafeArea)
            }

            let maxTopY = max(containerHeight - min(minimumPopupHeight, containerHeight), 0)
            let resolvedTopY = min(max(rawTopY, 0), maxTopY)
            let height = max(containerHeight - resolvedTopY, 0)
            let clipFrame = CGRect(x: 0, y: resolvedTopY, width: containerWidth, height: height)
            return VideoDetailCommentPopupResolvedGeometry(
                clipFrame: clipFrame,
                popupCardFrame: CGRect(origin: .zero, size: clipFrame.size),
                topCornerRadius: compactTopCornerRadius,
                bottomSafeAreaInset: bottomSafeArea,
                allowsHorizontalSwipeDismissAtRoot: false,
                isHidden: false
            )
        }
    }
}

enum VideoDetailCommentPopupPresentation {
    case commentThread(VideoDetailCommentThreadSheetPresentation)
    case commentDialog(VideoDetailSplitCommentDialogPayload)

    var id: UUID {
        switch self {
        case .commentThread(let presentation): presentation.id
        case .commentDialog(let dialog): dialog.id
        }
    }
}

@MainActor final class PassthroughCommentPopupRootView: UIView {
    weak var interactiveTargetView: UIView?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isUserInteractionEnabled, !isHidden, alpha > 0.01 else { return nil }
        guard let target = interactiveTargetView, !target.isHidden, target.alpha > 0.01 else { return nil }
        let pointInTarget = convert(point, to: target)
        guard target.bounds.contains(pointInTarget) else { return nil }
        return target.hitTest(pointInTarget, with: event)
    }
}

@MainActor final class VideoDetailCommentPopupContainerController: UIViewController, VideoDetailPausedHeaderSyncing,
    UIGestureRecognizerDelegate
{
    private final class HostEnvironmentState: ObservableObject {
        @Published var pageColorScheme: ColorScheme?
        @Published var standardHorizontalInset: CGFloat
        @Published var videoSheetContext: AppVideoSheetContext
        @Published var oledPureBlackEnabled: Bool

        init(
            pageColorScheme: ColorScheme?,
            standardHorizontalInset: CGFloat,
            videoSheetContext: AppVideoSheetContext,
            oledPureBlackEnabled: Bool
        ) {
            self.pageColorScheme = pageColorScheme
            self.standardHorizontalInset = standardHorizontalInset
            self.videoSheetContext = videoSheetContext
            self.oledPureBlackEnabled = oledPureBlackEnabled
        }
    }

    private struct EmbeddedPopupHostWrapper<Content: View>: View {
        @ObservedObject var hostState: HostEnvironmentState
        let dependencies: AppDependencies
        let viewModel: VideoDetailViewModel
        let splitColumnOverlay: VideoDetailSplitColumnOverlayController
        let embeddedNavigationState: CommentEmbeddedNavigationState
        let openVideoOwnerRoute: ((VideoOwner) -> Void)?
        let openAppURL: ((URL) -> Void)?
        let onDismiss: () -> Void
        let content: Content

        private var videoReferer: String {
            let bvid = viewModel.detail.bvid.trimmingCharacters(in: .whitespacesAndNewlines)
            return bvid.isEmpty ? "https://www.bilibili.com" : "https://www.bilibili.com/video/\(bvid)"
        }

        var body: some View {
            let base = content
                .environmentObject(dependencies)
                .environmentObject(dependencies.libraryStore)
                .environmentObject(dependencies.sessionStore)
                .environment(\.openVideoOwnerRouteAction, openVideoOwnerRoute)
                .environment(\.openAppURLAction, openAppURL)
                .environment(\.appThemeTintColor, dependencies.libraryStore.appTintColor)
                .environment(\.liquidGlassStylePreference, dependencies.libraryStore.liquidGlassStylePreference)
                .environment(\.oledPureBlackEnabled, hostState.oledPureBlackEnabled)
                .environment(\.commentBodyCollapseLineLimit, dependencies.libraryStore.commentBodyCollapseLineLimit)
                .environment(
                    \.commentInlineReplyExpandThreshold,
                    dependencies.libraryStore.commentInlineReplyExpandThreshold
                )
                .environment(\.videoDetailSplitColumnOverlay, splitColumnOverlay)
                .environment(\.appVideoSheetContext, hostState.videoSheetContext)
                .environment(\.videoDetailBelowPlayerSheetMaxHeight, hostState.videoSheetContext.belowVideoDetentHeight)
                .environment(\.videoDetailSplitSheetDismiss, onDismiss)
                .environment(\.videoDetailStandardHorizontalInset, hostState.standardHorizontalInset)
                .environment(\.videoCoverAspectRatio, dependencies.libraryStore.videoCoverAspectRatio)
                .environment(\.commentContentOwnerMID, viewModel.detail.owner?.mid)
                .commentLikeTarget(
                    oid: viewModel.commentTarget?.oid,
                    type: viewModel.commentTarget?.type,
                    referer: videoReferer
                )
                .environment(\.commentTimestampJumpContext, viewModel.commentTimestampJumpContext)
                .environment(\.commentModerationContext, viewModel.makeCommentModerationContext())
                .environment(\.commentActionCoordinator, viewModel.commentActionCoordinator)
                .environment(\.isEmbeddedInVideoDetailCommentPopup, true)
                .environment(\.commentEmbeddedNavigationState, embeddedNavigationState)
            if let pageColorScheme = hostState.pageColorScheme {
                base.environment(\.appContentColorScheme, pageColorScheme)
            } else {
                base
            }
        }
    }

    private let viewModel: VideoDetailViewModel
    private let dependencies: AppDependencies
    private let splitColumnOverlay: VideoDetailSplitColumnOverlayController
    private weak var sheetDriver: VideoDetailContentSheetDriver?
    private let openVideoOwnerRoute: ((VideoOwner) -> Void)?
    private let openAppURL: ((URL) -> Void)?
    private let submitReply: (DynamicCommentComposerTarget, String, [DynamicCommentImage]?) async throws -> Void
    private let submitReplyWithMetadata:
        (
            (DynamicCommentComposerTarget, String, [DynamicCommentImage]?, RichCommentSubmissionMetadata) async throws
                -> Void
        )?

    var onDidDismiss: ((UUID) -> Void)?
    var onPopupVisibilityChange: ((Bool) -> Void)?

    private let rootPassthroughView = PassthroughCommentPopupRootView()
    private let clipContainerView = UIView()
    private let popupCardView = UIView()
    private let cardSurfaceView = UIView()
    private let topRimLayer = CAShapeLayer()

    private let hostEnvironmentState: HostEnvironmentState
    private var embeddedNavigationState: CommentEmbeddedNavigationState?
    private var contentHostController: UIHostingController<AnyView>?
    private(set) var activePresentationID: UUID?
    private(set) var dismissingPresentationID: UUID?
    private(set) var activeAnimator: UIViewPropertyAnimator?
    private var layoutAnimator: UIViewPropertyAnimator?
    private var isRegisteredSheetDriverObserver = false
    private var lastReportedVisibility = false
    private var cancellables = Set<AnyCancellable>()

    private(set) var geometrySnapshot = VideoDetailCommentPopupGeometrySnapshot.empty
    private(set) var resolvedGeometry = VideoDetailCommentPopupResolvedGeometry.hidden
    private var pageColorScheme: ColorScheme?

    private(set) lazy var verticalDismissPanGestureRecognizer: UIPanGestureRecognizer = {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleVerticalDismissPan(_:)))
        pan.delegate = self
        pan.cancelsTouchesInView = false
        return pan
    }()

    private(set) lazy var horizontalEdgePanGestureRecognizer: UIPanGestureRecognizer = {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleHorizontalEdgePan(_:)))
        pan.delegate = self
        pan.cancelsTouchesInView = true
        return pan
    }()

    private var verticalDragStartedInHeader = false
    private var isVerticalDragEngaged = false
    private var verticalDragOriginTranslationY: CGFloat = 0
    private var lastVerticalDragTranslationY: CGFloat = 0
    private var verticalDragOriginalBounces: Bool?
    private var verticalDragScrollOffsetObservation: NSKeyValueObservation?
    private var isClampingTrackedScrollOffset = false
    private weak var verticalDragTrackedScrollView: UIScrollView?
    private var horizontalDragTargetsNestedDialog = false

    var hasActivePopup: Bool { activePresentationID != nil && dismissingPresentationID == nil }
    var isAtNestedDialogLevel: Bool { hasActivePopup && (embeddedNavigationState?.isShowingDialog == true) }
    var popupCardFrameInContainerView: CGRect {
        guard hasActivePopup, !resolvedGeometry.isHidden, isViewLoaded else { return .zero }
        return popupCardView.convert(popupCardView.bounds, to: view)
    }

    init(
        viewModel: VideoDetailViewModel,
        dependencies: AppDependencies,
        splitColumnOverlay: VideoDetailSplitColumnOverlayController,
        sheetDriver: VideoDetailContentSheetDriver,
        openVideoOwnerRoute: ((VideoOwner) -> Void)?,
        openAppURL: ((URL) -> Void)?,
        submitReply: @escaping (DynamicCommentComposerTarget, String, [DynamicCommentImage]?) async throws -> Void,
        submitReplyWithMetadata: (
            (DynamicCommentComposerTarget, String, [DynamicCommentImage]?, RichCommentSubmissionMetadata) async throws
                -> Void
        )?
    ) {
        self.viewModel = viewModel
        self.dependencies = dependencies
        self.splitColumnOverlay = splitColumnOverlay
        self.sheetDriver = sheetDriver
        self.openVideoOwnerRoute = openVideoOwnerRoute
        self.openAppURL = openAppURL
        self.submitReply = submitReply
        self.submitReplyWithMetadata = submitReplyWithMetadata
        self.hostEnvironmentState = HostEnvironmentState(
            pageColorScheme: nil,
            standardHorizontalInset: dependencies.libraryStore.standardPageHorizontalInset,
            videoSheetContext: splitColumnOverlay.videoSheetContext,
            oledPureBlackEnabled: dependencies.libraryStore.oledPureBlackEnabled
        )
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError("init(coder:) has not been implemented") }

    isolated deinit {
        activeAnimator?.stopAnimation(true)
        activeAnimator = nil
        layoutAnimator?.stopAnimation(true)
        layoutAnimator = nil
        if isRegisteredSheetDriverObserver {
            sheetDriver?.unregisterHeaderObserver(self)
        }
    }

    override func loadView() {
        rootPassthroughView.backgroundColor = .clear
        rootPassthroughView.isOpaque = false
        rootPassthroughView.clipsToBounds = false
        rootPassthroughView.isUserInteractionEnabled = false
        view = rootPassthroughView
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        clipContainerView.backgroundColor = .clear
        clipContainerView.isOpaque = false
        clipContainerView.clipsToBounds = true
        clipContainerView.isHidden = true
        rootPassthroughView.addSubview(clipContainerView)

        popupCardView.backgroundColor = .clear
        popupCardView.isOpaque = false
        popupCardView.clipsToBounds = false
        popupCardView.layer.shadowColor = UIColor.black.cgColor
        popupCardView.layer.shadowOffset = CGSize(width: 0, height: -4)
        popupCardView.layer.shadowRadius = 16
        popupCardView.layer.shadowOpacity = 0.14
        clipContainerView.addSubview(popupCardView)

        cardSurfaceView.clipsToBounds = true
        cardSurfaceView.layer.cornerCurve = .continuous
        cardSurfaceView.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        popupCardView.addSubview(cardSurfaceView)

        topRimLayer.fillColor = UIColor.clear.cgColor
        cardSurfaceView.layer.addSublayer(topRimLayer)

        popupCardView.addGestureRecognizer(verticalDismissPanGestureRecognizer)
        popupCardView.addGestureRecognizer(horizontalEdgePanGestureRecognizer)
        verticalDismissPanGestureRecognizer.require(toFail: horizontalEdgePanGestureRecognizer)

        rootPassthroughView.interactiveTargetView = popupCardView

        dependencies.libraryStore.$oledPureBlackEnabled.removeDuplicates().receive(on: RunLoop.main).sink {
            [weak self] enabled in
            guard let self else { return }
            self.hostEnvironmentState.oledPureBlackEnabled = enabled
            self.updateCardSurfaceAppearance()
        }.store(in: &cancellables)

        updateCardSurfaceAppearance()
        applyResolvedGeometry(animated: false)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // Never patch containerSize alone onto a stale geometry snapshot; wait for the
        // host to deliver a complete, atomic VideoDetailCommentPopupGeometrySnapshot.
        updateCardShadowAndRimPaths()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
            updateCardSurfaceAppearance()
        }
    }

    override func accessibilityPerformEscape() -> Bool {
        handleEscapeAction()
    }

    func handleEscapeAction() -> Bool {
        guard hasActivePopup else { return false }
        if let navState = embeddedNavigationState, navState.isShowingDialog, let pop = navState.onPopDialog {
            pop()
            return true
        }
        dismissPopup(animated: true)
        return true
    }

    func updatePageColorScheme(_ colorScheme: ColorScheme?) {
        pageColorScheme = colorScheme
        hostEnvironmentState.pageColorScheme = colorScheme
        let style: UIUserInterfaceStyle =
            switch colorScheme {
            case .dark: .dark
            case .light: .light
            case nil: .unspecified
            }
        overrideUserInterfaceStyle = style
        contentHostController?.overrideUserInterfaceStyle = style
        updateCardSurfaceAppearance()
    }

    private func isDriverConfigurationCompatible(
        _ configuration: VideoDetailContentSheetConfiguration,
        with snapshot: VideoDetailCommentPopupGeometrySnapshot
    ) -> Bool {
        guard configuration.isCompactStacked, configuration.restingTopY > 0.5,
            snapshot.adaptiveMode == .compactStacked, !snapshot.usesFullscreenLayout,
            snapshot.containerSize.width > 1
        else { return false }
        let expectedStandardHeight = VideoDetailShellLayout.standardPlayerHeight(forWidth: snapshot.containerSize.width)
        return abs(configuration.standardPlayerHeight - expectedStandardHeight) <= 2.0
    }

    func updateGeometry(_ snapshot: VideoDetailCommentPopupGeometrySnapshot) {
        if !snapshot.usesFullscreenLayout,
            snapshot.containerSize.width <= 1 || snapshot.containerSize.height <= 1,
            geometrySnapshot.containerSize.width > 1 && geometrySnapshot.containerSize.height > 1
        {
            return
        }
        var next = snapshot
        if next.adaptiveMode == .compactStacked, !next.usesFullscreenLayout,
            let driver = sheetDriver, driver.hasConfiguredLayout,
            isDriverConfigurationCompatible(driver.configuration, with: next)
        {
            next.liveCommentsTopY = max(driver.configuration.topSafeArea, 0) + driver.sheetTopY
        }
        guard next != geometrySnapshot else { return }
        let modeChanged = next.adaptiveMode != geometrySnapshot.adaptiveMode
        geometrySnapshot = next

        let desiredInset =
            next.adaptiveMode == .twoColumnSplit
            ? 14 : dependencies.libraryStore.standardPageHorizontalInset
        if abs(hostEnvironmentState.standardHorizontalInset - desiredInset) > 0.5 {
            hostEnvironmentState.standardHorizontalInset = desiredInset
        }
        if hostEnvironmentState.videoSheetContext != splitColumnOverlay.videoSheetContext {
            hostEnvironmentState.videoSheetContext = splitColumnOverlay.videoSheetContext
        }

        if next.usesFullscreenLayout, activePresentationID != nil {
            dismissPopup(animated: false)
            return
        }

        if dismissingPresentationID != nil {
            return
        }

        applyResolvedGeometry(animated: modeChanged && hasActivePopup && !UIAccessibility.isReduceMotionEnabled)
    }

    func updatePresentation(_ presentation: VideoDetailCommentPopupPresentation?, animated: Bool = true) {
        guard let presentation else {
            if activePresentationID != nil {
                dismissPopup(animated: animated)
            }
            return
        }
        if activePresentationID == presentation.id {
            if dismissingPresentationID == presentation.id {
                // Never allow a same-route refresh to revoke an in-flight dismissal.
                return
            }
            syncDriverObservationIfNeeded()
            applyResolvedGeometry(animated: false)
            return
        }
        present(presentation, animated: animated)
    }

    func sceneWillDeactivate() {
        cancelActiveVerticalDragAndRestoreScrollView(resetTransform: dismissingPresentationID == nil)
        if horizontalDragTargetsNestedDialog {
            horizontalDragTargetsNestedDialog = false
            embeddedNavigationState?.interactiveDialogPopOffset = 0
        }
        if let pendingDismissID = dismissingPresentationID {
            cancelActiveAnimator()
            finalizeTeardown(notifyingDismissedID: pendingDismissID)
        }
    }

    func sceneDidActivate() {
        if let pendingDismissID = dismissingPresentationID {
            cancelActiveAnimator()
            finalizeTeardown(notifyingDismissedID: pendingDismissID)
            return
        }
        if hasActivePopup, isViewLoaded {
            let shouldShow = !resolvedGeometry.isHidden
            clipContainerView.isHidden = !shouldShow
            rootPassthroughView.isUserInteractionEnabled = shouldShow
            if activeAnimator == nil && !isVerticalDragEngaged && popupCardView.transform != .identity {
                popupCardView.transform = .identity
            }
        }
    }

    func dismissPopup(
        animated: Bool,
        velocity: CGFloat = 0,
        horizontalExit: Bool = false,
        expectedID: UUID? = nil
    ) {
        guard let dismissedID = activePresentationID else { return }
        if let expectedID, dismissedID != expectedID { return }
        if dismissingPresentationID == dismissedID {
            if animated { return }
            cancelActiveAnimator()
            finalizeTeardown(notifyingDismissedID: dismissedID)
            return
        }
        cancelActiveAnimator()
        cancelActiveVerticalDragAndRestoreScrollView(resetTransform: false)

        let shouldAnimate =
            animated
            && !UIAccessibility.isReduceMotionEnabled
            && !resolvedGeometry.isHidden
            && isViewLoaded
            && popupCardView.bounds.height > 1

        if !shouldAnimate {
            finalizeTeardown(notifyingDismissedID: dismissedID)
            return
        }

        dismissingPresentationID = dismissedID
        rootPassthroughView.isUserInteractionEnabled = false
        notifyVisibilityIfNeeded()

        let targetTransform: CGAffineTransform
        let travelDistance: CGFloat
        if horizontalExit {
            travelDistance = max(clipContainerView.bounds.width + 24, 1)
            targetTransform = CGAffineTransform(translationX: travelDistance, y: 0)
        } else {
            travelDistance = max(popupCardView.bounds.height + 24, 1)
            targetTransform = CGAffineTransform(translationX: 0, y: travelDistance)
        }

        let normalizedVelocity = min(max(velocity / travelDistance, 0), 12)
        let spring = UISpringTimingParameters(
            duration: 0.26,
            bounce: 0.0,
            initialVelocity: CGVector(
                dx: horizontalExit ? normalizedVelocity : 0,
                dy: horizontalExit ? 0 : normalizedVelocity
            )
        )
        let animator = UIViewPropertyAnimator(duration: 0.26, timingParameters: spring)
        animator.addAnimations { [weak self] in
            self?.popupCardView.transform = targetTransform
        }
        animator.addCompletion { [weak self, weak animator] _ in
            // Always finalize the dismissal regardless of UIViewAnimatingPosition (.end, .start, or .current).
            self?.completeDismissalIfCurrent(dismissedID: dismissedID, animator: animator)
        }
        activeAnimator = animator
        animator.startAnimation()
    }

    private func completeDismissalIfCurrent(dismissedID: UUID, animator: UIViewPropertyAnimator?) {
        guard dismissingPresentationID == dismissedID else { return }
        if let animator, let activeAnimator, activeAnimator !== animator {
            return
        }
        activeAnimator = nil
        finalizeTeardown(notifyingDismissedID: dismissedID)
    }

    /// Synchronously destroys the embedded comment popup without firing external binding mutations.
    /// Safe to invoke from `prepareForDismantle()`.
    func tearDownImmediately() {
        cancelActiveAnimator()
        finalizeTeardown(notifyingDismissedID: nil)
    }

    // MARK: - VideoDetailPausedHeaderSyncing (120Hz Compact Paused-Collapse Tracking)

    func applyPausedHeaderState(outerOffset: CGFloat, configuration: VideoDetailContentSheetConfiguration) {
        syncLiveTopYFromSheetDriver(outerOffset: outerOffset, configuration: configuration)
    }

    func animatePausedHeaderStep(outerOffset: CGFloat, configuration: VideoDetailContentSheetConfiguration) {
        syncLiveTopYFromSheetDriver(outerOffset: outerOffset, configuration: configuration)
    }

    private func syncLiveTopYFromSheetDriver(
        outerOffset: CGFloat,
        configuration: VideoDetailContentSheetConfiguration
    ) {
        guard hasActivePopup,
            isDriverConfigurationCompatible(configuration, with: geometrySnapshot)
        else { return }
        let liveTopY = max(configuration.topSafeArea, 0) + configuration.sheetTopY(forOuterOffset: outerOffset)
        guard abs((geometrySnapshot.liveCommentsTopY ?? -1) - liveTopY) > 0.25 else { return }
        geometrySnapshot.liveCommentsTopY = liveTopY
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyResolvedGeometry(animated: false)
        CATransaction.commit()
    }

    // MARK: - Presentation & Teardown Helpers

    private func present(_ presentation: VideoDetailCommentPopupPresentation, animated: Bool) {
        loadViewIfNeeded()
        cancelActiveAnimator()
        cancelActiveVerticalDragAndRestoreScrollView(resetTransform: true)
        removeContentHostController()

        let presentationID = presentation.id
        let navState = CommentEmbeddedNavigationState()
        navState.onDismissPopup = { [weak self] in
            self?.dismissPopup(animated: true, expectedID: presentationID)
        }
        embeddedNavigationState = navState
        activePresentationID = presentationID
        dismissingPresentationID = nil

        hostEnvironmentState.videoSheetContext = splitColumnOverlay.videoSheetContext
        hostEnvironmentState.standardHorizontalInset =
            geometrySnapshot.adaptiveMode == .twoColumnSplit
            ? 14 : dependencies.libraryStore.standardPageHorizontalInset
        hostEnvironmentState.oledPureBlackEnabled = dependencies.libraryStore.oledPureBlackEnabled

        let contentView = makeContentView(for: presentation)
        let wrapped = AnyView(
            EmbeddedPopupHostWrapper(
                hostState: hostEnvironmentState,
                dependencies: dependencies,
                viewModel: viewModel,
                splitColumnOverlay: splitColumnOverlay,
                embeddedNavigationState: navState,
                openVideoOwnerRoute: openVideoOwnerRoute,
                openAppURL: openAppURL,
                onDismiss: { [weak self] in self?.dismissPopup(animated: true, expectedID: presentationID) },
                content: contentView
            )
        )

        let host = UIHostingController(rootView: wrapped)
        host.view.backgroundColor = .clear
        host.view.isOpaque = false
        host.overrideUserInterfaceStyle = overrideUserInterfaceStyle
        addChild(host)
        host.view.frame = cardSurfaceView.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        cardSurfaceView.insertSubview(host.view, at: 0)
        host.didMove(toParent: self)
        contentHostController = host

        syncDriverObservationIfNeeded()
        if let driver = sheetDriver, driver.hasConfiguredLayout,
            isDriverConfigurationCompatible(driver.configuration, with: geometrySnapshot)
        {
            geometrySnapshot.liveCommentsTopY = max(driver.configuration.topSafeArea, 0) + driver.sheetTopY
        }
        applyResolvedGeometry(animated: false)
        updateCardSurfaceAppearance()
        notifyVisibilityIfNeeded()

        let shouldAnimate =
            animated
            && !UIAccessibility.isReduceMotionEnabled
            && !resolvedGeometry.isHidden
            && popupCardView.bounds.height > 1

        if shouldAnimate {
            popupCardView.transform = CGAffineTransform(translationX: 0, y: popupCardView.bounds.height + 24)
            let spring = UISpringTimingParameters(duration: 0.34, bounce: 0.0)
            let animator = UIViewPropertyAnimator(duration: 0.34, timingParameters: spring)
            animator.addAnimations { [weak self] in
                self?.popupCardView.transform = .identity
            }
            animator.addCompletion { [weak self, weak animator] _ in
                guard let self, self.activeAnimator === animator else { return }
                self.activeAnimator = nil
            }
            activeAnimator = animator
            animator.startAnimation()
        } else {
            popupCardView.transform = .identity
        }

        UIAccessibility.post(notification: .screenChanged, argument: popupCardView)
    }

    private func makeContentView(for presentation: VideoDetailCommentPopupPresentation) -> AnyView {
        switch presentation {
        case .commentThread(let threadPresentation):
            return AnyView(
                viewModel.makeCommentRepliesSheet(
                    presentation: threadPresentation,
                    submitReply: submitReply,
                    submitReplyWithMetadata: submitReplyWithMetadata
                )
            )
        case .commentDialog(let dialog):
            return AnyView(
                CommentDialogSheet(
                    rootComment: dialog.rootComment,
                    focusReply: dialog.focusReply,
                    store: dialog.store,
                    loadDialog: dialog.loadDialog,
                    reloadDialog: dialog.reloadDialog,
                    loadMoreDialog: dialog.loadMoreDialog,
                    composerExtras: dialog.composerExtras ?? viewModel.makeRichCommentComposerExtras(),
                    submitReply: dialog.submitReply,
                    submitReplyWithMetadata: dialog.submitReplyWithMetadata
                )
            )
        }
    }

    private func finalizeTeardown(notifyingDismissedID dismissedID: UUID?) {
        unregisterDriverObservationIfNeeded()
        cancelActiveVerticalDragAndRestoreScrollView(resetTransform: false)
        horizontalDragTargetsNestedDialog = false
        removeContentHostController()
        activePresentationID = nil
        dismissingPresentationID = nil
        embeddedNavigationState = nil
        popupCardView.transform = .identity
        if isViewLoaded {
            clipContainerView.isHidden = true
            rootPassthroughView.isUserInteractionEnabled = false
        }
        notifyVisibilityIfNeeded()
        if let dismissedID {
            onDidDismiss?(dismissedID)
            UIAccessibility.post(notification: .screenChanged, argument: nil)
        }
    }

    private func removeContentHostController() {
        guard let host = contentHostController else { return }
        contentHostController = nil
        host.willMove(toParent: nil)
        host.view.removeFromSuperview()
        host.removeFromParent()
    }

    private func cancelActiveAnimator() {
        if let animator = activeAnimator {
            activeAnimator = nil
            animator.stopAnimation(true)
        }
        cancelLayoutAnimator()
    }

    private func cancelLayoutAnimator() {
        if let animator = layoutAnimator {
            layoutAnimator = nil
            animator.stopAnimation(true)
        }
    }

    private func syncDriverObservationIfNeeded() {
        let shouldObserve = hasActivePopup && geometrySnapshot.adaptiveMode == .compactStacked
        if shouldObserve, !isRegisteredSheetDriverObserver {
            isRegisteredSheetDriverObserver = true
            sheetDriver?.registerHeaderObserver(self)
        } else if !shouldObserve, isRegisteredSheetDriverObserver {
            unregisterDriverObservationIfNeeded()
        }
    }

    private func unregisterDriverObservationIfNeeded() {
        guard isRegisteredSheetDriverObserver else { return }
        isRegisteredSheetDriverObserver = false
        sheetDriver?.unregisterHeaderObserver(self)
    }

    private func notifyVisibilityIfNeeded() {
        let isVisible = hasActivePopup
        guard isVisible != lastReportedVisibility else { return }
        lastReportedVisibility = isVisible
        onPopupVisibilityChange?(isVisible)
    }

    // MARK: - Geometry & Visual Polish

    private func applyResolvedGeometry(animated: Bool) {
        let next = VideoDetailCommentPopupGeometryPolicy.resolve(geometrySnapshot)
        resolvedGeometry = next
        syncDriverObservationIfNeeded()

        guard isViewLoaded else { return }
        let shouldShow = hasActivePopup && !next.isHidden
        clipContainerView.isHidden = !shouldShow
        rootPassthroughView.isUserInteractionEnabled = shouldShow
        if !shouldShow {
            cancelActiveVerticalDragAndRestoreScrollView(resetTransform: dismissingPresentationID == nil)
        }
        guard !next.isHidden else { return }

        let topBleed = min(VideoDetailCommentPopupGeometryPolicy.shadowBleedTop, max(next.clipFrame.minY, 0))
        let targetClipFrame = CGRect(
            x: next.clipFrame.minX,
            y: next.clipFrame.minY - topBleed,
            width: next.clipFrame.width,
            height: next.clipFrame.height + topBleed
        )
        let targetCardBounds = CGRect(origin: .zero, size: next.popupCardFrame.size)
        let targetCardCenter = CGPoint(
            x: next.popupCardFrame.midX,
            y: topBleed + next.popupCardFrame.midY
        )

        let applyFrames = { [weak self] in
            guard let self else { return }
            if self.clipContainerView.frame != targetClipFrame {
                self.clipContainerView.frame = targetClipFrame
            }
            if self.popupCardView.bounds != targetCardBounds {
                self.popupCardView.bounds = targetCardBounds
            }
            if self.popupCardView.center != targetCardCenter {
                self.popupCardView.center = targetCardCenter
            }
            if self.cardSurfaceView.frame != targetCardBounds {
                self.cardSurfaceView.frame = targetCardBounds
            }
            self.cardSurfaceView.layer.cornerRadius = next.topCornerRadius
            self.contentHostController?.view.frame = targetCardBounds
            self.updateCardShadowAndRimPaths()
        }

        cancelLayoutAnimator()
        if animated {
            let animator = UIViewPropertyAnimator(
                duration: 0.28,
                timingParameters: UISpringTimingParameters(duration: 0.28, bounce: 0.0)
            )
            animator.addAnimations(applyFrames)
            animator.addCompletion { [weak self, weak animator] _ in
                guard let self, self.layoutAnimator === animator else { return }
                self.layoutAnimator = nil
            }
            layoutAnimator = animator
            animator.startAnimation()
        } else {
            applyFrames()
        }
    }

    private func updateCardSurfaceAppearance() {
        guard isViewLoaded else { return }
        let isDark: Bool =
            switch pageColorScheme {
            case .dark: true
            case .light: false
            case nil: traitCollection.userInterfaceStyle == .dark
            }
        let colorScheme: ColorScheme = isDark ? .dark : .light
        let usesPureBlack = AppOLEDBackgroundPolicy.usesPureBlack(
            enabled: hostEnvironmentState.oledPureBlackEnabled,
            colorScheme: colorScheme
        )
        cardSurfaceView.backgroundColor = usesPureBlack ? .black : .systemGroupedBackground
        popupCardView.layer.shadowOpacity = isDark ? 0.36 : 0.14
        topRimLayer.strokeColor =
            (isDark ? UIColor.white.withAlphaComponent(0.14) : UIColor.black.withAlphaComponent(0.08)).cgColor
        topRimLayer.lineWidth = 1.0 / max(traitCollection.displayScale > 0 ? traitCollection.displayScale : 2.0, 1.0)
        updateCardShadowAndRimPaths()
    }

    private func updateCardShadowAndRimPaths() {
        let bounds = cardSurfaceView.bounds
        guard bounds.width > 1, bounds.height > 1 else { return }
        let radius = resolvedGeometry.topCornerRadius
        let roundedPath = UIBezierPath(
            roundedRect: bounds,
            byRoundingCorners: [.topLeft, .topRight],
            cornerRadii: CGSize(width: radius, height: radius)
        )
        popupCardView.layer.shadowPath = roundedPath.cgPath

        let rimPath = UIBezierPath()
        let inset = topRimLayer.lineWidth * 0.5
        rimPath.move(to: CGPoint(x: inset, y: radius))
        rimPath.addArc(
            withCenter: CGPoint(x: radius, y: radius),
            radius: max(radius - inset, 0),
            startAngle: .pi,
            endAngle: 1.5 * .pi,
            clockwise: true
        )
        rimPath.addLine(to: CGPoint(x: bounds.width - radius, y: inset))
        rimPath.addArc(
            withCenter: CGPoint(x: bounds.width - radius, y: radius),
            radius: max(radius - inset, 0),
            startAngle: 1.5 * .pi,
            endAngle: 0,
            clockwise: true
        )
        topRimLayer.frame = bounds
        topRimLayer.path = rimPath.cgPath
    }

    // MARK: - Interactive Pull-Down & Edge-Swipe Gestures

    private func engageVerticalDrag(
        atTranslationY translationY: CGFloat,
        scrollView: UIScrollView?
    ) {
        isVerticalDragEngaged = true
        if let scrollView {
            let topOffset = -scrollView.adjustedContentInset.top
            let existingOverscroll = max(0, topOffset - scrollView.contentOffset.y)
            verticalDragOriginTranslationY = translationY - existingOverscroll
            if verticalDragOriginalBounces == nil {
                verticalDragOriginalBounces = scrollView.bounces
            }
            if scrollView.bounces {
                scrollView.bounces = false
            }
            clampTrackedScrollViewToTop(scrollView)
            installTrackedScrollOffsetClampIfNeeded(for: scrollView)
            if existingOverscroll > 0 {
                popupCardView.transform = CGAffineTransform(translationX: 0, y: existingOverscroll)
            }
        } else {
            verticalDragOriginTranslationY = translationY
        }
    }

    private func clampTrackedScrollViewToTop(_ scrollView: UIScrollView) {
        guard !isClampingTrackedScrollOffset else { return }
        let topOffset = -scrollView.adjustedContentInset.top
        guard abs(scrollView.contentOffset.y - topOffset) > 0.25 else { return }
        isClampingTrackedScrollOffset = true
        scrollView.contentOffset.y = topOffset
        isClampingTrackedScrollOffset = false
    }

    private func installTrackedScrollOffsetClampIfNeeded(for scrollView: UIScrollView) {
        verticalDragScrollOffsetObservation?.invalidate()
        verticalDragScrollOffsetObservation = scrollView.observe(\.contentOffset, options: [.new]) {
            [weak self, weak scrollView] _, _ in
            MainActor.assumeIsolated {
                guard let self, self.isVerticalDragEngaged, let scrollView else { return }
                self.clampTrackedScrollViewToTop(scrollView)
            }
        }
    }

    private func cancelActiveVerticalDragAndRestoreScrollView(resetTransform: Bool = true) {
        verticalDragScrollOffsetObservation?.invalidate()
        verticalDragScrollOffsetObservation = nil
        restoreTrackedScrollViewBouncesIfNeeded()
        verticalDragTrackedScrollView = nil
        isVerticalDragEngaged = false
        verticalDragStartedInHeader = false
        verticalDragOriginTranslationY = 0
        lastVerticalDragTranslationY = 0
        if resetTransform, popupCardView.transform != .identity {
            popupCardView.transform = .identity
        }
    }

    private func restoreTrackedScrollViewBouncesIfNeeded() {
        verticalDragScrollOffsetObservation?.invalidate()
        verticalDragScrollOffsetObservation = nil
        if let scrollView = verticalDragTrackedScrollView, let originalBounces = verticalDragOriginalBounces {
            if scrollView.bounces != originalBounces {
                scrollView.bounces = originalBounces
            }
        }
        verticalDragOriginalBounces = nil
    }

    @objc private func handleVerticalDismissPan(_ gesture: UIPanGestureRecognizer) {
        processVerticalDismissPan(
            state: gesture.state,
            location: gesture.location(in: popupCardView),
            translation: gesture.translation(in: clipContainerView),
            velocity: gesture.velocity(in: clipContainerView)
        )
    }

    func processVerticalDismissPan(
        state: UIGestureRecognizer.State,
        location: CGPoint,
        translation: CGPoint,
        velocity: CGPoint
    ) {
        if state == .cancelled || state == .failed || (!hasActivePopup && state == .ended) {
            cancelActiveVerticalDragAndRestoreScrollView(resetTransform: hasActivePopup)
            return
        }
        guard hasActivePopup else { return }

        switch state {
        case .began:
            cancelActiveAnimator()
            restoreTrackedScrollViewBouncesIfNeeded()
            verticalDragStartedInHeader = location.y <= CommentEmbeddedHeaderMetrics.totalHeaderHeight
            verticalDragTrackedScrollView =
                verticalDragStartedInHeader ? nil : findVerticalScrollView(at: location)
            isVerticalDragEngaged = false
            verticalDragOriginTranslationY = 0
            lastVerticalDragTranslationY = translation.y

            if verticalDragStartedInHeader {
                isVerticalDragEngaged = true
            } else if let scrollView = verticalDragTrackedScrollView {
                let topOffset = -scrollView.adjustedContentInset.top
                if scrollView.contentOffset.y <= topOffset + 1.0 && (velocity.y > 0 || translation.y > 0) {
                    engageVerticalDrag(atTranslationY: translation.y, scrollView: scrollView)
                }
            } else if velocity.y > 0 || translation.y > 0 {
                isVerticalDragEngaged = true
            }

        case .changed:
            let deltaY = translation.y - lastVerticalDragTranslationY
            lastVerticalDragTranslationY = translation.y

            if !isVerticalDragEngaged {
                if let scrollView = verticalDragTrackedScrollView {
                    let topOffset = -scrollView.adjustedContentInset.top
                    if scrollView.contentOffset.y <= topOffset + 1.0 && deltaY > 0 {
                        engageVerticalDrag(atTranslationY: translation.y, scrollView: scrollView)
                    } else {
                        return
                    }
                } else if translation.y > 0 {
                    engageVerticalDrag(atTranslationY: 0, scrollView: nil)
                } else {
                    return
                }
            }

            let effectiveY = translation.y - verticalDragOriginTranslationY
            if effectiveY >= 0 {
                if let scrollView = verticalDragTrackedScrollView {
                    let topOffset = -scrollView.adjustedContentInset.top
                    if scrollView.bounces {
                        scrollView.bounces = false
                    }
                    if abs(scrollView.contentOffset.y - topOffset) > 0.25 {
                        scrollView.contentOffset.y = topOffset
                    }
                }
                popupCardView.transform = effectiveY > 0 ? CGAffineTransform(translationX: 0, y: effectiveY) : .identity
            } else if verticalDragStartedInHeader {
                let rubberBand = -min(pow(-effectiveY, 0.72) * 0.45, 18)
                popupCardView.transform = CGAffineTransform(translationX: 0, y: rubberBand)
            } else if effectiveY < -1.0 {
                // Seamless handoff back into inner scrolling only when genuinely pushing upward past top.
                popupCardView.transform = .identity
                restoreTrackedScrollViewBouncesIfNeeded()
                isVerticalDragEngaged = false
            } else {
                // Keep engagement across tiny negative jitter within [-1.0, 0).
                if let scrollView = verticalDragTrackedScrollView {
                    let topOffset = -scrollView.adjustedContentInset.top
                    if scrollView.bounces {
                        scrollView.bounces = false
                    }
                    if abs(scrollView.contentOffset.y - topOffset) > 0.25 {
                        scrollView.contentOffset.y = topOffset
                    }
                }
                popupCardView.transform = .identity
            }

        case .ended:
            let wasEngaged = isVerticalDragEngaged
            let effectiveY = max(translation.y - verticalDragOriginTranslationY, 0)
            let trackedScrollView = verticalDragTrackedScrollView
            cancelActiveVerticalDragAndRestoreScrollView(resetTransform: false)
            guard wasEngaged else { return }

            if let trackedScrollView {
                let topOffset = -trackedScrollView.adjustedContentInset.top
                if trackedScrollView.contentOffset.y < topOffset || effectiveY > 0 {
                    trackedScrollView.setContentOffset(
                        CGPoint(x: trackedScrollView.contentOffset.x, y: topOffset),
                        animated: false
                    )
                }
            }

            if CommentPanelDismissPolicy.shouldDismissPullDown(translationY: effectiveY, velocityY: velocity.y) {
                dismissPopup(animated: true, velocity: max(velocity.y, 0), horizontalExit: false)
            } else {
                snapCardBackToIdentity()
            }

        default:
            break
        }
    }

    @objc private func handleHorizontalEdgePan(_ gesture: UIPanGestureRecognizer) {
        guard hasActivePopup else { return }
        let translation = gesture.translation(in: clipContainerView)
        let velocity = gesture.velocity(in: clipContainerView)

        switch gesture.state {
        case .began:
            cancelActiveAnimator()
            horizontalDragTargetsNestedDialog = (embeddedNavigationState?.isShowingDialog == true)

        case .changed:
            let tx = max(0, translation.x)
            if horizontalDragTargetsNestedDialog {
                embeddedNavigationState?.interactiveDialogPopOffset = tx
            } else {
                popupCardView.transform = CGAffineTransform(translationX: tx, y: 0)
            }

        case .ended, .cancelled, .failed:
            let shouldComplete =
                gesture.state == .ended
                && CommentPanelDismissPolicy.shouldDismissRightSwipe(translationX: translation.x, velocityX: velocity.x)
            if horizontalDragTargetsNestedDialog {
                horizontalDragTargetsNestedDialog = false
                if shouldComplete {
                    embeddedNavigationState?.interactiveDialogPopOffset = 0
                    embeddedNavigationState?.onPopDialog?()
                } else {
                    withAnimation(
                        UIAccessibility.isReduceMotionEnabled ? nil : .spring(response: 0.26, dampingFraction: 0.88)
                    ) {
                        embeddedNavigationState?.interactiveDialogPopOffset = 0
                    }
                }
            } else {
                if shouldComplete {
                    dismissPopup(animated: true, velocity: max(velocity.x, 0), horizontalExit: true)
                } else {
                    snapCardBackToIdentity()
                }
            }

        default:
            break
        }
    }

    private func snapCardBackToIdentity() {
        guard popupCardView.transform != .identity else { return }
        if UIAccessibility.isReduceMotionEnabled {
            popupCardView.transform = .identity
            return
        }
        let animator = UIViewPropertyAnimator(
            duration: 0.30,
            timingParameters: UISpringTimingParameters(duration: 0.30, bounce: 0.0)
        )
        animator.addAnimations { [weak self] in
            self?.popupCardView.transform = .identity
        }
        animator.addCompletion { [weak self, weak animator] _ in
            guard let self, self.activeAnimator === animator else { return }
            self.activeAnimator = nil
        }
        activeAnimator = animator
        animator.startAnimation()
    }

    private func isVerticalScrollCandidate(_ scrollView: UIScrollView) -> Bool {
        guard scrollView.isScrollEnabled, !scrollView.isHidden, scrollView.alpha > 0.01,
            scrollView.isUserInteractionEnabled
        else { return false }
        var ancestor: UIView? = scrollView.superview
        while let current = ancestor, current !== cardSurfaceView {
            if current.isHidden || current.alpha <= 0.01 || !current.isUserInteractionEnabled {
                return false
            }
            ancestor = current.superview
        }
        let isHorizontallyScrollable = scrollView.contentSize.width > scrollView.bounds.width + 1
        let isVerticallyScrollable =
            scrollView.contentSize.height + scrollView.adjustedContentInset.top
                + scrollView.adjustedContentInset.bottom > scrollView.bounds.height - 1
            || scrollView.alwaysBounceVertical
        if isHorizontallyScrollable && !isVerticallyScrollable {
            return false
        }
        return isVerticallyScrollable || !isHorizontallyScrollable
    }

    private func findVerticalScrollView(at pointInCard: CGPoint) -> UIScrollView? {
        if let hitView = cardSurfaceView.hitTest(pointInCard, with: nil) {
            var current: UIView? = hitView
            while let view = current, view !== cardSurfaceView {
                if let scrollView = view as? UIScrollView, isVerticalScrollCandidate(scrollView) {
                    return scrollView
                }
                current = view.superview
            }
        }
        var stack = cardSurfaceView.subviews
        while let view = stack.popLast() {
            guard !view.isHidden, view.alpha > 0.01, view.isUserInteractionEnabled else { continue }
            if let scrollView = view as? UIScrollView,
                isVerticalScrollCandidate(scrollView),
                scrollView.bounds.width > 1, scrollView.bounds.height > 1
            {
                let rectInCard = scrollView.convert(scrollView.bounds, to: cardSurfaceView)
                if rectInCard.contains(pointInCard) {
                    return scrollView
                }
            }
            stack.append(contentsOf: view.subviews)
        }
        return nil
    }

    // MARK: - UIGestureRecognizerDelegate

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard hasActivePopup else { return false }
        if gestureRecognizer === horizontalEdgePanGestureRecognizer {
            let canHandleNestedDialog = embeddedNavigationState?.isShowingDialog == true
            let canHandleSplitRootDismiss = resolvedGeometry.allowsHorizontalSwipeDismissAtRoot
            guard canHandleNestedDialog || canHandleSplitRootDismiss else { return false }
            let location = touch.location(in: popupCardView)
            return location.x >= 0 && location.x <= CommentPanelDismissPolicy.leadingEdgeThreshold
        }
        return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard hasActivePopup else { return false }

        if gestureRecognizer === horizontalEdgePanGestureRecognizer {
            let canHandleNestedDialog = embeddedNavigationState?.isShowingDialog == true
            let canHandleSplitRootDismiss = resolvedGeometry.allowsHorizontalSwipeDismissAtRoot
            guard canHandleNestedDialog || canHandleSplitRootDismiss else { return false }
            let location = horizontalEdgePanGestureRecognizer.location(in: popupCardView)
            guard location.x >= 0, location.x <= CommentPanelDismissPolicy.leadingEdgeThreshold else { return false }
            let velocity = horizontalEdgePanGestureRecognizer.velocity(in: clipContainerView)
            return velocity.x > 0 && velocity.x > abs(velocity.y) * 1.15
        }

        if gestureRecognizer === verticalDismissPanGestureRecognizer {
            let velocity = verticalDismissPanGestureRecognizer.velocity(in: clipContainerView)
            guard abs(velocity.y) > abs(velocity.x) * 1.15 else { return false }
            // Allow beginning on any vertical drag inside the popup so continuous
            // scroll-to-top pull-down seamlessly hands off to moving the entire card.
            return true
        }

        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard gestureRecognizer === verticalDismissPanGestureRecognizer else { return false }
        let location = verticalDismissPanGestureRecognizer.location(in: popupCardView)
        guard location.y > CommentEmbeddedHeaderMetrics.totalHeaderHeight else { return false }
        if let scrollView = otherGestureRecognizer.view as? UIScrollView,
            otherGestureRecognizer === scrollView.panGestureRecognizer,
            scrollView.isDescendant(of: cardSurfaceView)
        {
            if let tracked = verticalDragTrackedScrollView {
                return scrollView === tracked
            }
            return isVerticalScrollCandidate(scrollView)
        }
        // Allow SwiftUI's internal hosting gesture recognizers inside cardSurfaceView
        // to coexist so they never starve verticalDismissPanGestureRecognizer.
        if let otherView = otherGestureRecognizer.view,
            otherView.isDescendant(of: cardSurfaceView),
            !(otherGestureRecognizer is UIPanGestureRecognizer),
            !(otherGestureRecognizer is UIScreenEdgePanGestureRecognizer)
        {
            return true
        }
        return false
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard gestureRecognizer === verticalDismissPanGestureRecognizer else { return false }
        if otherGestureRecognizer is UIScreenEdgePanGestureRecognizer {
            return true
        }
        if let navPop = navigationController?.interactivePopGestureRecognizer, otherGestureRecognizer === navPop {
            return true
        }
        return false
    }
}
