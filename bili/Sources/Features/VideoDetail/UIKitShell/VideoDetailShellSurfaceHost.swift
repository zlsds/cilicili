import AVFoundation
import AVKit
import Combine
import SwiftUI
import UIKit

extension UIView {
    fileprivate func pinEdges(to parent: UIView) {
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: parent.leadingAnchor),
            trailingAnchor.constraint(equalTo: parent.trailingAnchor), topAnchor.constraint(equalTo: parent.topAnchor),
            bottomAnchor.constraint(equalTo: parent.bottomAnchor),
        ])
    }
    fileprivate func applyReclaimedPlayerBounds(_ parentBounds: CGRect) {
        // Clearing existing animations is separate from suppressing new implicit actions.
        // These picture wrappers retain their model transform (e.g. portrait feed lift).
        layer.removeAllAnimations()
        bounds = CGRect(origin: .zero, size: parentBounds.size)
        center = CGPoint(x: parentBounds.midX, y: parentBounds.midY)
        setNeedsLayout()
    }
    fileprivate func removeLayerAnimationsRecursively() {
        layer.removeAllAnimations()
        subviews.forEach { $0.removeLayerAnimationsRecursively() }
    }
}

@MainActor final class DirectUIKitPlayerSurfaceHostView: UIView {
    private var viewModel: PlayerStateViewModel
    private var isPictureInPictureEnabled, allowsAutomaticPictureInPictureFromInline, prefersNativePlaybackSurface: Bool
    private var showsNativePlaybackControls, showsNativePlaybackSpeeds, enablesNativeSurfaceGestures: Bool
    private var nativeAllowsPictureInPicturePlayback: Bool?
    private let surfaceView = VideoSurfaceContainerView()
    private weak var cachedMetalHostView: MPVMetalHostView?
    private var isInteractiveMetalResizeDeferred = false
    private var hasBoundSurface = false
    private var isTornDown = false
    private let allowsAutomaticPlaybackActivation: (PlayerStateViewModel) -> Bool
    var nativePlayerViewController: NativeFullScreenPlayerViewController { surfaceView.nativePlayerViewController }
    init(
        viewModel: PlayerStateViewModel, isPictureInPictureEnabled: Bool,
        allowsAutomaticPictureInPictureFromInline: Bool = true,
        prefersNativePlaybackSurface: Bool = NativePlaybackControlsExperiment.stored(),
        showsNativePlaybackControls: Bool = NativePlaybackControlsExperiment.usesSystemPlaybackControlsUI(),
        showsNativePlaybackSpeeds: Bool = NativePlaybackControlsExperiment.storedSpeedsEnabled(),
        enablesNativeSurfaceGestures: Bool = NativePlaybackControlsExperiment.usesNativeSurfaceGestureController(),
        nativeAllowsPictureInPicturePlayback: Bool? = nil, bindsSurfaceImmediately: Bool = true,
        allowsAutomaticPlaybackActivation: @escaping (PlayerStateViewModel) -> Bool = { _ in true }
    ) {
        self.viewModel = viewModel
        self.isPictureInPictureEnabled = isPictureInPictureEnabled
        self.allowsAutomaticPictureInPictureFromInline = allowsAutomaticPictureInPictureFromInline
        self.prefersNativePlaybackSurface = prefersNativePlaybackSurface
        self.showsNativePlaybackControls = showsNativePlaybackControls
        self.showsNativePlaybackSpeeds = showsNativePlaybackSpeeds
        self.enablesNativeSurfaceGestures = enablesNativeSurfaceGestures
        self.nativeAllowsPictureInPicturePlayback = nativeAllowsPictureInPicturePlayback
        self.allowsAutomaticPlaybackActivation = allowsAutomaticPlaybackActivation
        super.init(frame: .zero)
        overrideUserInterfaceStyle = .dark
        backgroundColor = .black
        isUserInteractionEnabled = false
        surfaceView.overrideUserInterfaceStyle = .dark
        surfaceView.backgroundColor = .black
        surfaceView.disablesImplicitLayoutAnimations = true
        surfaceView.configureSurfaceHandoff(usesLiveSurfaceDuringLayoutTransition: true, isLayoutTransitioning: true)
        addSubview(surfaceView)
        surfaceView.pinEdges(to: self)
        if bindsSurfaceImmediately { bindSurface(to: viewModel, startsPlayback: false) }
    }
    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func bindInitialSurfaceIfNeeded() {
        guard !isTornDown, !hasBoundSurface else { return }
        bindSurface(to: viewModel, startsPlayback: false)
    }
    func setPlayerViewModel(_ playerViewModel: PlayerStateViewModel) {
        guard !isTornDown, viewModel !== playerViewModel else { return }
        viewModel.detachSurface(surfaceView, preservesReadinessDuringSurfaceHandoff: viewModel.hasPresentedPlayback)
        viewModel = playerViewModel
        bindSurface(to: playerViewModel, startsPlayback: playerViewModel.wantsAutoplay)
    }
    func setPictureInPictureEnabled(_ isEnabled: Bool, allowsAutomaticInline: Bool? = nil) {
        guard !isTornDown else { return }
        isPictureInPictureEnabled = isEnabled
        if let allowsAutomaticInline {
            allowsAutomaticPictureInPictureFromInline = allowsAutomaticInline
            surfaceView.setAutomaticPictureInPictureFromInlineAllowed(allowsAutomaticInline)
            viewModel.setAutomaticPictureInPictureFromInlineAllowed(allowsAutomaticInline)
        }
        surfaceView.setPictureInPictureEnabled(isEnabled)
        viewModel.setPictureInPictureEnabled(isEnabled)
    }
    func setNativePlaybackControlsOptions(
        prefersNativePlaybackSurface: Bool = NativePlaybackControlsExperiment.stored(), showsPlaybackControls: Bool,
        showsPlaybackSpeeds: Bool, enablesNativeSurfaceGestures: Bool, allowsPictureInPicturePlayback: Bool?
    ) {
        guard !isTornDown else { return }
        let surfacePreferenceChanged =
            self.prefersNativePlaybackSurface != prefersNativePlaybackSurface
            || surfaceView.prefersNativePlaybackControls != prefersNativePlaybackSurface
        self.prefersNativePlaybackSurface = prefersNativePlaybackSurface
        showsNativePlaybackControls = showsPlaybackControls
        showsNativePlaybackSpeeds = showsPlaybackSpeeds
        self.enablesNativeSurfaceGestures = enablesNativeSurfaceGestures
        nativeAllowsPictureInPicturePlayback = allowsPictureInPicturePlayback
        applySurfaceControlFlags()
        if surfacePreferenceChanged {
            surfaceView.setPlayerViewModel(viewModel, prefersNativePlaybackControls: prefersNativePlaybackSurface)
            viewModel.attachSurface(
                surfaceView, prefersNativePlaybackControls: prefersNativePlaybackSurface,
                preservesReadinessDuringSurfaceHandoff: true)
            surfaceView.setNeedsLayout()
            surfaceView.invalidateVideoLayout()
        }
        viewModel.setPictureInPictureEnabled(isPictureInPictureEnabled)
    }
    func setVideoGravity(_ gravity: AVLayerVideoGravity) {
        guard !isTornDown else { return }
        viewModel.setVideoGravity(gravity)
    }
    func applyReclaimedPictureGeometry(in contentBounds: CGRect) {
        guard !isTornDown else { return }
        applyReclaimedPlayerBounds(contentBounds)
        surfaceView.applyReclaimedPlayerBounds(bounds)
    }
    func setInteractiveMetalResizeDeferred(_ deferred: Bool) {
        guard !isTornDown, isInteractiveMetalResizeDeferred != deferred else { return }
        isInteractiveMetalResizeDeferred = deferred
        if let metalHost = resolveMetalHostView() {
            metalHost.defersDrawableSizeReconfiguration = deferred
        }
    }
    private func resolveMetalHostView() -> MPVMetalHostView? {
        if let cached = cachedMetalHostView, cached.isDescendant(of: surfaceView) { return cached }
        func find(in view: UIView) -> MPVMetalHostView? {
            if let host = view as? MPVMetalHostView { return host }
            for subview in view.subviews {
                if let found = find(in: subview) { return found }
            }
            return nil
        }
        let found = find(in: surfaceView)
        cachedMetalHostView = found
        return found
    }
    func refreshLayoutImmediately() {
        guard !isTornDown else { return }
        setInteractiveMetalResizeDeferred(false)
        UIView.performWithoutAnimation {
            setNeedsLayout()
            layoutIfNeeded()
            surfaceView.configureBoundsRefresh(for: viewModel, synchronously: true)
            surfaceView.invalidateVideoLayout()
            viewModel.refreshSurfaceLayout()
            #if DEBUG
                surfaceView.reportVideoDetailGeometryIfCorrect()
            #endif
        }
    }
    func tearDown() {
        guard !isTornDown else { return }
        isTornDown = true
        cachedMetalHostView?.defersDrawableSizeReconfiguration = false
        cachedMetalHostView = nil
        isInteractiveMetalResizeDeferred = false
        surfaceView.detachPlayerSurface()
        surfaceView.removeFromSuperview()
    }
    private func applySurfaceControlFlags() {
        let prefersNative = prefersNativePlaybackSurface
        surfaceView.setNativeAllowsPictureInPicturePlayback(prefersNative ? nativeAllowsPictureInPicturePlayback : nil)
        surfaceView.setEnablesNativeSurfaceGestures(prefersNative && enablesNativeSurfaceGestures)
        surfaceView.setShowsSystemPlaybackControls(prefersNative && showsNativePlaybackControls)
        surfaceView.setShowsSystemPlaybackSpeeds(
            prefersNative && showsNativePlaybackControls && showsNativePlaybackSpeeds)
    }
    private func bindSurface(to playerViewModel: PlayerStateViewModel, startsPlayback: Bool) {
        hasBoundSurface = true
        let prefersNativeControls = prefersNativePlaybackSurface
        surfaceView.configureBoundsRefresh(for: playerViewModel, synchronously: true)
        surfaceView.setAutomaticPictureInPictureFromInlineAllowed(allowsAutomaticPictureInPictureFromInline)
        surfaceView.setPictureInPictureEnabled(isPictureInPictureEnabled)
        applySurfaceControlFlags()
        surfaceView.setPlayerViewModel(playerViewModel, prefersNativePlaybackControls: prefersNativeControls)
        playerViewModel.setAutomaticPictureInPictureFromInlineAllowed(allowsAutomaticPictureInPictureFromInline)
        playerViewModel.setPictureInPictureEnabled(isPictureInPictureEnabled)
        playerViewModel.attachSurface(
            surfaceView, prefersNativePlaybackControls: prefersNativeControls,
            preservesReadinessDuringSurfaceHandoff: surfaceView.isLiveSurfaceHandoffActive)
        playerViewModel.endSurfaceMigrationHold()
        InAppMiniPlayerCoordinator.shared.completeRestoreToDetail(for: playerViewModel)
        surfaceView.setNeedsLayout()
        surfaceView.invalidateVideoLayout()
        if startsPlayback, allowsAutomaticPlaybackActivation(playerViewModel) { playerViewModel.play() }
    }
}

@MainActor final class PlayerSurfaceController {
    typealias HostFactory = (PlayerStateViewModel) -> (any PlayerSurfaceHosting)?
    private weak var parentViewController: UIViewController?
    private weak var containerView: UIView?
    private let makeHost: HostFactory
    private var host: (any PlayerSurfaceHosting)?
    private var playbackSessionCancellable: AnyCancellable?
    private var playbackSessionID, activePlayerID: ObjectIdentifier?
    private var latestLayout, appliedLayout: PlayerSurfaceLayout?
    private var rotationChromePrewarmCancellable: AnyCancellable?
    private var rotationChromePrewarmedPlayerID: ObjectIdentifier?
    private var isLockedForMiniPlayerTransfer = false
    var onActivePlayerChange: ((PlayerStateViewModel?) -> Void)?
    var isRotationChromePrewarmed: Bool { host?.isRotationChromePrewarmed ?? false }
    init(
        parentViewController: UIViewController, containerView: UIView, makeHost: @escaping HostFactory,
        onActivePlayerChange: ((PlayerStateViewModel?) -> Void)? = nil
    ) {
        self.parentViewController = parentViewController
        self.containerView = containerView
        self.makeHost = makeHost
        self.onActivePlayerChange = onActivePlayerChange
    }
    func releaseHost() -> (any PlayerSurfaceHosting)? {
        cancelRotationChromePrewarm()
        rotationChromePrewarmedPlayerID = nil
        unbindPlaybackSession()
        activePlayerID = nil
        latestLayout = nil
        appliedLayout = nil
        defer { host = nil }
        return host
    }
    func tearDownAndReleaseHost(lockForTransfer: Bool = false) {
        if lockForTransfer { isLockedForMiniPlayerTransfer = true }
        guard let releasedHost = releaseHost() else { return }
        releasedHost.tearDown()
        releasedHost.surfaceView.removeFromSuperview()
    }
    func bind(_ playerViewModel: PlayerStateViewModel, layout: PlayerSurfaceLayout) {
        guard !isLockedForMiniPlayerTransfer else { return }
        unbindPlaybackSession()
        latestLayout = layout
        bindActivePlayer(playerViewModel, layout: layout)
    }
    func bind(to playbackSession: PlaybackSession, layout: PlayerSurfaceLayout) {
        guard !isLockedForMiniPlayerTransfer else { return }
        latestLayout = layout
        let nextSessionID = ObjectIdentifier(playbackSession)
        guard playbackSessionID != nextSessionID else {
            receiveActivePlayer(playbackSession.activePlayer, from: nextSessionID)
            updateLayout(layout)
            return
        }
        unbindPlaybackSession()
        playbackSessionID = nextSessionID
        playbackSessionCancellable = playbackSession.$activePlayer.receive(on: RunLoop.main).sink {
            [weak self] playerViewModel in self?.receiveActivePlayer(playerViewModel, from: nextSessionID)
        }
        receiveActivePlayer(playbackSession.activePlayer, from: nextSessionID)
    }
    func unbindPlaybackSession() {
        playbackSessionCancellable = nil
        playbackSessionID = nil
    }
    func updateLayout(_ layout: PlayerSurfaceLayout) {
        latestLayout = layout
        guard let host else { return }
        let previousLayout = appliedLayout
        if previousLayout == nil || previousLayout!.frame != layout.frame { host.surfaceView.frame = layout.frame }
        if previousLayout == nil || previousLayout!.videoAspectRatio != layout.videoAspectRatio {
            host.setVideoAspectRatio(layout.videoAspectRatio)
        }
        if previousLayout == nil || previousLayout!.videoGravity != layout.videoGravity {
            host.setVideoGravity(layout.videoGravity)
        }
        if !layout.isTransitioning,
            previousLayout == nil || previousLayout!.usesLandscapeChrome != layout.usesLandscapeChrome
                || previousLayout!.isTransitioning
        {
            host.setLandscape(layout.usesLandscapeChrome)
        }
        if !layout.isTransitioning,
            previousLayout == nil || previousLayout!.usesPortraitFullscreen != layout.usesPortraitFullscreen
                || previousLayout!.isTransitioning
        {
            host.setPortraitFullscreen(layout.usesPortraitFullscreen)
        }
        appliedLayout = layout
    }
    func setVideoAspectRatio(_ aspectRatio: CGFloat) {
        latestLayout?.videoAspectRatio = aspectRatio
        appliedLayout?.videoAspectRatio = aspectRatio
        host?.setVideoAspectRatio(aspectRatio)
    }
    func setLandscape(_ landscape: Bool) {
        latestLayout?.usesLandscapeChrome = landscape
        appliedLayout?.usesLandscapeChrome = landscape
        host?.setLandscape(landscape)
    }
    func setPortraitFullscreen(_ active: Bool) {
        latestLayout?.usesPortraitFullscreen = active
        appliedLayout?.usesPortraitFullscreen = active
        host?.setPortraitFullscreen(active)
    }
    func setBareSurfaceTransitionActive(_ active: Bool, retainsChromeTree: Bool) {
        host?.setBareSurfaceTransitionActive(active, retainsChromeTree: retainsChromeTree)
    }
    func requestPlaybackControlsHideForRotation() {
        host?.requestPlaybackControlsHideForRotation()
    }
    func cancelRotationChromePrewarm() {
        rotationChromePrewarmCancellable = nil
        host?.cancelRotationChromePrewarm()
    }
    func refreshLayoutImmediately() { host?.refreshLayoutImmediately() }
    private func receiveActivePlayer(_ playerViewModel: PlayerStateViewModel?, from sessionID: ObjectIdentifier) {
        guard !isLockedForMiniPlayerTransfer, playbackSessionID == sessionID else { return }
        guard let playerViewModel else {
            updateActivePlayer(nil)
            return
        }
        guard let layout = latestLayout else { return }
        bindActivePlayer(playerViewModel, layout: layout)
    }
    private func bindActivePlayer(_ playerViewModel: PlayerStateViewModel, layout: PlayerSurfaceLayout) {
        guard !isLockedForMiniPlayerTransfer else { return }
        let isNewPlayer = updateActivePlayer(playerViewModel)
        if let host {
            host.setPlayerViewModel(playerViewModel)
            updateLayout(layout)
            scheduleRotationChromePrewarm(for: playerViewModel)
            return
        }
        guard let parentViewController, let containerView, let host = makeHost(playerViewModel) else { return }
        host.attach(to: parentViewController)
        host.surfaceView.frame = containerView.bounds
        containerView.insertSubview(host.surfaceView, at: 0)
        self.host = host
        appliedLayout = nil
        updateLayout(layout)
        scheduleRotationChromePrewarm(for: playerViewModel)
        if isNewPlayer, playerViewModel.wantsAutoplay { playerViewModel.play() }
    }
    @discardableResult private func updateActivePlayer(_ playerViewModel: PlayerStateViewModel?) -> Bool {
        let nextPlayerID = playerViewModel.map(ObjectIdentifier.init)
        guard activePlayerID != nextPlayerID else { return false }
        activePlayerID = nextPlayerID
        onActivePlayerChange?(playerViewModel)
        return true
    }
    private func scheduleRotationChromePrewarm(for playerViewModel: PlayerStateViewModel) {
        let playerID = ObjectIdentifier(playerViewModel)
        guard rotationChromePrewarmedPlayerID != playerID else { return }
        rotationChromePrewarmedPlayerID = playerID
        rotationChromePrewarmCancellable = playerViewModel.hasPresentedPlaybackPublisher.removeDuplicates().filter { $0 }
            .prefix(1).receive(on: RunLoop.main).sink { [weak self, weak playerViewModel] _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    guard let self, let playerViewModel, self.activePlayerID == ObjectIdentifier(playerViewModel),
                        self.host?.isRotationChromePrewarmed != true
                    else {
                        return
                    }
                    self.host?.prewarmRotationChrome()
                }
            }
    }
}

@MainActor struct VideoDetailShellSurfaceRepresentable: UIViewRepresentable {
    @Environment(\.videoDetailSplitColumnOverlay) private var chapterInlineHost
    let playerViewModel: PlayerStateViewModel
    let detailViewModel: VideoDetailViewModel
    let dependencies: AppDependencies
    let runtimeSettings: VideoDetailRuntimeSettingsStore
    let rotationCoordinator: PlaybackRotationCoordinator
    let videoAspectRatio: CGFloat
    let danmakuCanvasSize: CGSize?
    let isBareSurfaceTransitionActive, retainsChromeDuringBareSurfaceTransition, isCollapsedChromeActive: Bool
    var pageColorScheme: ColorScheme = .dark
    var allowsInlineChapters = false
    var sheetDriver: VideoDetailContentSheetDriver? = nil
    var onSurfaceHostChanged: ((VideoDetailShellSurfaceHost?) -> Void)? = nil
    let onShowMoreControls: (@escaping () -> Void) -> Void
    let onDismissMoreControls: () -> Void
    let onRequestFullscreen: () -> Void
    let onExitFullscreen: () -> Void
    var onOpenFullscreenComments: (() -> Void)? = nil
    let onToggleDanmaku: () -> Void
    let onShowDanmakuSettings: () -> Void
    var onOpenDanmakuComposer: () -> Void = {}
    var onNavigateBack: (() -> Void)? = nil
    var onReturnToOrigin: (() -> Void)? = nil
    var onMinimizeToInAppMiniPlayer: (() -> Void)? = nil
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> VideoDetailShellSurfaceHost {
        let host = VideoDetailShellSurfaceHost(
            playerViewModel: playerViewModel, detailViewModel: detailViewModel, dependencies: dependencies,
            runtimeSettings: runtimeSettings, rotationCoordinator: rotationCoordinator,
            onShowMoreControls: onShowMoreControls, onDismissMoreControls: onDismissMoreControls,
            onRequestFullscreen: onRequestFullscreen, onExitFullscreen: onExitFullscreen,
            onOpenFullscreenComments: onOpenFullscreenComments,
            onToggleDanmaku: onToggleDanmaku, onShowDanmakuSettings: onShowDanmakuSettings,
            onOpenDanmakuComposer: onOpenDanmakuComposer,
            onNavigateBack: onNavigateBack, onReturnToOrigin: onReturnToOrigin,
            onMinimizeToInAppMiniPlayer: onMinimizeToInAppMiniPlayer)
        host.setPageColorScheme(pageColorScheme)
        host.bindChapterInlineHost(chapterInlineHost, isAllowed: allowsInlineChapters)
        guard !detailViewModel.isSurfaceBindingSuppressedForExit else { return host }
        host.attachSheetDriver(sheetDriver)
        host.setDanmakuCanvasSize(danmakuCanvasSize)
        context.coordinator.configure(host: host, playerViewModel: playerViewModel)
        context.coordinator.attachIfPossible(to: host)
        onSurfaceHostChanged?(host)
        return host
    }
    func updateUIView(_ uiView: VideoDetailShellSurfaceHost, context: Context) {
        uiView.setPageColorScheme(pageColorScheme)
        uiView.bindChapterInlineHost(chapterInlineHost, isAllowed: allowsInlineChapters)
        onSurfaceHostChanged?(uiView)
        guard !uiView.isTornDown, !detailViewModel.isSurfaceBindingSuppressedForExit else {
            uiView.attachSheetDriver(nil)
            context.coordinator.dismantle()
            return
        }
        uiView.ensurePlayerSurfaceBoundIfAllowed()
        uiView.attachSheetDriver(sheetDriver)
        let coordinator = context.coordinator
        coordinator.configure(host: uiView, playerViewModel: playerViewModel)
        coordinator.scheduleConfigurationIfNeeded(
            playerViewModel: playerViewModel, videoAspectRatio: videoAspectRatio, danmakuCanvasSize: danmakuCanvasSize,
            isCollapsedChromeActive: isCollapsedChromeActive,
            isBareSurfaceTransitionActive: isBareSurfaceTransitionActive,
            retainsChromeDuringBareSurfaceTransition: retainsChromeDuringBareSurfaceTransition)
        coordinator.attachIfPossible(to: uiView)
    }
    static func dismantleUIView(_ uiView: VideoDetailShellSurfaceHost, coordinator: Coordinator) {
        uiView.onSurfaceHostDismantled?()
        uiView.attachSheetDriver(nil)
        uiView.prepareForMiniPlayerExitIfDismantled()
        coordinator.dismantle()
        uiView.tearDown()
    }
    @MainActor final class Coordinator {
        private weak var host: VideoDetailShellSurfaceHost?
        private weak var observedPlayer: PlayerStateViewModel?
        private weak var configuredPlayer: PlayerStateViewModel?
        private var configuredAspectRatio: CGFloat?
        private var configuredDanmakuCanvasSize: CGSize?
        private var configuredCollapsedChrome, configuredBareSurface, configuredRetainsChrome: Bool?
        private var playerCancellable: AnyCancellable?
        private var attachmentRetry: Task<Void, Never>?
        private var prewarmWorkItem: DispatchWorkItem?
        private var prewarmGeneration = 0
        private var isAttached = false
        private var isPrewarmScheduled = false
        private var isConfigurationUpdateScheduled = false
        func configure(host: VideoDetailShellSurfaceHost, playerViewModel: PlayerStateViewModel) {
            guard !host.isSurfaceBindingSuppressedForExit else {
                dismantle()
                return
            }
            let hostChanged = self.host !== host
            if hostChanged {
                isAttached = false
                cancelScheduledPrewarm()
                isPrewarmScheduled = false
            }
            self.host = host
            guard observedPlayer !== playerViewModel else {
                if hostChanged, playerViewModel.hasPresentedPlayback { schedulePrewarm(for: playerViewModel, on: host) }
                return
            }
            cancelScheduledPrewarm()
            playerCancellable = nil
            observedPlayer = playerViewModel
            isPrewarmScheduled = false
            playerCancellable = playerViewModel.hasPresentedPlaybackPublisher.removeDuplicates().filter { $0 }.prefix(1).sink {
                [weak self] _ in
                guard let self, let host = self.host else { return }
                self.schedulePrewarm(for: playerViewModel, on: host)
            }
        }
        func scheduleConfigurationIfNeeded(
            playerViewModel: PlayerStateViewModel, videoAspectRatio: CGFloat, danmakuCanvasSize: CGSize?,
            isCollapsedChromeActive: Bool, isBareSurfaceTransitionActive: Bool,
            retainsChromeDuringBareSurfaceTransition: Bool
        ) {
            if let host {
                if isBareSurfaceTransitionActive, isPrewarmScheduled, !host.isRotationChromePrewarmed {
                    cancelScheduledPrewarm()
                    isPrewarmScheduled = false
                } else if !isBareSurfaceTransitionActive, !isPrewarmScheduled, !host.isRotationChromePrewarmed,
                    playerViewModel.hasPresentedPlayback
                {
                    schedulePrewarm(for: playerViewModel, on: host)
                }
            }
            let changed =
                configuredPlayer !== playerViewModel || configuredAspectRatio != videoAspectRatio
                || configuredDanmakuCanvasSize != danmakuCanvasSize
                || configuredCollapsedChrome != isCollapsedChromeActive
                || configuredBareSurface != isBareSurfaceTransitionActive
                || configuredRetainsChrome != retainsChromeDuringBareSurfaceTransition
            guard changed else { return }
            configuredPlayer = playerViewModel
            configuredAspectRatio = videoAspectRatio
            configuredDanmakuCanvasSize = danmakuCanvasSize
            configuredCollapsedChrome = isCollapsedChromeActive
            configuredBareSurface = isBareSurfaceTransitionActive
            configuredRetainsChrome = retainsChromeDuringBareSurfaceTransition
            guard !isConfigurationUpdateScheduled else { return }
            isConfigurationUpdateScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self, let host = self.host, let playerViewModel = self.configuredPlayer, !host.isTornDown,
                    !host.isSurfaceBindingSuppressedForExit
                else {
                    self?.isConfigurationUpdateScheduled = false
                    return
                }
                host.setPlayerViewModel(playerViewModel)
                host.setDanmakuCanvasSize(self.configuredDanmakuCanvasSize)
                if let videoAspectRatio = self.configuredAspectRatio { host.setVideoAspectRatio(videoAspectRatio) }
                if let isCollapsedChromeActive = self.configuredCollapsedChrome {
                    host.setCollapsedChromeActive(isCollapsedChromeActive)
                }
                if let isBareSurfaceTransitionActive = self.configuredBareSurface {
                    host.setBareSurfaceTransitionActive(
                        isBareSurfaceTransitionActive, retainsChromeTree: self.configuredRetainsChrome ?? false)
                    if isBareSurfaceTransitionActive { host.cancelRotationChromePrewarm() }
                }
                self.isConfigurationUpdateScheduled = false
            }
        }
        func attachIfPossible(to host: VideoDetailShellSurfaceHost) {
            guard !isAttached, !host.isSurfaceBindingSuppressedForExit else { return }
            guard let parent = nearestViewController(from: host) else {
                scheduleAttachmentRetry(for: host)
                return
            }
            cancelAttachmentRetry()
            host.attach(to: parent)
            isAttached = true
        }
        func cancelAttachmentRetry() {
            attachmentRetry?.cancel()
            attachmentRetry = nil
        }
        func dismantle() {
            cancelAttachmentRetry()
            cancelScheduledPrewarm()
            playerCancellable = nil
            observedPlayer = nil
            configuredPlayer = nil
            configuredAspectRatio = nil
            configuredDanmakuCanvasSize = nil
            configuredCollapsedChrome = nil
            configuredBareSurface = nil
            configuredRetainsChrome = nil
            isConfigurationUpdateScheduled = false
            host = nil
            isAttached = false
        }
        private func schedulePrewarm(for playerViewModel: PlayerStateViewModel, on host: VideoDetailShellSurfaceHost) {
            guard !isPrewarmScheduled else { return }
            isPrewarmScheduled = true
            prewarmGeneration &+= 1
            let generation = prewarmGeneration
            let workItem = DispatchWorkItem { [weak self, weak host, weak playerViewModel] in
                guard let self, let host, let playerViewModel, !host.isSurfaceBindingSuppressedForExit,
                    self.prewarmGeneration == generation, self.host === host, self.observedPlayer === playerViewModel
                else { return }
                self.prewarmWorkItem = nil
                host.prewarmRotationChrome()
            }
            prewarmWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: workItem)
        }
        private func cancelScheduledPrewarm() {
            prewarmGeneration &+= 1
            prewarmWorkItem?.cancel()
            prewarmWorkItem = nil
        }
        private func scheduleAttachmentRetry(for host: VideoDetailShellSurfaceHost) {
            guard attachmentRetry == nil else { return }
            attachmentRetry = Task { @MainActor [weak self, weak host] in
                for _ in 0..<8 {
                    guard !Task.isCancelled else { return }
                    try? await Task.sleep(for: .milliseconds(16))
                    guard let self, let host, !Task.isCancelled, !host.isSurfaceBindingSuppressedForExit else { return }
                    if self.nearestViewController(from: host) != nil {
                        self.attachmentRetry = nil
                        self.attachIfPossible(to: host)
                        return
                    }
                }
                self?.attachmentRetry = nil
            }
        }
        private func nearestViewController(from view: UIView) -> UIViewController? {
            var responder: UIResponder? = view
            while let current = responder {
                if let viewController = current as? UIViewController { return viewController }
                responder = current.next
            }
            return nil
        }
    }
}

@MainActor final class VideoDetailShellSurfaceHost: UIView, VideoDetailPausedHeaderSyncing {
    @MainActor final class State: ObservableObject {
        @Published var isBareSurfaceTransitionActive = false
        @Published var isFullscreenStageLoaned = false
        @Published var retainsChromeDuringBareSurfaceTransition = false
        @Published var isCollapsedChromeActive = false
        @Published var playbackControlsHideRequestGeneration = 0
        @Published var playbackControlsRevealRequestGeneration = 0
        @Published var playerViewModel: PlayerStateViewModel
        @Published var videoAspectRatio: CGFloat = 16.0 / 9.0
        @Published var danmakuCanvasSize: CGSize?
        /// The actual hosted canvas survives stage loan/reclaim. Its window,
        /// not the app's currently key window, owns fullscreen safe insets.
        weak var controlCanvasView: UIView?
        @Published var pageColorScheme: ColorScheme?
        weak var chapterInlineHost: VideoDetailSplitColumnOverlayController?
        @Published var allowsInlineChapters = false
        init(playerViewModel: PlayerStateViewModel) { self.playerViewModel = playerViewModel }
        func setBareSurfaceTransitionActive(_ active: Bool, retainsChromeTree: Bool) {
            if active {
                retainsChromeDuringBareSurfaceTransition = retainsChromeTree
                isBareSurfaceTransitionActive = true
            } else {
                isBareSurfaceTransitionActive = false
                retainsChromeDuringBareSurfaceTransition = false
            }
        }
        func requestPlaybackControlsHideForRotation() { playbackControlsHideRequestGeneration &+= 1 }
        #if DEBUG
            func requestPlaybackControlsRevealForTesting() { playbackControlsRevealRequestGeneration &+= 1 }
        #endif
    }
    private let state: State
    private let playbackControlsVisibility = PlayerPlaybackControlsVisibilityModel()
    private weak var detailViewModel: VideoDetailViewModel?
    private let overlayState: VideoDetailShellOverlayState
    private let experimentState: VideoDetailPerformanceExperimentState
    private let libraryStore: LibraryStore
    private let rotationCoordinator: PlaybackRotationCoordinator
    private let onShowMoreControls: (@escaping () -> Void) -> Void
    private let onRequestFullscreen: () -> Void
    private let onExitFullscreen: () -> Void
    private let onToggleDanmaku: () -> Void
    private let onShowDanmakuSettings: () -> Void
    private let onOpenDanmakuComposer: () -> Void
    private let playerClipContainerView = UIView()
    private let playerContentContainerView = UIView()
    private let playerFadeCoverView = UIView()
    private var pageColorScheme: ColorScheme?
    private weak var sheetDriver: VideoDetailContentSheetDriver?
    private var pausedHeaderSlideOffset: CGFloat = 0
    private var pausedCollapsedHeaderRatio: CGFloat = 0
    private var interactivePlayingVisibleHeight: CGFloat?
    private var isInteractivePlayingResizeActive = false
    private var interactivePlayingResizeOverlayAlpha: CGFloat = 1
    var pausedHeaderClipContainerForTesting: UIView { playerClipContainerView }
    var pausedHeaderContentContainerForTesting: UIView { playerContentContainerView }
    var pausedHeaderFadeCoverForTesting: UIView { playerFadeCoverView }
    private let surfaceHostView: DirectUIKitPlayerSurfaceHostView
    private let playbackTransitionImageView = UIImageView()
    private var nativeOptionsButton, nativeSendDanmakuButton, nativeQualityButton: UIButton?
    private var nativeOptionsContainerView: UIView?
    private var nativeControlsGlassGroup: NativeControlsGlassGroup?
    private var nativeOptionsBottomConstraint, nativeOptionsTrailingConstraint: NSLayoutConstraint?
    private var nativeInlineExitFullscreenButton: UIButton?
    private var nativeInlineFullscreenButtonShowsExitIcon: Bool?
    private var nativeInlineExitCenterXConstraint, nativeInlineExitCenterYConstraint: NSLayoutConstraint?
    private weak var suppressedNativeFullscreenButton: UIView?
    private var lastSyncedNativeControlsAlpha: CGFloat = 0
    private var lastSyncedNativeControlsInteractive = false
    private struct NativeOptionsLayoutCacheKey: Equatable {
        let bounds: CGSize
        let safeAreaInsets: UIEdgeInsets
        let isFullScreenGroup: Bool
        let controlsVisible: Bool
    }
    private weak var cachedNativeBottomProgressBar: UIView?
    private weak var cachedNativeBottomProgressBarPlayerVC: AVPlayerViewController?
    private weak var cachedNativeBottomProgressBarWindow: UIWindow?
    private weak var cachedNativeFullscreenButton: UIView?
    private weak var cachedNativeFullscreenButtonPlayerVC: AVPlayerViewController?
    private weak var cachedNativeFullscreenButtonWindow: UIWindow?
    private var lastNativeOptionsLayoutKey: NativeOptionsLayoutCacheKey?
    private var nativeControlsVisibilitySynchronizer: NativeControlsVisibilitySynchronizer?
    private var playbackTransitionIsVideoFrame = true
    private var videoGravity: AVLayerVideoGravity = .resizeAspect
    var currentVideoGravity: AVLayerVideoGravity { state.playerViewModel.videoAspectMode.videoGravity }
    var isScreenLocked: Bool { state.playerViewModel.isFullscreenScreenLocked }
    var currentVideoAspectRatio: CGFloat { state.videoAspectRatio }
    private(set) var isContentLoanedToFullscreenStage = false
    var onSurfaceHostDismantled: (() -> Void)?
    private let overlayHostingController: UIHostingController<AnyView>
    private let nativeDanmakuController = VideoDetailNativeDanmakuController()
    private var overlayOriginalParent: UIViewController?
    private var didBindPlayerSurface = false
    private var didInstallNativeSystemControlsAccessories = false
    private var nativeFullScreenPresentationCancellable: AnyCancellable?
    private var cancellables = Set<AnyCancellable>()
    private var rotationChromePrewarmGeneration = 0
    private var isRotationChromePrewarming = false
    private(set) var isRotationChromePrewarmed = false
    private(set) var isTornDown = false
    /// Portrait player paging (Issue #78); only installed on pages opened from the home portrait feed.
    private var portraitFeedPagingViews: PortraitFeedSurfacePagingViews?
    private var portraitFeedPagingOffset: CGFloat = 0
    private var lastLaidOutBounds = CGRect.null
    private var isTransitionChromeHidden = false
    private var portraitFeedPagingOverlayAlpha: CGFloat = 1
    private var portraitFeedPagingInitialOverlayAlpha: CGFloat = 1
    private var portraitFeedPagingOverlayFadeGeneration: UInt64 = 0
    private var cachedNeighborLift: CGFloat = 0
    private var cachedNeighborBaseY: CGFloat = 0
    private var cachedNeighborDirection: PortraitFeedDirection?
    private weak var cachedNeighborImage: UIImage?
    private var isPortraitFeedPagingInteractive = false
    private var isCommittingPortraitFeedLiveStandbyHandoff = false
    private var committingPortraitFeedLiveStandbyVideo: VideoItem?
    private var liveStandbyHandoffCancellables = Set<AnyCancellable>()
    private var referenceStandbyVisualWait:Task<Void,Never>?
    var isTransferredToSystemMiniPlayer: Bool { detailViewModel?.didTransferToSystemMiniPlayer == true }
    var isSurfaceBindingSuppressedForExit: Bool { detailViewModel?.isSurfaceBindingSuppressedForExit == true }
    private var canMutateBoundPlayer: Bool { !isTornDown && !isSurfaceBindingSuppressedForExit }
    #if DEBUG
        private var lastReportedDiagnosticOverlayBounds = CGRect.null
        var portraitFeedPagingViewsForTesting: PortraitFeedSurfacePagingViews? { portraitFeedPagingViews }
        var hasLiveStandbyHandoffInvalidationObserversForTesting: Bool { !liveStandbyHandoffCancellables.isEmpty }
    #endif
    init(
        playerViewModel: PlayerStateViewModel, detailViewModel: VideoDetailViewModel, dependencies: AppDependencies,
        runtimeSettings: VideoDetailRuntimeSettingsStore, rotationCoordinator: PlaybackRotationCoordinator,
        onShowMoreControls: @escaping (@escaping () -> Void) -> Void, onDismissMoreControls: @escaping () -> Void,
        onRequestFullscreen: @escaping () -> Void, onExitFullscreen: @escaping () -> Void,
        onOpenFullscreenComments: (() -> Void)? = nil,
        onToggleDanmaku: @escaping () -> Void, onShowDanmakuSettings: @escaping () -> Void,
        onOpenDanmakuComposer: @escaping () -> Void = {},
        onNavigateBack: (() -> Void)? = nil, onReturnToOrigin: (() -> Void)? = nil,
        onMinimizeToInAppMiniPlayer: (() -> Void)? = nil
    ) {
        #if DEBUG
            PlayerMetricsLog.signpostEvent("VideoDetailDirectSurfaceHost")
        #endif
        let state = State(playerViewModel: playerViewModel)
        let experimentState = VideoDetailPerformanceExperimentState(
            directUIKitSurfaceEnabled: true, narrowPlayerOverlayObservationEnabled: true)
        let overlayState = VideoDetailShellOverlayState(
            detailViewModel: detailViewModel, experimentState: experimentState)
        self.state = state
        self.detailViewModel = detailViewModel
        self.overlayState = overlayState
        self.experimentState = experimentState
        self.libraryStore = dependencies.libraryStore
        let bindsPlayerSurface = !detailViewModel.isSurfaceBindingSuppressedForExit
        self.didBindPlayerSurface = bindsPlayerSurface
        if bindsPlayerSurface {
            playerViewModel.setBackgroundPlaybackEnabled(dependencies.libraryStore.backgroundPlaybackEnabled)
            playerViewModel.setAutomaticPictureInPictureFromInlineAllowed(
                dependencies.libraryStore.pictureInPictureEnabled)
        }
        self.rotationCoordinator = rotationCoordinator
        self.onShowMoreControls = onShowMoreControls
        self.onRequestFullscreen = onRequestFullscreen
        self.onExitFullscreen = onExitFullscreen
        self.onToggleDanmaku = onToggleDanmaku
        self.onShowDanmakuSettings = onShowDanmakuSettings
        self.onOpenDanmakuComposer = onOpenDanmakuComposer
        let usesNativeSurface = dependencies.libraryStore.usesNativePlaybackSurface
        let usesSystemControlsUI = dependencies.libraryStore.usesSystemNativePlaybackControlsUI
        let usesCustomOverlay = dependencies.libraryStore.usesCustomPlaybackControlsOverlay
        self.surfaceHostView = DirectUIKitPlayerSurfaceHostView(
            viewModel: playerViewModel,
            isPictureInPictureEnabled: dependencies.libraryStore.allowsPictureInPictureController
                && !playerViewModel.isAudioOnlyPlayback,
            allowsAutomaticPictureInPictureFromInline: dependencies.libraryStore.pictureInPictureEnabled,
            prefersNativePlaybackSurface: usesNativeSurface, showsNativePlaybackControls: usesSystemControlsUI,
            showsNativePlaybackSpeeds: true, enablesNativeSurfaceGestures: usesNativeSurface && !usesCustomOverlay,
            nativeAllowsPictureInPicturePlayback: nil, bindsSurfaceImmediately: bindsPlayerSurface,
            allowsAutomaticPlaybackActivation: { [weak detailViewModel] player in
                guard let detailViewModel, detailViewModel.stablePlayerViewModel === player else { return false }
                return detailViewModel.canAutomaticallyActivatePlaybackForRoute
            })
        let overlayRoot = SurfaceOnlyPlayerOverlayRoot(
            detailViewModel: detailViewModel, state: state, playbackControlsVisibility: playbackControlsVisibility,
            rotationCoordinator: rotationCoordinator,
            overlayState: overlayState, experimentState: experimentState, runtimeSettings: runtimeSettings,
            dependencies: dependencies, onShowMoreControls: onShowMoreControls,
            onDismissMoreControls: onDismissMoreControls, onToggleDanmaku: onToggleDanmaku,
            onShowDanmakuSettings: onShowDanmakuSettings, onOpenDanmakuComposer: onOpenDanmakuComposer,
            onRequestFullscreen: onRequestFullscreen, onExitFullscreen: onExitFullscreen,
            onOpenFullscreenComments: onOpenFullscreenComments,
            onNavigateBack: onNavigateBack, onReturnToOrigin: onReturnToOrigin,
            onMinimizeToInAppMiniPlayer: onMinimizeToInAppMiniPlayer
        ).ignoresSafeArea()
        self.overlayHostingController = UIHostingController(rootView: AnyView(overlayRoot))
        super.init(frame: .zero)
        state.controlCanvasView = playerContentContainerView
        backgroundColor = .clear
        isOpaque = false
        playerClipContainerView.backgroundColor = .clear
        playerClipContainerView.isOpaque = false
        playerClipContainerView.clipsToBounds = true
        playerContentContainerView.backgroundColor = .black
        updatePlayerFadeCoverColor()
        playerFadeCoverView.isUserInteractionEnabled = false
        playerFadeCoverView.accessibilityElementsHidden = true
        playerFadeCoverView.alpha = 0
        playerFadeCoverView.isHidden = true
        addSubview(playerClipContainerView)
        playerClipContainerView.addSubview(playerContentContainerView)
        playerClipContainerView.addSubview(playerFadeCoverView)
        overlayHostingController.view.backgroundColor = .clear
        overlayHostingController.view.isOpaque = false
        overlayHostingController.view.isUserInteractionEnabled = usesCustomOverlay
        overlayHostingController.safeAreaRegions = []
        surfaceHostView.isUserInteractionEnabled = !usesCustomOverlay
        playbackTransitionImageView.backgroundColor = .black
        playbackTransitionImageView.clipsToBounds = true
        playbackTransitionImageView.isUserInteractionEnabled = false
        playbackTransitionImageView.accessibilityElementsHidden = true
        playbackTransitionImageView.isHidden = true
        playerContentContainerView.addSubview(surfaceHostView)
        playerContentContainerView.addSubview(playbackTransitionImageView)
        playerContentContainerView.addSubview(nativeDanmakuController.containerView)
        playerContentContainerView.addSubview(overlayHostingController.view)
        surfaceHostView.pinEdges(to: playerContentContainerView)
        playbackTransitionImageView.pinEdges(to: playerContentContainerView)
        nativeDanmakuController.containerView.pinEdges(to: playerContentContainerView)
        overlayHostingController.view.pinEdges(to: playerContentContainerView)
        nativeDanmakuController.bind(store: detailViewModel.danmakuRenderStore, playerViewModel: playerViewModel) {
            [weak detailViewModel] playbackTime, underLoad in
            detailViewModel?.updateDanmakuPlaybackTime(playbackTime, underLoad: underLoad)
        }
        bindNativeDanmakuLayoutContext(detailViewModel: detailViewModel)
        detailViewModel.playerIdentityRenderStore.snapshotPublisher.sink { [weak self] snapshot in
            self?.updatePlaybackTransition(
                snapshot: snapshot.transitionSnapshot, opacity: snapshot.transitionPlayerOpacity)
        }.store(in: &cancellables)
        Publishers.CombineLatest(
            dependencies.libraryStore.$pictureInPictureEnabled,
            dependencies.libraryStore.$autoPictureInPictureOnExitEnabled
        ).removeDuplicates { $0 == $1 }.sink { [weak self] isPictureInPictureEnabled, isAutoExitMiniPlayerEnabled in
            Task { @MainActor [weak self] in
                guard let self, self.canMutateBoundPlayer else { return }
                self.surfaceHostView.setPictureInPictureEnabled(
                    (isPictureInPictureEnabled || isAutoExitMiniPlayerEnabled)
                        && !self.state.playerViewModel.isAudioOnlyPlayback,
                    allowsAutomaticInline: isPictureInPictureEnabled)
                self.applyNativePlaybackControlsSettings()
            }
        }.store(in: &cancellables)
        rotationCoordinator.$isSystemRotationTransitioning.removeDuplicates().sink { [weak self] isTransitioning in
            if isTransitioning {
                Task { @MainActor [weak self] in self?.requestPlaybackControlsHideForRotation() }
            } else {
                Task { @MainActor [weak self] in
                    guard let self, !self.isTornDown else { return }
                    self.setNeedsLayout()
                    self.layoutIfNeeded()
                    await Task.yield()
                    guard !self.isTornDown, !self.rotationCoordinator.isTransitioning else { return }
                    self.setNeedsLayout()
                    self.layoutIfNeeded()
                }
            }
        }.store(in: &cancellables)
        if bindsPlayerSurface {
            bindNativeFullScreenPresentation(for: state.playerViewModel)
            if usesSystemControlsUI { installNativeSystemControlsAccessoriesIfNeeded() }
        }
        if let portraitFeed = detailViewModel.portraitFeed { installPortraitFeedPaging(for: portraitFeed) }
    }
    private func bindNativeFullScreenPresentation(for playerViewModel: PlayerStateViewModel) {
        nativeFullScreenPresentationCancellable = playerViewModel.isNativeFullScreenPresentedPublisher.removeDuplicates()
            .receive(on: RunLoop.main).sink { [weak self] isFullScreen in
                guard let self, self.canMutateBoundPlayer else { return }
                self.syncNativeFullScreenOverlays(isFullScreen: isFullScreen)
            }
    }
    private func installNativeSystemControlsAccessoriesIfNeeded() {
        guard !didInstallNativeSystemControlsAccessories, !isTornDown else { return }
        didInstallNativeSystemControlsAccessories = true
        let group = Self.makeNativeControlsGlassGroup(libraryStore: libraryStore) { [weak self] in
            self?.onOpenDanmakuComposer()
        }
        self.nativeControlsGlassGroup = group
        self.nativeOptionsContainerView = group.containerView
        self.nativeQualityButton = group.qualityButton
        self.nativeSendDanmakuButton = group.sendDanmakuButton
        self.nativeOptionsButton = group.optionsButton
        group.containerView.isHidden = !libraryStore.usesSystemNativePlaybackControlsUI
        attachNativeControlsContainer(group.containerView, to: playerContentContainerView)
        let refreshMenus: @MainActor () -> Void = { [weak self] in
            guard let self, !self.isTornDown, let optionsButton = self.nativeOptionsButton,
                let qualityButton = self.nativeQualityButton, let detailViewModel = self.detailViewModel
            else { return }
            let hidesSendDanmaku =
                detailViewModel.isVideoListenModeEnabled || self.state.playerViewModel.isAudioOnlyPlayback
            self.nativeControlsGlassGroup?.sendDanmakuGlassView.isHidden = hidesSendDanmaku
            Self.updateNativeQualityButton(
                qualityButton, qualityStore: detailViewModel.playbackRenderStore.qualityControlStore,
                detailViewModel: detailViewModel, isFullScreen: self.nativeControlsGlassGroup?.isFullScreen ?? false)
            optionsButton.menu = Self.makeNativeOptionsMenu(
                detailViewModel: detailViewModel, onToggleDanmaku: self.onToggleDanmaku,
                onShowDanmakuSettings: self.onShowDanmakuSettings, onShowMoreControls: self.onShowMoreControls)
        }
        refreshMenus()
        if let detailViewModel {
            for publisher in [
                detailViewModel.playbackRenderStore.qualityControlStore.objectWillChange.eraseToAnyPublisher(),
                detailViewModel.subtitleRenderStore.objectWillChange.eraseToAnyPublisher(),
                detailViewModel.danmakuRenderStore.objectWillChange.eraseToAnyPublisher(),
                detailViewModel.playbackRenderStore.objectWillChange.eraseToAnyPublisher(),
            ] { publisher.receive(on: RunLoop.main).sink { _ in refreshMenus() }.store(in: &cancellables) }
        }
        let inlineExitButton = Self.makeNativeInlineExitFullscreenButton { [weak self] in
            self?.handleNativeInlineFullscreenButtonTap()
        }
        self.nativeInlineExitFullscreenButton = inlineExitButton
        attachNativeInlineExitFullscreenButton(inlineExitButton, to: playerContentContainerView)
        startNativeControlsVisibilitySync()
        Publishers.CombineLatest3(
            rotationCoordinator.$phase, rotationCoordinator.$isLandscape, rotationCoordinator.$isPortraitFullscreen
        ).receive(on: RunLoop.main).sink { [weak self] _, _, _ in
            guard let self, !self.isTornDown else { return }
            self.syncNativeInlineExitFullscreenButton(
                controlsAlpha: self.lastSyncedNativeControlsAlpha,
                isInteractive: self.lastSyncedNativeControlsInteractive)
            self.nativeControlsVisibilitySynchronizer?.rebind(force: false)
        }.store(in: &cancellables)
    }
    private func syncNativeFullScreenOverlays(isFullScreen: Bool) {
        guard !isTornDown else { return }
        print("[NativeFullscreen] syncOverlays isFullScreen=\(isFullScreen)")
        let playerVC = surfaceHostView.nativePlayerViewController
        let overlayView = overlayHostingController.view!
        let overlayParent: UIView =
            isFullScreen ? (playerVC.contentOverlayView ?? playerContentContainerView) : playerContentContainerView
        let isOverlayInsidePlayer = overlayParent === playerVC.contentOverlayView
        let danmakuView = nativeDanmakuController.containerView
        if danmakuView.superview !== overlayParent {
            danmakuView.removeFromSuperview()
            overlayParent.addSubview(danmakuView)
            danmakuView.pinEdges(to: overlayParent)
        }
        if isOverlayInsidePlayer, overlayHostingController.parent != nil {
            overlayHostingController.willMove(toParent: nil)
            overlayHostingController.removeFromParent()
        }
        if overlayView.superview !== overlayParent {
            overlayView.removeFromSuperview()
            overlayParent.addSubview(overlayView)
            overlayView.pinEdges(to: overlayParent)
        } else {
            overlayParent.bringSubviewToFront(overlayView)
        }
        syncNativeDanmakuLayoutContext()
        if !isOverlayInsidePlayer, overlayHostingController.parent !== overlayOriginalParent {
            if overlayHostingController.parent != nil {
                overlayHostingController.willMove(toParent: nil)
                overlayHostingController.removeFromParent()
            }
            if let overlayOriginalParent {
                overlayOriginalParent.addChild(overlayHostingController)
                overlayHostingController.didMove(toParent: overlayOriginalParent)
            }
        }
        if var group = nativeControlsGlassGroup {
            if group.isFullScreen != isFullScreen {
                group.applyMetrics(isFullScreen: isFullScreen)
                nativeControlsGlassGroup = group
                if let detailViewModel {
                    Self.updateNativeQualityButton(
                        group.qualityButton, qualityStore: detailViewModel.playbackRenderStore.qualityControlStore,
                        detailViewModel: detailViewModel, isFullScreen: isFullScreen)
                }
            }
            let container = group.containerView
            if container.superview !== overlayParent {
                attachNativeControlsContainer(container, to: overlayParent)
            } else {
                overlayParent.bringSubviewToFront(container)
            }
        }
        updateNativeOptionsButtonPosition(for: playerVC)
        nativeControlsVisibilitySynchronizer?.rebind()
    }
    private func attachNativeControlsContainer(_ container: UIView, to parentView: UIView) {
        if container.superview !== parentView {
            container.removeFromSuperview()
            parentView.addSubview(container)
        }
        parentView.bringSubviewToFront(container)
        let trailingConstraint = container.trailingAnchor.constraint(equalTo: parentView.trailingAnchor, constant: -8)
        let bottomConstraint = container.bottomAnchor.constraint(equalTo: parentView.bottomAnchor, constant: -51)
        NSLayoutConstraint.activate([trailingConstraint, bottomConstraint])
        nativeOptionsTrailingConstraint = trailingConstraint
        nativeOptionsBottomConstraint = bottomConstraint
    }
    private func attachNativeInlineExitFullscreenButton(_ button: UIButton, to parentView: UIView) {
        if button.superview !== parentView {
            button.removeFromSuperview()
            parentView.addSubview(button)
        }
        parentView.bringSubviewToFront(button)
        let centerX = button.centerXAnchor.constraint(equalTo: parentView.leadingAnchor, constant: 28)
        let centerY = button.centerYAnchor.constraint(equalTo: parentView.topAnchor, constant: 27.5)
        NSLayoutConstraint.activate([
            centerX, centerY, button.widthAnchor.constraint(equalToConstant: 40),
            button.heightAnchor.constraint(equalToConstant: 38),
        ])
        nativeInlineExitCenterXConstraint = centerX
        nativeInlineExitCenterYConstraint = centerY
    }
    private var isInlineFullscreenActive: Bool {
        guard !state.playerViewModel.isNativeFullScreenPresented else { return false }
        return rotationCoordinator.layoutLandscape || rotationCoordinator.isLandscape
            || rotationCoordinator.isPortraitFullscreen || rotationCoordinator.isInPlaceFullscreen
    }
    private var shouldOverrideInlineFullscreenButton: Bool {
        libraryStore.usesSystemNativePlaybackControlsUI && !state.playerViewModel.isNativeFullScreenPresented
    }
    private func handleNativeInlineFullscreenButtonTap() {
        guard !isTornDown else { return }
        if isInlineFullscreenActive { onExitFullscreen() } else { onRequestFullscreen() }
    }
    private func updateNativeInlineFullscreenButtonAppearance(_ button: UIButton, showsExitIcon: Bool) {
        guard nativeInlineFullscreenButtonShowsExitIcon != showsExitIcon else { return }
        nativeInlineFullscreenButtonShowsExitIcon = showsExitIcon
        var config = button.configuration ?? UIButton.Configuration.plain()
        config.baseForegroundColor = .white
        config.image = UIImage(
            systemName: showsExitIcon ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
        button.configuration = config
        button.accessibilityLabel = showsExitIcon ? "退出全屏" : "全屏"
    }
    private func restoreSuppressedNativeFullscreenButtonIfNeeded() {
        guard let button = suppressedNativeFullscreenButton else { return }
        if button.alpha == 0 { button.alpha = 1 }
        if !button.isUserInteractionEnabled { button.isUserInteractionEnabled = true }
        suppressedNativeFullscreenButton = nil
    }
    private func hideExitButton(_ exitButton: UIButton) {
        if !exitButton.isHidden { exitButton.isHidden = true }
        if exitButton.alpha != 0 { exitButton.alpha = 0 }
        if exitButton.isUserInteractionEnabled { exitButton.isUserInteractionEnabled = false }
    }
    private func syncNativeInlineExitFullscreenButton(controlsAlpha: CGFloat, isInteractive: Bool) {
        lastSyncedNativeControlsAlpha = controlsAlpha
        lastSyncedNativeControlsInteractive = isInteractive
        guard let exitButton = nativeInlineExitFullscreenButton else { return }
        guard shouldOverrideInlineFullscreenButton else {
            restoreSuppressedNativeFullscreenButtonIfNeeded()
            hideExitButton(exitButton)
            return
        }
        let playerVC = surfaceHostView.nativePlayerViewController
        let rootView = playerVC.viewIfLoaded
        let currentWindow = rootView?.window
        let hasValidFSCache =
            cachedNativeFullscreenButtonPlayerVC === playerVC
            && cachedNativeFullscreenButtonWindow === currentWindow
            && currentWindow != nil
            && rootView.map { cachedNativeFullscreenButton?.isDescendant(of: $0) == true } == true
        let nativeFSButton: UIView?
        if hasValidFSCache, let cached = cachedNativeFullscreenButton {
            nativeFSButton = cached
        } else {
            let found = Self.findNativeFullscreenButton(in: playerVC)
            cachedNativeFullscreenButton = found
            cachedNativeFullscreenButtonPlayerVC = found == nil ? nil : playerVC
            cachedNativeFullscreenButtonWindow = found == nil ? nil : currentWindow
            nativeFSButton = found
        }
        if suppressedNativeFullscreenButton !== nativeFSButton {
            restoreSuppressedNativeFullscreenButtonIfNeeded()
            suppressedNativeFullscreenButton = nativeFSButton
        }
        let nativeButtonVisibleInLayout: Bool
        if let nativeFSButton {
            let enclosingDisplayModeHidden = Self.isEnclosingDisplayModeHidden(
                for: nativeFSButton, stopAt: playerVC.viewIfLoaded)
            nativeButtonVisibleInLayout =
                !nativeFSButton.isHidden && !enclosingDisplayModeHidden && nativeFSButton.bounds.width >= 8
                && nativeFSButton.bounds.height >= 8
            if nativeFSButton.alpha != 0 { nativeFSButton.alpha = 0 }
            if nativeFSButton.isUserInteractionEnabled { nativeFSButton.isUserInteractionEnabled = false }
        } else {
            nativeButtonVisibleInLayout = false
        }
        let showsExitIcon = isInlineFullscreenActive
        updateNativeInlineFullscreenButtonAppearance(exitButton, showsExitIcon: showsExitIcon)
        guard nativeButtonVisibleInLayout || showsExitIcon else {
            hideExitButton(exitButton)
            return
        }
        let targetCenter: CGPoint
        if let nativeFSButton, nativeFSButton.window != nil, !nativeFSButton.bounds.isEmpty {
            targetCenter = nativeFSButton.convert(
                CGPoint(x: nativeFSButton.bounds.midX, y: nativeFSButton.bounds.midY), to: playerContentContainerView)
        } else {
            targetCenter = CGPoint(x: max(28, safeAreaInsets.left + 28), y: max(27.5, safeAreaInsets.top + 27.5))
        }
        if let cx = nativeInlineExitCenterXConstraint, abs(cx.constant - targetCenter.x) > 0.5 {
            cx.constant = targetCenter.x
        }
        if let cy = nativeInlineExitCenterYConstraint, abs(cy.constant - targetCenter.y) > 0.5 {
            cy.constant = targetCenter.y
        }
        if exitButton.isHidden { exitButton.isHidden = false }
        if exitButton.superview === playerContentContainerView {
            playerContentContainerView.bringSubviewToFront(exitButton)
        }
        if abs(exitButton.alpha - controlsAlpha) > 0.001 { exitButton.alpha = controlsAlpha }
        if exitButton.isUserInteractionEnabled != isInteractive { exitButton.isUserInteractionEnabled = isInteractive }
    }
    private static func isEnclosingDisplayModeHidden(for view: UIView, stopAt root: UIView?) -> Bool {
        var cursor: UIView? = view.superview
        while let current = cursor, current !== root {
            if current.isHidden || current.bounds.width < 8 || current.bounds.height < 8 { return true }
            cursor = current.superview
        }
        return false
    }
    private static func findNativeFullscreenButton(in playerViewController: AVPlayerViewController) -> UIView? {
        guard let rootView = playerViewController.viewIfLoaded else { return nil }
        let overlay = playerViewController.contentOverlayView
        var queue: [UIView] = rootView.subviews.filter { $0 !== overlay }
        while !queue.isEmpty {
            let view = queue.removeFirst()
            if view === overlay { continue }
            if view.accessibilityIdentifier == "Fullscreen Button" { return view }
            queue.append(contentsOf: view.subviews)
        }
        return nil
    }
    private static func makeNativeInlineExitFullscreenButton(action: @escaping () -> Void) -> UIButton {
        let button = UIButton(type: .system)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.overrideUserInterfaceStyle = .dark
        var config = UIButton.Configuration.plain()
        config.baseForegroundColor = .white
        config.image = UIImage(
            systemName: "arrow.down.right.and.arrow.up.left",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
        button.configuration = config
        button.accessibilityLabel = "退出全屏"
        button.accessibilityIdentifier = "ui.player.nativeInlineExitFullscreenButton"
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        button.isHidden = true
        button.alpha = 0
        button.isUserInteractionEnabled = false
        return button
    }
    private func startNativeControlsVisibilitySync() {
        nativeControlsVisibilitySynchronizer?.invalidate()
        guard let container = nativeOptionsContainerView else { return }
        let synchronizer = NativeControlsVisibilitySynchronizer(
            playerViewController: surfaceHostView.nativePlayerViewController, targetContainer: container,
            onLayoutSyncNeeded: { [weak self] in
                guard let self, !self.isTornDown else { return }
                let vc = self.surfaceHostView.nativePlayerViewController
                self.updateNativeOptionsButtonPosition(for: vc)
                self.syncNativeInlineExitFullscreenButton(
                    controlsAlpha: self.lastSyncedNativeControlsAlpha,
                    isInteractive: self.lastSyncedNativeControlsInteractive)
            },
            onVisibilitySynced: { [weak self] alpha, isInteractive in
                guard let self, !self.isTornDown else { return }
                self.syncNativeInlineExitFullscreenButton(controlsAlpha: alpha, isInteractive: isInteractive)
            })
        nativeControlsVisibilitySynchronizer = synchronizer
        synchronizer.start()
    }
    private func updateNativeOptionsButtonPosition(for playerViewController: AVPlayerViewController) {
        guard let container = nativeOptionsContainerView, let referenceView = container.superview,
            let bottomConstraint = nativeOptionsBottomConstraint,
            let trailingConstraint = nativeOptionsTrailingConstraint
        else { return }
        guard referenceView.bounds.height > 80, referenceView.bounds.width > 120 else { return }
        let isFullScreenGroup = nativeControlsGlassGroup?.isFullScreen ?? false
        let controlsVisible = !container.isHidden && container.alpha > 0.01
        let layoutKey = NativeOptionsLayoutCacheKey(
            bounds: referenceView.bounds.size, safeAreaInsets: referenceView.safeAreaInsets,
            isFullScreenGroup: isFullScreenGroup, controlsVisible: controlsVisible)
        let rootView = playerViewController.viewIfLoaded
        let currentWindow = rootView?.window
        let hasValidCache =
            cachedNativeBottomProgressBarPlayerVC === playerViewController
            && cachedNativeBottomProgressBarWindow === currentWindow
            && currentWindow != nil
            && rootView.map { cachedNativeBottomProgressBar?.isDescendant(of: $0) == true } == true
        let platterHeight: CGFloat = isFullScreenGroup ? 44 : 38
        let progressVerticalGap: CGFloat = isFullScreenGroup ? 10 : (referenceView.bounds.height < 230 ? 6 : 8)
        let targetTrailing: CGFloat
        let targetBottom: CGFloat
        let resolvedProgress: (frame: CGRect, anchorView: UIView)?
        if hasValidCache, let cachedAnchor = cachedNativeBottomProgressBar {
            let liveFrame = cachedAnchor.convert(cachedAnchor.bounds, to: referenceView)
            if liveFrame.width >= 40, liveFrame.height >= 2, liveFrame.height <= 64,
                liveFrame.minY >= referenceView.bounds.height * 0.45
            {
                resolvedProgress = (liveFrame, cachedAnchor)
            } else {
                resolvedProgress = Self.nativeBottomProgressBarFrame(in: playerViewController, relativeTo: referenceView)
            }
        } else {
            resolvedProgress = Self.nativeBottomProgressBarFrame(in: playerViewController, relativeTo: referenceView)
        }
        if let found = resolvedProgress {
            cachedNativeBottomProgressBar = found.anchorView
            cachedNativeBottomProgressBarPlayerVC = playerViewController
            cachedNativeBottomProgressBarWindow = currentWindow
            lastNativeOptionsLayoutKey = layoutKey
            let progressFrame = found.frame
            let rightInset = max(
                8, min(referenceView.bounds.width - 120, referenceView.bounds.width - progressFrame.maxX))
            let desiredBottomY = progressFrame.minY - progressVerticalGap
            let minBottomY = referenceView.safeAreaInsets.top + 54 + platterHeight
            let clampedBottomY = max(
                minBottomY, min(referenceView.bounds.height - referenceView.safeAreaInsets.bottom - 8, desiredBottomY))
            targetTrailing = -rightInset
            targetBottom = -(referenceView.bounds.height - clampedBottomY)
        } else {
            cachedNativeBottomProgressBar = nil
            cachedNativeBottomProgressBarPlayerVC = nil
            cachedNativeBottomProgressBarWindow = nil
            lastNativeOptionsLayoutKey = nil
            let rightInset = max(8, referenceView.safeAreaInsets.right + 8)
            let bottomInset = referenceView.safeAreaInsets.bottom + 43 + progressVerticalGap
            targetTrailing = -rightInset
            targetBottom = -bottomInset
        }
        if abs(bottomConstraint.constant - targetBottom) > 1 || abs(trailingConstraint.constant - targetTrailing) > 1 {
            bottomConstraint.constant = targetBottom
            trailingConstraint.constant = targetTrailing
            referenceView.layoutIfNeeded()
        }
    }
    private static func nativeBottomProgressBarFrame(
        in playerViewController: AVPlayerViewController, relativeTo targetView: UIView
    ) -> (frame: CGRect, anchorView: UIView)? {
        guard let rootView = playerViewController.viewIfLoaded, targetView.bounds.height > 80,
            targetView.bounds.width > 120
        else { return nil }
        let overlay = playerViewController.contentOverlayView
        var transportRoot: UIView?
        var transportFrame: CGRect?
        var queue: [UIView] = rootView.subviews.filter { $0 !== overlay }
        while !queue.isEmpty {
            let view = queue.removeFirst()
            if view === overlay { continue }
            let className = NSStringFromClass(type(of: view))
            if className.contains("TransportControls"), !view.isHidden, view.window != nil, view.bounds.width > 80 {
                let frame = view.convert(view.bounds, to: targetView)
                if frame.maxY > targetView.bounds.height * 0.5, frame.width > 80 {
                    transportRoot = view
                    transportFrame = frame
                    break
                }
            }
            queue.append(contentsOf: view.subviews)
        }
        let searchRoot = transportRoot ?? rootView
        var bottomRowFrame: CGRect?
        var timelineFrame: CGRect?
        var auxiliaryFrame: CGRect?
        var sliderFrame: CGRect?
        var bottomRowAnchor: UIView?
        var timelineAnchor: UIView?
        var sliderAnchor: UIView?
        var titlebarTopY: CGFloat?
        var transportQueue: [UIView] = [searchRoot]
        while !transportQueue.isEmpty {
            let view = transportQueue.removeFirst()
            if view === overlay { continue }
            let className = NSStringFromClass(type(of: view))
            if !view.isHidden, view.alpha > 0.01, view.window != nil, !view.bounds.isEmpty {
                let frame = view.convert(view.bounds, to: targetView)
                if frame.minY > targetView.bounds.height * 0.45 {
                    if className.contains("TimelineView"), frame.width > 60, frame.height >= 20 {
                        timelineFrame = timelineFrame.map { $0.union(frame) } ?? frame
                        if timelineAnchor == nil { timelineAnchor = view }
                    } else if className.contains("AuxiliaryControlsView"), frame.width >= 20, frame.height >= 20 {
                        auxiliaryFrame = auxiliaryFrame.map { $0.union(frame) } ?? frame
                    } else if view.superview === transportRoot, className.contains("GlassBacked"), frame.width > 80,
                        frame.height >= 24, frame.height <= 64
                    {
                        bottomRowFrame = bottomRowFrame.map { $0.union(frame) } ?? frame
                        if bottomRowAnchor == nil { bottomRowAnchor = view }
                    } else if className.contains("Slider"), frame.width > 60, frame.height >= 4 {
                        sliderFrame = sliderFrame.map { $0.union(frame) } ?? frame
                        if sliderAnchor == nil { sliderAnchor = view }
                    } else if className.contains("TitlebarView"), frame.height >= 10 {
                        titlebarTopY = min(titlebarTopY ?? frame.minY, frame.minY)
                    }
                }
            }
            transportQueue.append(contentsOf: view.subviews)
        }
        var combinedFrame: CGRect?
        var anchorView: UIView?
        if let bottomRowFrame {
            combinedFrame = auxiliaryFrame.map { bottomRowFrame.union($0) } ?? bottomRowFrame
            anchorView = bottomRowAnchor
        } else if let timelineFrame {
            combinedFrame = auxiliaryFrame.map { timelineFrame.union($0) } ?? timelineFrame
            anchorView = timelineAnchor
        } else if let sliderFrame {
            combinedFrame = sliderFrame.insetBy(dx: -11, dy: -15)
            anchorView = sliderAnchor
        }
        guard var result = combinedFrame, let anchorView else { return nil }
        if let transportFrame {
            let clampedMinX = max(result.minX, transportFrame.minX)
            let clampedMaxX = min(result.maxX, transportFrame.maxX)
            if clampedMaxX > clampedMinX {
                result = CGRect(x: clampedMinX, y: result.minY, width: clampedMaxX - clampedMinX, height: result.height)
            }
        }
        if let titlebarTopY, titlebarTopY < result.minY {
            result = result.union(CGRect(x: result.minX, y: titlebarTopY, width: result.width, height: 1))
        }
        return (result, anchorView)
    }
    private static func makeNativeControlsGlassGroup(
        libraryStore: LibraryStore,
        onOpenDanmakuComposer: @escaping () -> Void
    ) -> NativeControlsGlassGroup {
        let containerEffect = UIGlassContainerEffect()
        containerEffect.spacing = 8
        let containerView = UIVisualEffectView(effect: containerEffect)
        containerView.translatesAutoresizingMaskIntoConstraints = false
        containerView.overrideUserInterfaceStyle = .dark
        containerView.accessibilityIdentifier = "ui.player.nativeControlsGroup"
        let qualityButton = makeNativeQualityButton()
        let qualityGlassView = wrapInNativeMediaGlass(qualityButton, libraryStore: libraryStore)
        let sendDanmakuButton = makeNativeGlassControl(
            systemImage: DanmakuControlIconPolicy.sendSystemImageName,
            accessibilityLabel: DanmakuControlIconPolicy.sendAccessibilityLabel,
            accessibilityIdentifier: "ui.player.nativeSendDanmakuButton")
        sendDanmakuButton.accessibilityHint = DanmakuControlIconPolicy.sendAccessibilityHint
        sendDanmakuButton.addAction(UIAction { _ in onOpenDanmakuComposer() }, for: .primaryActionTriggered)
        let sendDanmakuGlassView = wrapInNativeMediaGlass(sendDanmakuButton, libraryStore: libraryStore)
        let optionsButton = makeNativeGlassControl(
            systemImage: "gear", accessibilityLabel: "播放设置与清晰度",
            accessibilityIdentifier: "ui.player.nativeOptionsButton")
        optionsButton.showsMenuAsPrimaryAction = true
        let optionsGlassView = wrapInNativeMediaGlass(optionsButton, libraryStore: libraryStore)
        let stackView = UIStackView(arrangedSubviews: [qualityGlassView, sendDanmakuGlassView, optionsGlassView])
        stackView.axis = .horizontal
        stackView.alignment = .center
        stackView.spacing = 8
        containerView.contentView.addSubview(stackView)
        stackView.pinEdges(to: containerView.contentView)
        let qualityHeightConstraint = qualityGlassView.heightAnchor.constraint(equalToConstant: 38)
        let sendDanmakuWidthConstraint = sendDanmakuGlassView.widthAnchor.constraint(equalToConstant: 38)
        let sendDanmakuHeightConstraint = sendDanmakuGlassView.heightAnchor.constraint(equalToConstant: 38)
        let optionsWidthConstraint = optionsGlassView.widthAnchor.constraint(equalToConstant: 38)
        let optionsHeightConstraint = optionsGlassView.heightAnchor.constraint(equalToConstant: 38)
        NSLayoutConstraint.activate([
            qualityHeightConstraint, qualityGlassView.widthAnchor.constraint(greaterThanOrEqualToConstant: 56),
            qualityGlassView.widthAnchor.constraint(lessThanOrEqualToConstant: 108), sendDanmakuWidthConstraint,
            sendDanmakuHeightConstraint, optionsWidthConstraint, optionsHeightConstraint,
        ])
        return NativeControlsGlassGroup(
            containerView: containerView, containerEffect: containerEffect, stackView: stackView,
            qualityButton: qualityButton, sendDanmakuButton: sendDanmakuButton,
            sendDanmakuGlassView: sendDanmakuGlassView, optionsButton: optionsButton,
            qualityHeightConstraint: qualityHeightConstraint, sendDanmakuWidthConstraint: sendDanmakuWidthConstraint,
            sendDanmakuHeightConstraint: sendDanmakuHeightConstraint, optionsWidthConstraint: optionsWidthConstraint,
            optionsHeightConstraint: optionsHeightConstraint)
    }
    private final class AdaptiveNativeMediaGlassView: UIVisualEffectView {
        private var observers: [NSObjectProtocol] = []
        private var preferenceCancellable: AnyCancellable?
        private var lastAppliedOpaqueState: Bool?
        init(libraryStore: LibraryStore) {
            super.init(effect: nil)
            translatesAutoresizingMaskIntoConstraints = false
            overrideUserInterfaceStyle = .dark
            cornerConfiguration = .capsule()
            clipsToBounds = true
            applyAdaptiveAppearance(preference: libraryStore.liquidGlassStylePreference)
            let center = NotificationCenter.default
            for name in [
                UIAccessibility.reduceTransparencyStatusDidChangeNotification,
                UIAccessibility.darkerSystemColorsStatusDidChangeNotification,
            ] {
                observers.append(
                    center.addObserver(forName: name, object: nil, queue: .main) { [weak self, weak libraryStore] _ in
                        Task { @MainActor in
                            self?.applyAdaptiveAppearance(
                                preference: libraryStore?.liquidGlassStylePreference ?? .current)
                        }
                    })
            }
            preferenceCancellable = libraryStore.$liquidGlassStylePreference
                .removeDuplicates()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] preference in
                    self?.applyAdaptiveAppearance(preference: preference)
                }
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        deinit {
            let center = NotificationCenter.default
            observers.forEach { center.removeObserver($0) }
        }
        private func applyAdaptiveAppearance(preference: AppLiquidGlassStylePreference) {
            let prefersOpaque = preference == .opaqueHighContrast
            let shouldBeOpaque =
                prefersOpaque || UIAccessibility.isReduceTransparencyEnabled || UIAccessibility.isDarkerSystemColorsEnabled
            guard lastAppliedOpaqueState != shouldBeOpaque else { return }
            lastAppliedOpaqueState = shouldBeOpaque
            if shouldBeOpaque {
                effect = nil
                backgroundColor = UIColor.black.withAlphaComponent(0.78)
                layer.borderWidth = 0.75
                layer.borderColor = UIColor.white.withAlphaComponent(0.32).cgColor
            } else {
                backgroundColor = .clear
                layer.borderWidth = 0
                layer.borderColor = nil
                let glassEffect = UIGlassEffect(style: .clear)
                glassEffect.isInteractive = true
                glassEffect.tintColor = UIColor.black.withAlphaComponent(0.20)
                effect = glassEffect
            }
        }
    }
    private static func wrapInNativeMediaGlass(_ child: UIView, libraryStore: LibraryStore) -> UIVisualEffectView {
        let glassView = AdaptiveNativeMediaGlassView(libraryStore: libraryStore)
        glassView.contentView.addSubview(child)
        child.pinEdges(to: glassView.contentView)
        return glassView
    }
    private static func makeNativeQualityButton() -> UIButton {
        let button = UIButton(type: .system)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.overrideUserInterfaceStyle = .dark
        button.configuration = makeNativeQualityButtonConfiguration(
            title: "清晰度", foregroundColor: UIColor.white.withAlphaComponent(0.55), isFullScreen: false)
        button.showsMenuAsPrimaryAction = true
        button.isEnabled = false
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.accessibilityIdentifier = "ui.player.nativeQualityButton"
        button.accessibilityLabel = "清晰度"
        return button
    }
    private static func makeNativeQualityButtonConfiguration(
        title: String, foregroundColor: UIColor, isFullScreen: Bool
    ) -> UIButton.Configuration {
        var config = UIButton.Configuration.plain()
        config.baseForegroundColor = foregroundColor
        config.contentInsets = NSDirectionalEdgeInsets(
            top: 0, leading: isFullScreen ? 14 : 12, bottom: 0, trailing: isFullScreen ? 14 : 12)
        config.titleLineBreakMode = .byTruncatingTail
        var titleAttributes = AttributeContainer()
        titleAttributes.font = UIFont.monospacedDigitSystemFont(ofSize: isFullScreen ? 14 : 13, weight: .semibold)
        config.attributedTitle = AttributedString(title, attributes: titleAttributes)
        return config
    }
    private static func makeNativeGlassControl(
        systemImage: String, accessibilityLabel: String, accessibilityIdentifier: String
    ) -> UIButton {
        makeNativeGlassControl(
            image: UIImage(
                systemName: systemImage, withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)),
            accessibilityLabel: accessibilityLabel, accessibilityIdentifier: accessibilityIdentifier)
    }
    private static func makeNativeGlassControl(
        image: UIImage?, accessibilityLabel: String, accessibilityIdentifier: String
    ) -> UIButton {
        let button = UIButton(type: .system)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.overrideUserInterfaceStyle = .dark
        var config = UIButton.Configuration.plain()
        config.baseForegroundColor = .white
        config.image = image
        button.configuration = config
        button.accessibilityLabel = accessibilityLabel
        button.accessibilityIdentifier = accessibilityIdentifier
        return button
    }
    private static func updateNativeQualityButton(
        _ button: UIButton, qualityStore: VideoDetailQualityControlRenderStore, detailViewModel: VideoDetailViewModel,
        isFullScreen: Bool
    ) {
        let rawTitle =
            qualityStore.isSwitchingPlayQuality
            ? qualityStore.qualityAccessoryButtonTitle : qualityStore.qualityInlineButtonTitle
        let trimmedTitle = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = trimmedTitle.isEmpty ? "清晰度" : trimmedTitle
        let foregroundColor: UIColor =
            !qualityStore.hasQualityMenu
            ? UIColor.white.withAlphaComponent(0.55)
            : (qualityStore.isSwitchingPlayQuality ? UIColor.white.withAlphaComponent(0.82) : .white)
        button.configuration = makeNativeQualityButtonConfiguration(
            title: displayTitle, foregroundColor: foregroundColor, isFullScreen: isFullScreen)
        let actions = makeQualityMenuActions(
            qualityStore: qualityStore, detailViewModel: detailViewModel, identifierPrefix: "native.quality.button")
        button.menu = actions.isEmpty ? nil : UIMenu(title: "清晰度", children: actions)
        button.isEnabled = !actions.isEmpty
        button.accessibilityLabel = "清晰度，\(displayTitle)"
        button.accessibilityValue = qualityStore.qualityAccessoryButtonTitle
    }
    private struct NativeControlsGlassGroup {
        let containerView: UIVisualEffectView
        let containerEffect: UIGlassContainerEffect
        let stackView: UIStackView
        let qualityButton, sendDanmakuButton: UIButton
        let sendDanmakuGlassView: UIVisualEffectView
        let optionsButton: UIButton
        let qualityHeightConstraint, sendDanmakuWidthConstraint, sendDanmakuHeightConstraint: NSLayoutConstraint
        let optionsWidthConstraint, optionsHeightConstraint: NSLayoutConstraint
        var isFullScreen = false
        mutating func applyMetrics(isFullScreen: Bool) {
            self.isFullScreen = isFullScreen
            let platterHeight: CGFloat = isFullScreen ? 44 : 38
            let spacing: CGFloat = isFullScreen ? 10 : 8
            let symbolConfiguration = UIImage.SymbolConfiguration(pointSize: isFullScreen ? 17 : 15, weight: .medium)
            containerEffect.spacing = spacing
            stackView.spacing = spacing
            qualityHeightConstraint.constant = platterHeight
            sendDanmakuWidthConstraint.constant = platterHeight
            sendDanmakuHeightConstraint.constant = platterHeight
            optionsWidthConstraint.constant = platterHeight
            optionsHeightConstraint.constant = platterHeight
            var dmConfig = sendDanmakuButton.configuration ?? UIButton.Configuration.plain()
            dmConfig.image = UIImage(
                systemName: DanmakuControlIconPolicy.sendSystemImageName,
                withConfiguration: UIImage.SymbolConfiguration(
                    pointSize: PlayerPlaybackGlyphSizing.danmakuSendPointSize(base: isFullScreen ? 17 : 15),
                    weight: .medium))
            sendDanmakuButton.configuration = dmConfig
            var optConfig = optionsButton.configuration ?? UIButton.Configuration.plain()
            optConfig.image = UIImage(systemName: "gear", withConfiguration: symbolConfiguration)
            optionsButton.configuration = optConfig
        }
    }
    enum PlayerControlsVisibilitySyncPolicy {
        static let displayLinkFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        static let unattachedControlsSettleFrames = 6
        nonisolated static func shouldKeepDisplayLinkRunning(
            hasControlsHierarchy: Bool, isAnimating: Bool, alphaDelta: CGFloat, settleFramesRemaining: Int
        ) -> Bool {
            if !hasControlsHierarchy { return settleFramesRemaining > 0 }
            return isAnimating || alphaDelta > 0.002 || settleFramesRemaining > 0
        }
    }
    @MainActor private final class NativeControlsVisibilitySynchronizer: NSObject {
        private final class DisplayLinkProxy: NSObject {
            private let onTick: () -> Void
            init(onTick: @escaping () -> Void) { self.onTick = onTick }
            @objc func handleDisplayLink() { MainActor.assumeIsolated { self.onTick() } }
        }
        private struct WeakView { weak var view: UIView? }
        private weak var playerViewController: AVPlayerViewController?
        private weak var targetContainer: UIView?
        private let onLayoutSyncNeeded: () -> Void
        private let onVisibilitySynced: ((CGFloat, Bool) -> Void)?
        private var controlsRoot: WeakView?
        private var animatedControls: [WeakView] = []
        private var observations: [NSKeyValueObservation] = []
        private var displayLink: CADisplayLink?
        private var isInvalidated = false
        private var settleFramesRemaining = 0
        private var lastLayoutSyncBounds: CGRect = .null
        private var lastLayoutSyncSafeAreaInsets: UIEdgeInsets = .zero
        private var lastLayoutSyncInteractive: Bool?
        private var lastLayoutSyncVisible: Bool?
        init(
            playerViewController: AVPlayerViewController, targetContainer: UIView,
            onLayoutSyncNeeded: @escaping () -> Void, onVisibilitySynced: ((CGFloat, Bool) -> Void)? = nil
        ) {
            self.playerViewController = playerViewController
            self.targetContainer = targetContainer
            self.onLayoutSyncNeeded = onLayoutSyncNeeded
            self.onVisibilitySynced = onVisibilitySynced
            super.init()
        }
        func start() {
            guard !isInvalidated else { return }
            if let nativeVC = playerViewController as? NativeFullScreenPlayerViewController {
                nativeVC.onPlaybackControlsSuppressionChanged = { [weak self] isSuppressed in
                    guard let self, !self.isInvalidated else { return }
                    if isSuppressed { self.syncNow() } else { self.rebind(force: true) }
                }
            }
            ensureDisplayLink()
            rebind(force: true)
        }
        func rebind(force: Bool = true) {
            guard !isInvalidated else { return }
            let needsRebind =
                force || controlsRoot?.view?.superview == nil || animatedControls.isEmpty
                || animatedControls.contains(where: { $0.view?.superview == nil })
            if needsRebind {
                lastLayoutSyncBounds = .null
                attachObservers()
            }
            let initialSettle = (controlsRoot?.view == nil && animatedControls.isEmpty)
                ? PlayerControlsVisibilitySyncPolicy.unattachedControlsSettleFrames : 3
            wakeDisplayLink(settleFrames: initialSettle)
            syncNow()
        }
        func invalidate() {
            guard !isInvalidated else { return }
            isInvalidated = true
            if let nativeVC = playerViewController as? NativeFullScreenPlayerViewController {
                nativeVC.onPlaybackControlsSuppressionChanged = nil
            }
            observations.forEach { $0.invalidate() }
            observations.removeAll()
            controlsRoot = nil
            animatedControls.removeAll()
            displayLink?.invalidate()
            displayLink = nil
        }
        private func ensureDisplayLink() {
            guard displayLink == nil else { return }
            let proxy = DisplayLinkProxy { [weak self] in self?.handleDisplayLinkTick() }
            let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.handleDisplayLink))
            link.preferredFrameRateRange = PlayerControlsVisibilitySyncPolicy.displayLinkFrameRateRange
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
        private func wakeDisplayLink(settleFrames: Int = 2) {
            guard !isInvalidated else { return }
            settleFramesRemaining = max(settleFramesRemaining, settleFrames)
            ensureDisplayLink()
            displayLink?.isPaused = false
        }
        private func attachObservers() {
            observations.forEach { $0.invalidate() }
            observations.removeAll()
            controlsRoot = nil
            animatedControls.removeAll()
            guard let playerViewController, let rootView = playerViewController.viewIfLoaded else { return }
            let showsControlsObs = playerViewController.observe(\.showsPlaybackControls, options: [.new]) {
                [weak self] _, _ in Self.dispatchMainSync { self?.rebind(force: true) }
            }
            observations.append(showsControlsObs)
            let overlay = playerViewController.contentOverlayView
            var foundRoot: UIView?
            var foundAnimated: [UIView] = []
            var queue: [UIView] = rootView.subviews.filter { $0 !== overlay }
            while !queue.isEmpty {
                let view = queue.removeFirst()
                if view === overlay { continue }
                let className = NSStringFromClass(type(of: view))
                if foundRoot == nil,
                    className.contains("MobileGlassControls") || className.contains("ChromelessControls")
                {
                    foundRoot = view
                } else if className.contains("DisplayModeControls") || className.contains("TimelineView")
                    || className.contains("AuxiliaryControls") || className.contains("PlaybackControls")
                {
                    foundAnimated.append(view)
                }
                if view.accessibilityIdentifier == "Fullscreen Button" {
                    let fsAlphaObs = view.observe(\.alpha, options: [.new]) { [weak self] _, _ in
                        Self.dispatchMainSync { self?.onLayoutSyncNeeded() }
                    }
                    observations.append(fsAlphaObs)
                }
                queue.append(contentsOf: view.subviews)
            }
            if let foundRoot {
                controlsRoot = WeakView(view: foundRoot)
                let hiddenObs = foundRoot.observe(\.isHidden, options: [.new]) { [weak self] _, _ in
                    Self.dispatchMainSync { self?.handleVisibilityPropertyChanged() }
                }
                observations.append(hiddenObs)
            }
            for control in foundAnimated {
                animatedControls.append(WeakView(view: control))
                let alphaObs = control.observe(\.alpha, options: [.new]) { [weak self] _, _ in
                    Self.dispatchMainSync { self?.handleVisibilityPropertyChanged() }
                }
                let hiddenObs = control.observe(\.isHidden, options: [.new]) { [weak self] _, _ in
                    Self.dispatchMainSync { self?.handleVisibilityPropertyChanged() }
                }
                observations.append(alphaObs)
                observations.append(hiddenObs)
            }
        }
        private static func dispatchMainSync(_ work: @escaping @MainActor () -> Void) {
            if Thread.isMainThread { MainActor.assumeIsolated { work() } } else { DispatchQueue.main.async { work() } }
        }
        private func handleVisibilityPropertyChanged() {
            wakeDisplayLink(settleFrames: 3)
            syncNow()
        }
        private func handleDisplayLinkTick() {
            guard !isInvalidated else { return }
            let needsRebind =
                controlsRoot?.view?.superview == nil || animatedControls.isEmpty
                || animatedControls.contains(where: { $0.view?.superview == nil })
            if needsRebind {
                lastLayoutSyncBounds = .null
                attachObservers()
            }
            syncNow()
        }
        func syncNow() {
            guard !isInvalidated, let container = targetContainer else { return }
            let isSuppressedByGesture =
                (playerViewController as? NativeFullScreenPlayerViewController)?
                .isPlaybackControlsSuppressedBySurfaceGesture == true
            if playerViewController?.showsPlaybackControls == false || isSuppressedByGesture {
                if container.alpha != 0 { container.alpha = 0 }
                if container.isUserInteractionEnabled { container.isUserInteractionEnabled = false }
                onVisibilitySynced?(0, false)
                displayLink?.isPaused = true
                return
            }
            let activeAnimated = animatedControls.compactMap(\.view)
            let rootView = controlsRoot?.view
            if rootView == nil && activeAnimated.isEmpty {
                if container.alpha != 1 { container.alpha = 1 }
                if !container.isUserInteractionEnabled { container.isUserInteractionEnabled = true }
                onVisibilitySynced?(1, true)
                if PlayerControlsVisibilitySyncPolicy.shouldKeepDisplayLinkRunning(
                    hasControlsHierarchy: false, isAnimating: false, alphaDelta: 0,
                    settleFramesRemaining: settleFramesRemaining)
                {
                    settleFramesRemaining -= 1
                    displayLink?.isPaused = false
                } else {
                    displayLink?.isPaused = true
                }
                return
            }
            let rootHidden = rootView?.isHidden ?? false
            let inWindowControls = activeAnimated.filter { !$0.isHidden && $0.window != nil }
            let targetVisible = !rootHidden && inWindowControls.contains { $0.alpha > 0.05 }
            let isAnimating = inWindowControls.contains { !($0.layer.animationKeys()?.isEmpty ?? true) }
            let liveAlpha: CGFloat
            if rootHidden {
                liveAlpha = 0
            } else if isAnimating {
                let presentationOpacities = inWindowControls.compactMap { control -> CGFloat? in
                    guard let pres = control.layer.presentation() else { return nil }
                    return CGFloat(pres.opacity)
                }
                liveAlpha = presentationOpacities.max() ?? container.alpha
            } else {
                liveAlpha = targetVisible ? 1 : 0
            }
            let clampedAlpha = max(0, min(1, liveAlpha))
            if abs(container.alpha - clampedAlpha) > 0.001 { container.alpha = clampedAlpha }
            let interactive = targetVisible && !rootHidden
            if container.isUserInteractionEnabled != interactive { container.isUserInteractionEnabled = interactive }
            onVisibilitySynced?(clampedAlpha, interactive)
            let isVisible = clampedAlpha > 0.01
            if interactive || isAnimating || isVisible {
                let referenceView = container.superview
                let currentBounds = referenceView?.bounds ?? .null
                let currentInsets = referenceView?.safeAreaInsets ?? .zero
                let layoutChanged =
                    isAnimating || lastLayoutSyncBounds != currentBounds
                    || lastLayoutSyncSafeAreaInsets != currentInsets
                    || lastLayoutSyncInteractive != interactive
                    || lastLayoutSyncVisible != isVisible
                if layoutChanged {
                    lastLayoutSyncBounds = currentBounds
                    lastLayoutSyncSafeAreaInsets = currentInsets
                    lastLayoutSyncInteractive = interactive
                    lastLayoutSyncVisible = isVisible
                    onLayoutSyncNeeded()
                }
            }
            let targetOpacity: CGFloat = targetVisible ? 1 : 0
            if PlayerControlsVisibilitySyncPolicy.shouldKeepDisplayLinkRunning(
                hasControlsHierarchy: true, isAnimating: isAnimating,
                alphaDelta: abs(clampedAlpha - targetOpacity), settleFramesRemaining: settleFramesRemaining)
            {
                if settleFramesRemaining > 0 { settleFramesRemaining -= 1 }
                displayLink?.isPaused = false
            } else {
                displayLink?.isPaused = true
            }
        }
    }
    private static func makeQualityMenuActions(
        qualityStore: VideoDetailQualityControlRenderStore, detailViewModel: VideoDetailViewModel,
        identifierPrefix: String
    ) -> [UIAction] {
        qualityStore.qualityMenuItems.map { item in
            UIAction(
                title: item.title, image: UIImage(systemName: item.systemImage),
                identifier: UIAction.Identifier("\(identifierPrefix).\(item.variant.quality)"),
                attributes: item.isDisabled ? [.disabled] : [], state: item.systemImage == "checkmark" ? .on : .off
            ) { [weak detailViewModel] _ in detailViewModel?.selectPlayVariant(item.variant) }
        }
    }
    private static func makeNativeOptionsMenu(
        detailViewModel: VideoDetailViewModel, onToggleDanmaku: @escaping () -> Void,
        onShowDanmakuSettings: @escaping () -> Void, onShowMoreControls: @escaping (@escaping () -> Void) -> Void
    ) -> UIMenu {
        var items: [UIMenuElement] = []
        let qualityStore = detailViewModel.playbackRenderStore.qualityControlStore
        let qualityActions = makeQualityMenuActions(
            qualityStore: qualityStore, detailViewModel: detailViewModel, identifierPrefix: "native.quality")
        if !qualityActions.isEmpty {
            items.append(UIMenu(title: "清晰度", image: UIImage(systemName: "sparkles.tv"), children: qualityActions))
        }
        let subtitleStore = detailViewModel.subtitleRenderStore
        if !subtitleStore.tracks.isEmpty {
            let subtitleActions = subtitleStore.makeSubtitleMenuActions { [weak detailViewModel] lan in
                Task { @MainActor in await detailViewModel?.selectSubtitleTrack(lan: lan) }
            }
            items.append(UIMenu(title: "字幕", image: UIImage(systemName: "captions.bubble"), children: subtitleActions))
        }
        let isDanmakuEnabled = detailViewModel.danmakuRenderStore.isDanmakuEnabled
        items.append(
            UIMenu(
                title: "弹幕", image: UIImage(named: isDanmakuEnabled ? "DanmakuOn" : "DanmakuOff"),
                children: [
                    UIAction(
                        title: isDanmakuEnabled ? "关闭弹幕" : "开启弹幕",
                        image: UIImage(systemName: isDanmakuEnabled ? "eye.slash" : "eye")
                    ) { _ in onToggleDanmaku() },
                    UIAction(title: "弹幕设置", image: UIImage(systemName: "slider.horizontal.3")) { _ in
                        onShowDanmakuSettings()
                    },
                ]))
        items.append(UIAction(title: "更多播放设置", image: UIImage(systemName: "gear")) { _ in onShowMoreControls {} })
        return UIMenu(title: "", children: items)
    }
    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layoutSubviews() {
        let didReconcileFullscreenFrame = reconcileFullscreenBoundsIfNeeded()
        updatePausedHeaderClipLayout()
        super.layoutSubviews()
        let didBoundsChange =
            !isContentLoanedToFullscreenStage && bounds.width > 1 && bounds.height > 1 && bounds != lastLaidOutBounds
        if didBoundsChange { lastLaidOutBounds = bounds }
        if (didReconcileFullscreenFrame || didBoundsChange), canMutateBoundPlayer {
            surfaceHostView.refreshLayoutImmediately()
        }
        if nativeOptionsContainerView != nil {
            updateNativeOptionsButtonPosition(for: surfaceHostView.nativePlayerViewController)
            nativeControlsVisibilitySynchronizer?.rebind(force: false)
        }
        #if DEBUG
            guard bounds != lastReportedDiagnosticOverlayBounds else { return }
            guard overlayHostingController.view.bounds.size == bounds.size else { return }
            lastReportedDiagnosticOverlayBounds = bounds
            state.playerViewModel.onVideoDetailPlaybackDiagnosticLayoutEvent?(.overlayGeometry)
        #endif
    }
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if !rotationCoordinator.layoutLandscape, !rotationCoordinator.isPortraitFullscreen,
            !rotationCoordinator.isInPlaceFullscreen
        {
            if let targetPlayingHeight = interactivePlayingVisibleHeight, point.y > targetPlayingHeight {
                return nil
            }
            if pausedCollapsedHeaderRatio >= 0.82 { return nil }
            if pausedHeaderSlideOffset > 0.5 {
                let visibleHeight = max(bounds.height - pausedHeaderSlideOffset, 0)
                if point.y > visibleHeight { return nil }
            }
        }
        return super.hitTest(point, with: event)
    }
    func attachSheetDriver(_ driver: VideoDetailContentSheetDriver?) {
        guard sheetDriver !== driver else { return }
        sheetDriver?.unregisterHeaderObserver(self)
        sheetDriver = driver
        if let driver {
            driver.registerHeaderObserver(self)
        } else if pausedHeaderSlideOffset != 0 || pausedCollapsedHeaderRatio != 0
            || interactivePlayingVisibleHeight != nil || isInteractivePlayingResizeActive
        {
            pausedHeaderSlideOffset = 0
            pausedCollapsedHeaderRatio = 0
            interactivePlayingVisibleHeight = nil
            updatePausedHeaderClipLayout()
        }
    }
    func setPageColorScheme(_ colorScheme: ColorScheme) {
        guard pageColorScheme != colorScheme else { return }
        pageColorScheme = colorScheme
        state.pageColorScheme = colorScheme
        updatePlayerFadeCoverColor()
    }
    func bindChapterInlineHost(_ host: VideoDetailSplitColumnOverlayController?, isAllowed: Bool) {
        state.chapterInlineHost = host
        let resolved = host != nil && isAllowed
        if state.allowsInlineChapters != resolved { state.allowsInlineChapters = resolved }
    }
    private func updatePlayerFadeCoverColor() {
        let style: UIUserInterfaceStyle =
            pageColorScheme.map { $0 == .dark ? .dark : .light } ?? traitCollection.userInterfaceStyle
        playerFadeCoverView.backgroundColor = UIColor(VideoDetailTheme.background).resolvedColor(
            with: UITraitCollection(userInterfaceStyle: style))
    }
    private func resolvedPausedMetrics(outerOffset: CGFloat, configuration: VideoDetailContentSheetConfiguration) -> (
        slide: CGFloat, ratio: CGFloat
    ) {
        guard configuration.isCompactStacked && configuration.isPausedCoverMode else { return (0, 0) }
        return (
            configuration.coverOffset(forOuterOffset: outerOffset),
            configuration.collapsedHeaderRatio(forOuterOffset: outerOffset)
        )
    }
    private func resolvedPlayingVisibleHeight(
        outerOffset: CGFloat, configuration: VideoDetailContentSheetConfiguration
    ) -> CGFloat? {
        guard configuration.isCompactStacked, !configuration.isPausedCoverMode, configuration.maxTravel > 0.5 else {
            return nil
        }
        return configuration.sheetTopY(forOuterOffset: outerOffset)
    }
    func applyPausedHeaderState(outerOffset: CGFloat, configuration: VideoDetailContentSheetConfiguration) {
        let (nextSlide, nextRatio) = resolvedPausedMetrics(outerOffset: outerOffset, configuration: configuration)
        let nextPlayingHeight = resolvedPlayingVisibleHeight(outerOffset: outerOffset, configuration: configuration)
        let playingHeightChanged: Bool = switch (interactivePlayingVisibleHeight, nextPlayingHeight) {
        case (nil, nil): false
        case let (lhs?, rhs?): abs(lhs - rhs) > 0.01
        default: true
        }
        let expectedHidden = nextRatio >= 0.995
        guard
            playingHeightChanged || abs(pausedHeaderSlideOffset - nextSlide) > 0.01
                || abs(pausedCollapsedHeaderRatio - nextRatio) > 0.002
                || (nextSlide == 0 && pausedHeaderSlideOffset != 0)
                || (nextRatio == 0 && pausedCollapsedHeaderRatio != 0)
                || (nextRatio >= 1 && pausedCollapsedHeaderRatio < 1)
                || playerClipContainerView.isHidden != expectedHidden
        else { return }
        pausedHeaderSlideOffset = nextSlide
        pausedCollapsedHeaderRatio = nextRatio
        interactivePlayingVisibleHeight = nextPlayingHeight
        updatePausedHeaderClipLayout(isAnimatedStep: false)
    }
    func animatePausedHeaderStep(outerOffset: CGFloat, configuration: VideoDetailContentSheetConfiguration) {
        let (nextSlide, nextRatio) = resolvedPausedMetrics(outerOffset: outerOffset, configuration: configuration)
        pausedHeaderSlideOffset = nextSlide
        pausedCollapsedHeaderRatio = nextRatio
        interactivePlayingVisibleHeight = resolvedPlayingVisibleHeight(
            outerOffset: outerOffset, configuration: configuration)
        updatePausedHeaderClipLayout(isAnimatedStep: true)
    }
    private func resetInteractivePlayingResizeIfNeeded() {
        guard isInteractivePlayingResizeActive else { return }
        isInteractivePlayingResizeActive = false
        surfaceHostView.setInteractiveMetalResizeDeferred(false)
        if surfaceHostView.transform != .identity { surfaceHostView.transform = .identity }
        if playbackTransitionImageView.transform != .identity { playbackTransitionImageView.transform = .identity }
        if playerClipContainerView.backgroundColor != .clear { playerClipContainerView.backgroundColor = .clear }
        if interactivePlayingResizeOverlayAlpha != 1 {
            interactivePlayingResizeOverlayAlpha = 1
            applyEffectiveOverlayAlpha()
        }
    }
    private func updatePausedHeaderClipLayout(isAnimatedStep: Bool = false) {
        if isContentLoanedToFullscreenStage { return }
        let isFullscreenOrRotating =
            rotationCoordinator.isTransitioning || rotationCoordinator.layoutLandscape
            || rotationCoordinator.isPortraitFullscreen || rotationCoordinator.isInPlaceFullscreen
        let targetPlayingHeight = isFullscreenOrRotating ? nil : interactivePlayingVisibleHeight
        if let visibleHeight = targetPlayingHeight, bounds.width > 1, bounds.height > 1,
            abs(visibleHeight - bounds.height) > 0.5
        {
            if !isInteractivePlayingResizeActive {
                isInteractivePlayingResizeActive = true
                surfaceHostView.setInteractiveMetalResizeDeferred(true)
            }
            if playerClipContainerView.isHidden { playerClipContainerView.isHidden = false }
            if playerClipContainerView.alpha != 1 { playerClipContainerView.alpha = 1 }
            if playerClipContainerView.backgroundColor != .black { playerClipContainerView.backgroundColor = .black }
            if !playerFadeCoverView.isHidden { playerFadeCoverView.isHidden = true }
            if playerFadeCoverView.alpha != 0 { playerFadeCoverView.alpha = 0 }
            let targetClipFrame = CGRect(x: 0, y: 0, width: bounds.width, height: max(visibleHeight, 0))
            if playerClipContainerView.frame != targetClipFrame { playerClipContainerView.frame = targetClipFrame }
            if playerContentContainerView.bounds != bounds { playerContentContainerView.bounds = bounds }
            let targetCenter = CGPoint(x: bounds.midX, y: bounds.midY)
            if playerContentContainerView.center != targetCenter { playerContentContainerView.center = targetCenter }
            if playerContentContainerView.transform != .identity { playerContentContainerView.transform = .identity }
            let aspect =
                state.videoAspectRatio.isFinite && state.videoAspectRatio > 0.05
                ? state.videoAspectRatio : (9.0 / 16.0)
            let baseFitH = min(bounds.height, bounds.width / aspect)
            let targetFitH = min(max(visibleHeight, 1), bounds.width / aspect)
            let scale = baseFitH > 1 ? (targetFitH / baseFitH) : (max(visibleHeight, 1) / max(bounds.height, 1))
            let dy = (visibleHeight - bounds.height) * 0.5
            let videoTransform = CGAffineTransform(translationX: 0, y: dy).scaledBy(x: scale, y: scale)
            surfaceHostView.transform = videoTransform
            playbackTransitionImageView.transform = videoTransform
            let nextOverlayAlpha = max(0, 1 - min(abs(visibleHeight - bounds.height) / 28, 1))
            if abs(interactivePlayingResizeOverlayAlpha - nextOverlayAlpha) > 0.005
                || (nextOverlayAlpha == 0 && interactivePlayingResizeOverlayAlpha != 0)
            {
                interactivePlayingResizeOverlayAlpha = nextOverlayAlpha
                applyEffectiveOverlayAlpha()
            }
            return
        }
        resetInteractivePlayingResizeIfNeeded()
        let clampedSlide: CGFloat = isFullscreenOrRotating ? 0 : min(max(pausedHeaderSlideOffset, 0), bounds.height)
        let effectiveHeaderRatio: CGFloat = isFullscreenOrRotating ? 0 : pausedCollapsedHeaderRatio
        let isInteracting = isAnimatedStep || (sheetDriver?.isActivelyTransitioning == true)
        let suppressesCollapsedAccessibility = effectiveHeaderRatio >= 0.85
        if !isInteracting, accessibilityElementsHidden != suppressesCollapsedAccessibility {
            accessibilityElementsHidden = suppressesCollapsedAccessibility
        }
        if !isInteracting, playerClipContainerView.accessibilityElementsHidden != suppressesCollapsedAccessibility {
            playerClipContainerView.accessibilityElementsHidden = suppressesCollapsedAccessibility
        }
        let rawFade = min(max((effectiveHeaderRatio - 0.68) / 0.30, 0), 1)
        let fadeAlpha = rawFade * rawFade * (3 - 2 * rawFade)
        let clipFadeRaw = min(max((effectiveHeaderRatio - 0.94) / 0.055, 0), 1)
        let targetClipAlpha = 1 - clipFadeRaw * clipFadeRaw * (3 - 2 * clipFadeRaw)
        let hidesFullyObscuredPlayer = !isAnimatedStep && effectiveHeaderRatio >= 0.995
        if playerClipContainerView.isHidden != hidesFullyObscuredPlayer {
            playerClipContainerView.isHidden = hidesFullyObscuredPlayer
        }
        if abs(playerClipContainerView.alpha - targetClipAlpha) > 0.002
            || (targetClipAlpha >= 1 && playerClipContainerView.alpha != 1)
            || (targetClipAlpha <= 0 && playerClipContainerView.alpha != 0)
        {
            playerClipContainerView.alpha = targetClipAlpha
        }
        let shouldShowFadeCover = fadeAlpha > 0.002 || (isInteracting && !playerFadeCoverView.isHidden)
        if playerFadeCoverView.isHidden != !shouldShowFadeCover { playerFadeCoverView.isHidden = !shouldShowFadeCover }
        if abs(playerFadeCoverView.alpha - fadeAlpha) > 0.002 || (fadeAlpha == 0 && playerFadeCoverView.alpha != 0)
            || (fadeAlpha >= 1 && playerFadeCoverView.alpha != 1)
        {
            playerFadeCoverView.alpha = fadeAlpha
        }
        if playerClipContainerView.frame != bounds { playerClipContainerView.frame = bounds }
        if !isContentLoanedToFullscreenStage {
            if playerContentContainerView.bounds != bounds { playerContentContainerView.bounds = bounds }
            if playerFadeCoverView.bounds != bounds { playerFadeCoverView.bounds = bounds }
            let targetCenter = CGPoint(x: bounds.midX, y: bounds.midY)
            if playerContentContainerView.center != targetCenter { playerContentContainerView.center = targetCenter }
            if playerFadeCoverView.center != targetCenter { playerFadeCoverView.center = targetCenter }
            let targetTy: CGFloat = (clampedSlide <= 0.5 ? 0 : -clampedSlide) + portraitFeedPagingOffset
            layoutPortraitFeedNeighbor()
            let targetTransform: CGAffineTransform =
                targetTy == 0 ? .identity : CGAffineTransform(translationX: 0, y: targetTy)
            if abs(playerContentContainerView.transform.ty - targetTy) > 0.01
                || playerContentContainerView.transform.a != 1 || playerContentContainerView.transform.d != 1
            {
                playerContentContainerView.transform = targetTransform
            }
            if abs(playerFadeCoverView.transform.ty - targetTy) > 0.01
                || playerFadeCoverView.transform.a != 1 || playerFadeCoverView.transform.d != 1
            {
                playerFadeCoverView.transform = targetTransform
            }
            applyPortraitFeedVideoLift()
        }
    }
    var fullscreenGeometryTraceFields: String {
        func renderLayer(in layer: CALayer, depth: Int = 0) -> CALayer? {
            guard depth < 12, !layer.isHidden else { return nil }
            if layer is CAMetalLayer || layer is AVPlayerLayer { return layer }
            return layer.sublayers?.lazy.compactMap { renderLayer(in: $0, depth: depth + 1) }.first
        }
        let describe = VideoFullscreenGeometryTrace.describe
        let rendered = renderLayer(in: surfaceHostView.layer)
        let metal = rendered as? CAMetalLayer
        let snapshot = !playbackTransitionImageView.isHidden && playbackTransitionImageView.alpha > 0
        let pipeline = state.playerViewModel.engineDiagnostics.playbackPipeline.rawValue
        return "pipe=\(pipeline) loan=\(isContentLoanedToFullscreenStage ? 1 : 0) still=\(snapshot ? 1 : 0)"
            + " inlineClip=\(describe(playerClipContainerView.layer)) content=\(describe(playerContentContainerView.layer))"
            + " video=\(describe(surfaceHostView.layer))"
            + " render=\(rendered.map(describe) ?? "-")"
            + " requestPx=\(metal.map { "\($0.drawableSize.width)x\($0.drawableSize.height)" } ?? "-")"
            + " gravity=\(rendered?.contentsGravity.rawValue ?? "-")"
    }
    func loanContentContainerForFullscreenStage() -> UIView? {
        guard !isTornDown, !isSurfaceBindingSuppressedForExit else { return nil }
        isContentLoanedToFullscreenStage = true
        if !state.isFullscreenStageLoaned { state.isFullscreenStageLoaned = true }
        cancelLiveStandbyHandoffInvalidationObservation()
        portraitFeedPagingViews?.clearStandbyPreview()
        restoreNeighborToClipContainerIfNeeded()
        detailViewModel?.clearPortraitFeedStandby()
        resetPortraitFeedPagingOverlayAlpha(animated: false)
        detailViewModel?.portraitFeedTopToolbarModel.update(
            isPortraitFeedActive: false, isSwipeFeedMode: false, showsHomePageSwitcher: false, isVisible: false,
            interactionCounts: nil)
        resetInteractivePlayingResizeIfNeeded()
        playerContentContainerView.layer.removeAllAnimations()
        playerContentContainerView.transform = .identity
        resetPortraitFeedVideoLift()
        playerClipContainerView.alpha = 1
        playerContentContainerView.isHidden = false
        playerContentContainerView.alpha = 1
        syncNativeDanmakuLayoutContext()
        return playerContentContainerView
    }
    func reclaimContentContainerFromFullscreenStage() {
        guard isContentLoanedToFullscreenStage else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        UIView.performWithoutAnimation {
            isContentLoanedToFullscreenStage = false
            if state.isFullscreenStageLoaned { state.isFullscreenStageLoaned = false }
            resetInteractivePlayingResizeIfNeeded()
            playerClipContainerView.applyReclaimedPlayerBounds(bounds)
            playerClipContainerView.isHidden = false
            playerClipContainerView.alpha = 1
            playerContentContainerView.autoresizingMask = []
            playerContentContainerView.transform = .identity
            playerContentContainerView.isHidden = false
            playerContentContainerView.alpha = 1
            if playerContentContainerView.superview !== playerClipContainerView {
                playerClipContainerView.insertSubview(playerContentContainerView, belowSubview: playerFadeCoverView)
            }
            playerContentContainerView.applyReclaimedPlayerBounds(playerClipContainerView.bounds)
            if canMutateBoundPlayer {
                // The window may commit the reparent before a second Auto Layout pass. Move the actual
                // picture, not just its clipping container, to the inline geometry in this transaction.
                surfaceHostView.applyReclaimedPictureGeometry(in: playerContentContainerView.bounds)
            }
            playerContentContainerView.layoutIfNeeded()
            syncNativeDanmakuLayoutContext()
            setNeedsLayout()
            layoutIfNeeded()
            if canMutateBoundPlayer { surfaceHostView.refreshLayoutImmediately() }
        }
    }
    private func applyEffectiveOverlayAlpha() {
        let baseAlpha = PortraitFeedPagingOverlayFadePolicy.effectiveOverlayAlpha(
            isTransitionChromeHidden: isTransitionChromeHidden,
            pagingOverlayAlpha: portraitFeedPagingOverlayAlpha)
        overlayHostingController.view.alpha = baseAlpha * interactivePlayingResizeOverlayAlpha
    }
    private func resetPortraitFeedPagingOverlayAlpha(animated: Bool = false) {
        portraitFeedPagingOverlayFadeGeneration &+= 1
        portraitFeedPagingInitialOverlayAlpha = 1
        let updates = {
            self.portraitFeedPagingOverlayAlpha = 1
            self.applyEffectiveOverlayAlpha()
        }
        if animated {
            let reducesMotion = UIAccessibility.isReduceMotionEnabled
            UIView.animate(
                withDuration: PortraitFeedPagingOverlayFadePolicy.fadeInDuration(reducesMotion: reducesMotion),
                delay: 0,
                options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction],
                animations: updates)
        } else {
            UIView.performWithoutAnimation {
                self.overlayHostingController.view.layer.removeAnimation(forKey: "opacity")
                updates()
            }
        }
    }
    private func schedulePortraitFeedPagingOverlayReveal() {
        portraitFeedPagingOverlayFadeGeneration &+= 1
        let generation = portraitFeedPagingOverlayFadeGeneration
        UIView.performWithoutAnimation {
            self.portraitFeedPagingOverlayAlpha = 0
            self.applyEffectiveOverlayAlpha()
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isTornDown, !self.isPortraitFeedPagingInteractive,
                !self.isContentLoanedToFullscreenStage, self.portraitFeedPagingOverlayFadeGeneration == generation
            else { return }
            let reducesMotion = UIAccessibility.isReduceMotionEnabled
            UIView.animate(
                withDuration: PortraitFeedPagingOverlayFadePolicy.fadeInDuration(reducesMotion: reducesMotion),
                delay: reducesMotion ? 0 : PortraitFeedPagingOverlayFadePolicy.commitFadeInDelay,
                options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]
            ) {
                self.portraitFeedPagingOverlayAlpha = 1
                self.applyEffectiveOverlayAlpha()
            }
        }
    }
    func setTransitionChromeHidden(_ hidden: Bool, animated: Bool, duration: TimeInterval = 0.14) {
        guard !isTornDown else { return }
        let usesCustomOverlay = libraryStore.usesCustomPlaybackControlsOverlay
        isTransitionChromeHidden = hidden
        overlayHostingController.view.isUserInteractionEnabled = !hidden && usesCustomOverlay
        surfaceHostView.isUserInteractionEnabled = !hidden && !usesCustomOverlay
        let updates = {
            self.applyEffectiveOverlayAlpha()
        }
        if animated && duration > 0 {
            UIView.animate(
                withDuration: duration,
                delay: 0,
                options: [.beginFromCurrentState, .allowUserInteraction],
                animations: updates
            )
        } else {
            UIView.performWithoutAnimation(updates)
        }
    }
    @discardableResult private func reconcileFullscreenBoundsIfNeeded() -> Bool {
        guard !isContentLoanedToFullscreenStage else { return false }
        guard !rotationCoordinator.isTransitioning else { return false }
        guard
            rotationCoordinator.isLandscape || rotationCoordinator.isPortraitFullscreen
                || rotationCoordinator.isInPlaceFullscreen
        else { return false }
        guard let window else { return false }
        let windowSize = window.bounds.size
        guard windowSize.width > 1, windowSize.height > 1 else { return false }
        let currentSize = bounds.size
        let isSwapped =
            abs(currentSize.width - windowSize.height) <= 1 && abs(currentSize.height - windowSize.width) <= 1
            && currentSize != windowSize
        let expectsFullWindow =
            rotationCoordinator.isPortraitFullscreen || rotationCoordinator.isInPlaceFullscreen
            || (rotationCoordinator.isLandscape && windowSize.width > windowSize.height)
        guard isSwapped || expectsFullWindow, let superview else { return false }
        let target = superview.convert(window.bounds, from: window)
        let hasFrameMismatch =
            abs(frame.minX - target.minX) > 0.5 || abs(frame.minY - target.minY) > 0.5
            || abs(frame.width - target.width) > 0.5 || abs(frame.height - target.height) > 0.5
        let hasPendingLayerAnimations = !(layer.animationKeys()?.isEmpty ?? true)
        guard hasFrameMismatch || hasPendingLayerAnimations else { return false }
        UIView.performWithoutAnimation {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            removeLayerAnimationsRecursively()
            frame = target
            CATransaction.commit()
        }
        return true
    }
    func attach(to parent: UIViewController) {
        guard canMutateBoundPlayer, overlayHostingController.parent == nil else { return }
        overlayOriginalParent = parent
        parent.addChild(overlayHostingController)
        overlayHostingController.didMove(toParent: parent)
    }
    func prepareForMiniPlayerExitIfDismantled() {
        guard !isTornDown, let detailViewModel, !detailViewModel.isAwaitingRelatedVideoReturnPlayback else { return }
        let isRemovedFromStack = detailViewModel.isRouteRemovedFromNavigationStack?() ?? true
        guard isRemovedFromStack else { return }
        detailViewModel.markExitingVideoDetailRoute()
        let preferredWindow = window
        let frameInWindow = bounds.width > 16 ? convert(bounds, to: preferredWindow) : nil
        _ = detailViewModel.handoffToSystemMiniPlayerIfEligible(
            preferredFrameInWindow: frameInWindow, preferredWindow: preferredWindow)
    }
    func tearDown() {
        guard !isTornDown else { return }
        if isContentLoanedToFullscreenStage {
            reclaimContentContainerFromFullscreenStage()
        }
        isTornDown = true
        attachSheetDriver(nil)
        let playerVC = surfaceHostView.nativePlayerViewController
        if overlayHostingController.parent != nil {
            overlayHostingController.willMove(toParent: nil)
            overlayHostingController.removeFromParent()
        }
        if playerVC.presentingViewController != nil { playerVC.dismiss(animated: false) }
        restoreSuppressedNativeFullscreenButtonIfNeeded()
        nativeInlineExitFullscreenButton?.removeFromSuperview()
        nativeInlineExitFullscreenButton = nil
        nativeControlsVisibilitySynchronizer?.invalidate()
        nativeControlsVisibilitySynchronizer = nil
        nativeFullScreenPresentationCancellable = nil
        cancelRotationChromePrewarm()
        cancellables.removeAll()
        playbackTransitionImageView.image = nil
        playbackTransitionImageView.isHidden = true
        playbackTransitionImageView.removeFromSuperview()
        tearDownPortraitFeedPaging()
        surfaceHostView.tearDown()
        surfaceHostView.removeFromSuperview()
        nativeDanmakuController.stop()
        nativeDanmakuController.containerView.removeFromSuperview()
        overlayHostingController.rootView = AnyView(EmptyView())
        overlayHostingController.willMove(toParent: nil)
        overlayHostingController.view.removeFromSuperview()
        overlayHostingController.removeFromParent()
    }
    func requestPlaybackControlsHideForRotation() {
        playbackControlsVisibility.hideForRotation()
        state.requestPlaybackControlsHideForRotation()
    }
    #if DEBUG
        var playbackControlsVisibilityForTesting: PlayerPlaybackControlsVisibilityModel { playbackControlsVisibility }
        func revealPlaybackControlsForTesting() { state.requestPlaybackControlsRevealForTesting() }
    #endif
    func setBareSurfaceTransitionActive(_ active: Bool, retainsChromeTree: Bool = false) {
        guard
            state.isBareSurfaceTransitionActive != active
                || state.retainsChromeDuringBareSurfaceTransition != retainsChromeTree
        else { return }
        cancelRotationChromePrewarm()
        overlayState.setBareSurfaceTransitionActive(active)
        experimentState.setBareSurfaceTransitionActive(active)
        state.setBareSurfaceTransitionActive(active, retainsChromeTree: retainsChromeTree)
        UIView.performWithoutAnimation {
            overlayHostingController.view.isHidden = false
            let usesCustomOverlay = libraryStore.usesCustomPlaybackControlsOverlay
            overlayHostingController.view.isUserInteractionEnabled = !active && usesCustomOverlay
            surfaceHostView.isUserInteractionEnabled = !active && !usesCustomOverlay
        }
    }
    func refreshLayoutImmediately() {
        guard canMutateBoundPlayer else { return }
        UIView.performWithoutAnimation {
            setNeedsLayout()
            layoutIfNeeded()
            surfaceHostView.refreshLayoutImmediately()
            if !state.isBareSurfaceTransitionActive {
                overlayHostingController.view.setNeedsLayout()
                overlayHostingController.view.layoutIfNeeded()
            }
        }
    }
    func prewarmRotationChrome() {
        let isPortraitFeedActive = detailViewModel?.isPortraitFeedPresentationActive == true
        guard !isRotationChromePrewarming, !state.isBareSurfaceTransitionActive,
            PortraitFeedChromePolicy.shouldPrewarmRotationChrome(isPortraitFeedActive: isPortraitFeedActive)
        else { return }
        isRotationChromePrewarmed = false
        isRotationChromePrewarming = true
        rotationChromePrewarmGeneration &+= 1
        let generation = rotationChromePrewarmGeneration
        let prewarmLandscape = !rotationCoordinator.isLandscape
        UIView.performWithoutAnimation {
            state.setBareSurfaceTransitionActive(true, retainsChromeTree: true)
            rotationCoordinator.beginChromePrewarm(for: prewarmLandscape)
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isRotationChromePrewarming, self.rotationChromePrewarmGeneration == generation else {
                return
            }
            self.layoutRotationChromePrewarm()
            UIView.performWithoutAnimation { self.rotationCoordinator.endChromePrewarm() }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isRotationChromePrewarming, self.rotationChromePrewarmGeneration == generation
                else { return }
                self.layoutRotationChromePrewarm()
                UIView.performWithoutAnimation {
                    self.state.setBareSurfaceTransitionActive(false, retainsChromeTree: true)
                }
                self.isRotationChromePrewarming = false
                self.isRotationChromePrewarmed = true
            }
        }
    }
    func cancelRotationChromePrewarm() {
        guard isRotationChromePrewarming else { return }
        rotationChromePrewarmGeneration &+= 1
        isRotationChromePrewarming = false
        UIView.performWithoutAnimation {
            rotationCoordinator.endChromePrewarm()
            state.setBareSurfaceTransitionActive(false, retainsChromeTree: true)
        }
    }
    func ensurePlayerSurfaceBoundIfAllowed() {
        guard canMutateBoundPlayer, !didBindPlayerSurface else { return }
        didBindPlayerSurface = true
        let playerViewModel = state.playerViewModel
        playerViewModel.setBackgroundPlaybackEnabled(libraryStore.backgroundPlaybackEnabled)
        playerViewModel.setAutomaticPictureInPictureFromInlineAllowed(libraryStore.pictureInPictureEnabled)
        surfaceHostView.bindInitialSurfaceIfNeeded()
        bindNativeFullScreenPresentation(for: playerViewModel)
        if libraryStore.usesSystemNativePlaybackControlsUI { installNativeSystemControlsAccessoriesIfNeeded() }
    }
    func setPlayerViewModel(_ playerViewModel: PlayerStateViewModel) {
        guard canMutateBoundPlayer, state.playerViewModel !== playerViewModel else { return }
        didBindPlayerSurface = true
        state.playerViewModel = playerViewModel
        if let detailViewModel {
            nativeDanmakuController.bind(store: detailViewModel.danmakuRenderStore, playerViewModel: playerViewModel) {
                [weak detailViewModel] playbackTime, underLoad in
                detailViewModel?.updateDanmakuPlaybackTime(playbackTime, underLoad: underLoad)
            }
        }
        syncNativeDanmakuLayoutContext()
        bindNativeFullScreenPresentation(for: playerViewModel)
        playerViewModel.setBackgroundPlaybackEnabled(libraryStore.backgroundPlaybackEnabled)
        surfaceHostView.setPlayerViewModel(playerViewModel)
        surfaceHostView.setPictureInPictureEnabled(
            libraryStore.allowsPictureInPictureController && !playerViewModel.isAudioOnlyPlayback,
            allowsAutomaticInline: libraryStore.pictureInPictureEnabled)
        applyNativePlaybackControlsSettings()
    }
    private func applyNativePlaybackControlsSettings() {
        guard canMutateBoundPlayer else { return }
        let usesNativeSurface = libraryStore.usesNativePlaybackSurface
        let usesSystemControlsUI = libraryStore.usesSystemNativePlaybackControlsUI
        let usesCustomOverlay = libraryStore.usesCustomPlaybackControlsOverlay
        surfaceHostView.setNativePlaybackControlsOptions(
            prefersNativePlaybackSurface: usesNativeSurface, showsPlaybackControls: usesSystemControlsUI,
            showsPlaybackSpeeds: true, enablesNativeSurfaceGestures: usesNativeSurface && !usesCustomOverlay,
            allowsPictureInPicturePlayback: nil)
        let bareTransitionActive = state.isBareSurfaceTransitionActive
        overlayHostingController.view.isUserInteractionEnabled = !bareTransitionActive && usesCustomOverlay
        surfaceHostView.isUserInteractionEnabled = !bareTransitionActive && !usesCustomOverlay
        if usesSystemControlsUI { installNativeSystemControlsAccessoriesIfNeeded() }
        if didInstallNativeSystemControlsAccessories {
            nativeOptionsContainerView?.isHidden = !usesSystemControlsUI
            if !usesSystemControlsUI {
                nativeOptionsContainerView?.isUserInteractionEnabled = false
                syncNativeInlineExitFullscreenButton(controlsAlpha: 0, isInteractive: false)
            }
            let playerVC = surfaceHostView.nativePlayerViewController
            playerVC.viewIfLoaded?.setNeedsLayout()
            playerVC.viewIfLoaded?.layoutIfNeeded()
            updateNativeOptionsButtonPosition(for: playerVC)
            nativeControlsVisibilitySynchronizer?.rebind()
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isTornDown else { return }
                let vc = self.surfaceHostView.nativePlayerViewController
                vc.viewIfLoaded?.layoutIfNeeded()
                self.updateNativeOptionsButtonPosition(for: vc)
                self.nativeControlsVisibilitySynchronizer?.rebind()
            }
        }
    }
    func setVideoGravity(_ gravity: AVLayerVideoGravity) {
        guard canMutateBoundPlayer else { return }
        videoGravity = gravity
        updatePlaybackTransitionContentMode()
        surfaceHostView.setVideoGravity(gravity)
    }
    private func updatePlaybackTransition(snapshot: PlaybackTransitionSnapshot?, opacity: Double) {
        guard !isTornDown else { return }
        UIView.performWithoutAnimation {
            guard let snapshot, opacity > 0 else {
                playbackTransitionImageView.isHidden = true
                playbackTransitionImageView.image = nil
                return
            }
            playbackTransitionImageView.image = snapshot.image
            playbackTransitionIsVideoFrame = snapshot.isVideoFrame
            updatePlaybackTransitionContentMode()
            playbackTransitionImageView.alpha = CGFloat(min(opacity, 1))
            playbackTransitionImageView.isHidden = false
        }
    }
    private func updatePlaybackTransitionContentMode() {
        if !playbackTransitionIsVideoFrame || videoGravity == .resizeAspect {
            playbackTransitionImageView.contentMode = .scaleAspectFit
        } else if videoGravity == .resizeAspectFill {
            playbackTransitionImageView.contentMode = .scaleAspectFill
        } else {
            playbackTransitionImageView.contentMode = .scaleToFill
        }
    }
    func setDanmakuCanvasSize(_ size: CGSize?) {
        guard state.danmakuCanvasSize != size else { return }
        state.danmakuCanvasSize = size
        syncNativeDanmakuLayoutContext()
        #if DEBUG
            state.playerViewModel.onVideoDetailPlaybackDiagnosticLayoutEvent?(.danmakuCanvasConfigured)
        #endif
    }
    func setVideoAspectRatio(_ aspectRatio: CGFloat) {
        guard aspectRatio > 0.1, abs(state.videoAspectRatio - aspectRatio) > 0.001 else { return }
        state.videoAspectRatio = aspectRatio
        syncNativeDanmakuLayoutContext()
        if portraitFeedPagingViews != nil, !isContentLoanedToFullscreenStage {
            applyPortraitFeedVideoLift()
        }
    }
    private func bindNativeDanmakuLayoutContext(detailViewModel _: VideoDetailViewModel) {
        rotationCoordinator.objectWillChange.sink { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncNativeDanmakuLayoutContext()
            }
        }.store(in: &cancellables)
        state.$videoAspectRatio.removeDuplicates().sink { [weak self] aspectRatio in
            self?.syncNativeDanmakuLayoutContext(videoAspectRatioOverride: aspectRatio)
            if self?.portraitFeedPagingViews != nil { self?.setNeedsLayout() }
        }.store(in: &cancellables)
        state.$danmakuCanvasSize.removeDuplicates().sink { [weak self] canvasSize in
            self?.syncNativeDanmakuLayoutContext(danmakuCanvasSizeOverride: .some(canvasSize))
        }.store(in: &cancellables)
        state.$isFullscreenStageLoaned.removeDuplicates().sink { [weak self] _ in
            self?.syncNativeDanmakuLayoutContext()
        }.store(in: &cancellables)
        overlayState.$snapshot
            .map { $0.playbackContentMode == .audioOnly }
            .removeDuplicates()
            .sink { [weak self] isAudioOnly in
                self?.syncNativeDanmakuLayoutContext(isAudioOnlyOverride: isAudioOnly)
            }.store(in: &cancellables)
        syncNativeDanmakuLayoutContext()
    }
    private func syncNativeDanmakuLayoutContext(
        videoAspectRatioOverride: CGFloat? = nil,
        danmakuCanvasSizeOverride: CGSize?? = nil,
        isAudioOnlyOverride: Bool? = nil
    ) {
        let isAudioOnly = isAudioOnlyOverride ?? (overlayState.snapshot.playbackContentMode == .audioOnly)
        let resolved = VideoDetailNativeDanmakuLayoutPolicy.resolve(
            VideoDetailNativeDanmakuLayoutContextInput(
                prewarmLandscape: rotationCoordinator.prewarmLandscape,
                isLandscape: rotationCoordinator.isLandscape,
                layoutLandscape: rotationCoordinator.layoutLandscape,
                isPortraitFullscreen: rotationCoordinator.isPortraitFullscreen,
                isInPlaceFullscreen: rotationCoordinator.isInPlaceFullscreen,
                isFullscreenStageLoaned: isContentLoanedToFullscreenStage || state.isFullscreenStageLoaned,
                isNativeFullScreenPresented: state.playerViewModel.isNativeFullScreenPresented,
                storedLogicalCanvasSize: danmakuCanvasSizeOverride ?? state.danmakuCanvasSize))
        nativeDanmakuController.updateLayoutContext(
            usesLandscapePlaybackChrome: resolved.usesLandscapePlaybackChrome,
            isPortraitFullscreen: rotationCoordinator.isPortraitFullscreen,
            isFullscreenActive: resolved.isFullscreenActive,
            logicalCanvasSize: resolved.logicalCanvasSize,
            videoAspectRatio: videoAspectRatioOverride ?? state.videoAspectRatio,
            isLayoutTransitioning: rotationCoordinator.isSystemRotationTransitioning,
            isAudioOnlyPlayback: isAudioOnly)
    }
    func setCollapsedChromeActive(_ active: Bool) {
        guard state.isCollapsedChromeActive != active else { return }
        state.isCollapsedChromeActive = active
    }
    private func layoutRotationChromePrewarm() {
        overlayHostingController.view.setNeedsLayout()
        overlayHostingController.view.layoutIfNeeded()
    }
}

extension VideoDetailShellSurfaceHost: PlayerSurfaceHosting {
    var surfaceView: UIView { self }
    func setLandscape(_: Bool) {}
    func setPortraitFullscreen(_: Bool) {}
}

private struct VideoDetailShellOverlaySnapshot: Equatable {
    var historyVideo: VideoItem
    var recordsPlaybackHistory = true
    var selectedCID: Int?
    var historyCID: Int?
    var historyDuration: TimeInterval?
    var isDanmakuEnabled = true
    var isSwitchingPlayQuality = false
    var playbackContentMode: PlayerPlaybackContentMode = .video
    var isSwitchingVideoListenMode = false
    init(
        detail: VideoItem, recordsPlaybackHistory: Bool, selectedCID: Int?, isDanmakuEnabled: Bool,
        isSwitchingPlayQuality: Bool, playbackContentMode: PlayerPlaybackContentMode, isSwitchingVideoListenMode: Bool
    ) {
        self.historyVideo = detail
        self.recordsPlaybackHistory = recordsPlaybackHistory
        self.selectedCID = selectedCID
        self.historyCID = recordsPlaybackHistory ? (selectedCID ?? detail.cid) : nil
        self.historyDuration = detail.duration.map(TimeInterval.init)
        self.isDanmakuEnabled = isDanmakuEnabled
        self.isSwitchingPlayQuality = isSwitchingPlayQuality
        self.playbackContentMode = playbackContentMode
        self.isSwitchingVideoListenMode = isSwitchingVideoListenMode
    }
}

@MainActor private final class VideoDetailShellOverlayState: ObservableObject {
    @Published private(set) var snapshot: VideoDetailShellOverlaySnapshot
    private var isBareSurfaceTransitionActive = false
    private var pendingSnapshot: VideoDetailShellOverlaySnapshot?
    private weak var experimentState: VideoDetailPerformanceExperimentState?
    private var cancellables = Set<AnyCancellable>()
    init(detailViewModel: VideoDetailViewModel, experimentState: VideoDetailPerformanceExperimentState) {
        self.experimentState = experimentState
        self.snapshot = VideoDetailShellOverlaySnapshot(
            detail: detailViewModel.detail,
            recordsPlaybackHistory: detailViewModel.playbackOptions.recordsPlaybackHistory,
            selectedCID: detailViewModel.selectedCID, isDanmakuEnabled: detailViewModel.isDanmakuEnabled,
            isSwitchingPlayQuality: detailViewModel.isSwitchingPlayQuality,
            playbackContentMode: detailViewModel.playbackContentMode,
            isSwitchingVideoListenMode: detailViewModel.isSwitchingVideoListenMode)
        let playbackSnapshotPublisher = Publishers.CombineLatest4(
            detailViewModel.$detail, detailViewModel.$selectedCID, detailViewModel.$isDanmakuEnabled,
            detailViewModel.$isSwitchingPlayQuality)
        let listenModePublisher = detailViewModel.$playbackContentMode.combineLatest(
            detailViewModel.$isSwitchingVideoListenMode)
        Publishers.CombineLatest(playbackSnapshotPublisher, listenModePublisher).map { playback, listenMode in
            let (detail, selectedCID, isDanmakuEnabled, isSwitchingPlayQuality) = playback
            let (playbackContentMode, isSwitchingVideoListenMode) = listenMode
            return VideoDetailShellOverlaySnapshot(
                detail: detail, recordsPlaybackHistory: detailViewModel.playbackOptions.recordsPlaybackHistory,
                selectedCID: selectedCID, isDanmakuEnabled: isDanmakuEnabled,
                isSwitchingPlayQuality: isSwitchingPlayQuality, playbackContentMode: playbackContentMode,
                isSwitchingVideoListenMode: isSwitchingVideoListenMode)
        }.removeDuplicates().sink { [weak self] snapshot in self?.receive(snapshot) }.store(in: &cancellables)
    }
    func setBareSurfaceTransitionActive(_ active: Bool) {
        guard isBareSurfaceTransitionActive != active else { return }
        isBareSurfaceTransitionActive = active
        if !active { flushPendingSnapshot() }
    }
    private func receive(_ nextSnapshot: VideoDetailShellOverlaySnapshot) {
        guard nextSnapshot != snapshot else { return }
        if isBareSurfaceTransitionActive {
            pendingSnapshot = nextSnapshot
            experimentState?.recordOverlayDeferred()
            return
        }
        snapshot = nextSnapshot
        experimentState?.recordOverlayPublish()
    }
    private func flushPendingSnapshot() {
        guard let pendingSnapshot else { return }
        self.pendingSnapshot = nil
        guard pendingSnapshot != snapshot else { return }
        snapshot = pendingSnapshot
        experimentState?.recordOverlayFlush()
    }
}

private struct SurfaceOnlyPlayerOverlayRoot: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appContentColorScheme) private var appContentColorScheme
    @Environment(\.colorScheme) private var inheritedColorScheme
    let detailViewModel: VideoDetailViewModel
    @ObservedObject var state: VideoDetailShellSurfaceHost.State
    let playbackControlsVisibility: PlayerPlaybackControlsVisibilityModel
    @ObservedObject var rotationCoordinator: PlaybackRotationCoordinator
    @ObservedObject var overlayState: VideoDetailShellOverlayState
    let experimentState: VideoDetailPerformanceExperimentState
    @ObservedObject var runtimeSettings: VideoDetailRuntimeSettingsStore
    let dependencies: AppDependencies
    let libraryStore: LibraryStore
    let onShowMoreControls: (@escaping () -> Void) -> Void
    let onDismissMoreControls: () -> Void
    let onToggleDanmaku: () -> Void
    let onShowDanmakuSettings: () -> Void
    let onOpenDanmakuComposer: () -> Void
    let onRequestFullscreen: () -> Void
    let onExitFullscreen: () -> Void
    let onOpenFullscreenComments: (() -> Void)?
    let onNavigateBack: (() -> Void)?
    let onReturnToOrigin: (() -> Void)?
    let onMinimizeToInAppMiniPlayer: (() -> Void)?
    @StateObject private var surfaceState: PlayerSurfaceStateModel
    @StateObject private var rotationTransitionSnapshotModel = PlayerRotationTransitionSnapshotModel()
    @StateObject private var seekTransitionSnapshotModel = PlayerRotationTransitionSnapshotModel()
    @StateObject private var appBackgroundRecoverySnapshotModel = PlayerRotationTransitionSnapshotModel()
    @StateObject private var seekPreviewBox = PlayerSeekPreviewModelBox()
    @StateObject private var playbackProgressCoordinator = PlayerPlaybackProgressCoordinator()
    private var seekPreviewModel: PlayerSeekPreviewModel { seekPreviewBox.model }
    @StateObject private var progressReporter = PlayerPlaybackProgressReporter()
    @State private var lastPreparedScrubProgress = -1.0
    @State private var isMoreControlsPresented = false
    @State private var fullscreenShelfMotion = FullscreenShelfMotionState()
    @State private var fullscreenShelfMotionGeneration: UInt64 = 0
    @State private var fullscreenPgcShelf: (identity: String, items: [VideoItem])?
    private var fullscreenPgcShelfIdentity: String? {
        let video = overlaySnapshot.historyVideo
        guard usesFullscreenChapterShelf, surfaceState.hasPresentedPlayback, video.isPGCEpisode, !viewModel.isTerminated else { return nil }
        return "\(video.bvid)|\(video.pgcEpisodeID ?? 0)|\(overlaySnapshot.selectedCID ?? 0)|\(detailViewModel.playbackAccountScope)|\(NetworkPathSnapshot.shared.networkGeneration)"
    }
    private var fullscreenPgcItems: [VideoItem] {
        guard let shelf = fullscreenPgcShelf, shelf.identity == fullscreenPgcShelfIdentity else { return [] }
        return shelf.items
    }
    private func loadFullscreenPgcShelf(identity: String?) async {
        guard let identity else { fullscreenPgcShelf = nil; return }
        guard fullscreenPgcShelf?.identity != identity else { return }
        let video = overlaySnapshot.historyVideo
        do {
            let season = try await detailViewModel.api.fetchPgcSeasonInfo(seasonID: video.pgcSeasonID, epID: video.pgcEpisodeID, priority: URLSessionTask.lowPriority)
            guard !Task.isCancelled, fullscreenPgcShelfIdentity == identity else { return }
            guard video.pgcSeasonID == nil || season.seasonID == nil || video.pgcSeasonID == season.seasonID else { return }
            let resolved = video.pgcSeasonID.map { season.withFallbackSeasonID($0) } ?? season
            let items = resolved.allPlayableEpisodes.compactMap { $0.videoItem(in: resolved) }.filter { ($0.pgcEpisodeID ?? 0) > 0 }
            guard items.contains(where: { $0.pgcEpisodeID == video.pgcEpisodeID }) else { return }
            fullscreenPgcShelf = (identity, items)
        } catch { /* existing detail/shelf stays available */ }
    }
    private var fullscreenShelfSelection: VideoDetailFullscreenShelfSection? { fullscreenShelfMotion.requestedSection }
    // Latch the optional narrow-window progress slot across a gesture so the
    // slider has exactly the same coordinates before, during and after its drag.
    @State private var retainedChapterProgressSlotWidth: CGFloat? = nil
    @State private var portraitMoreControlsRequestID: UUID?
    @State private var isMoreControlsButtonPressed = false
    @State private var isVideoListenQueuePresented = false
    @State private var isQualitySelectionPresented = false
    @State private var isPortraitCastPresented = false
    @State private var isPortraitCommentsPresented = false
    @State private var pendingPortraitCastAfterFullscreenExit = false
    @State private var pendingPortraitCastTask: Task<Void, Never>?
    @State private var hasSelectableSubtitleTracks = false
    @State private var showsFirstFrameTimingHUD = false
    @State private var firstFrameTimingRevision = 0
    @State private var isFirstFrameDiagnosticsSheetPresented = false
    @ObservedObject private var chapterStore: VideoChapterStore
    @State private var presentedChapterPicker: VideoChapterPresentationIdentity?
    @State private var presentedChapterSheet: VideoChapterSheetRequest?
    @State private var hasChapterBlockingCastRoute = false
    @State private var isSubtitleSelectionPresented = false
    @StateObject private var screenLockModel = PlayerFullscreenScreenLockModel()
    @State private var isScreenLocked = false
    @State private var isUserProgressScrubbing = false
    @State private var isIdleBottomBarDragging = false
    @State private var isEndedOverlayVisible = false
    @State private var portraitFeedDuoBarAxis: DuoBarAxisPreference
    @State private var portraitFeedVerticalRailTrailingInset: CGFloat = 0
    private var viewModel: PlayerStateViewModel { state.playerViewModel }
    private var speedBoostModel: PlayerSpeedBoostModel { viewModel.speedBoostModel }
    private var overlaySnapshot: VideoDetailShellOverlaySnapshot { overlayState.snapshot }
    private var isBareSurfaceTransitionActive: Bool { state.isBareSurfaceTransitionActive }
    private var retainsChromeDuringBareSurfaceTransition: Bool { state.retainsChromeDuringBareSurfaceTransition }
    private var isCollapsedChromeActive: Bool { state.isCollapsedChromeActive }
    private var videoAspectRatio: CGFloat { state.videoAspectRatio }
    private var danmakuCanvasSize: CGSize? { state.danmakuCanvasSize }
    private var isLandscape: Bool { rotationCoordinator.chromeLandscape }
    private var isPortraitFullscreen: Bool { rotationCoordinator.isPortraitFullscreen }
    /// The home portrait player (Issue #78): fullscreen while the phone is upright, with paging gestures.
    private var isPortraitFeedChromeActive: Bool {
        isPortraitFullscreen && !isLandscape && !isAudioOnlyPlayback && detailViewModel.isPortraitFeedPresentationActive
    }
    /// Unified minimal portrait layout (top `⌄`/`⚙️`, native `.bottomBar`, no inline playback button row, regular
    /// progress bar, and Option-A centered 「全屏观看」 pill for landscape sources). Applies to swipe-feed, home
    /// automatic portrait videos, home portrait mode, and detail portrait mode; vertical swiping stays gated by
    /// `allowsVerticalPaging`.
    private var isPortraitSwipeFeedActive: Bool {
        PortraitFeedChromePolicy.usesUnifiedPortraitToolbarLayout(
            isPortraitFeedActive: isPortraitFeedChromeActive,
            allowsVerticalPaging: detailViewModel.portraitFeed?.allowsVerticalPaging == true)
    }
    private func isPortraitFeedVerticalRailActive(for containerSize: CGSize = .zero) -> Bool {
        guard isPortraitSwipeFeedActive,
            let window = UIApplication.shared.playbackDetailForegroundKeyWindow
        else { return false }
        let resolvedSize = (containerSize.width > 1 && containerSize.height > 1) ? containerSize : window.bounds.size
        let idiom = window.traitCollection.userInterfaceIdiom
        let disablesVertical = AdaptiveLayoutPolicy.disablesDuoVerticalBar(
            for: window, containerSize: resolvedSize,
            userInterfaceIdiom: idiom,
            barAxis: portraitFeedDuoBarAxis)
        guard !disablesVertical else { return false }
        if AdaptiveLayoutPolicy.isDuoDisplay(containerSize: resolvedSize, userInterfaceIdiom: idiom) {
            return AdaptiveLayoutPolicy.supportsDuoNativeVerticalBar(
                containerSize: resolvedSize,
                userInterfaceIdiom: idiom)
        }
        return AdaptiveLayoutPolicy.usesVerticalTrailingChromeRail(for: window)
    }
    private func portraitFeedControlsTrailingInset(for containerSize: CGSize = .zero) -> CGFloat {
        PortraitFeedChromePolicy.swipeFeedTrailingClearance(
            usesVerticalRightRail: isPortraitFeedVerticalRailActive(for: containerSize),
            detectedTrailingSafeInset: portraitFeedVerticalRailTrailingInset)
    }
    private struct PortraitFeedTopToolbarSyncState: Equatable {
        let isActive: Bool
        let isSwipeFeedMode: Bool
        let showsHomePageSwitcher: Bool
        let isVisible: Bool
        let interactionCounts: PortraitFeedInteractionCounts?
    }
    private var portraitFeedTopToolbarSyncState: PortraitFeedTopToolbarSyncState {
        portraitFeedTopToolbarSyncState(controlsVisible: playbackControlsVisibility.acceptsHitTesting)
    }
    private func portraitFeedTopToolbarSyncState(controlsVisible: Bool) -> PortraitFeedTopToolbarSyncState {
        let isActive = isPortraitFeedChromeActive
            && !isBareSurfaceTransitionActive
            && !state.isFullscreenStageLoaned
            && !rotationCoordinator.isSystemRotationTransitioning
        let allowsVerticalPaging = detailViewModel.portraitFeed?.allowsVerticalPaging == true
        let isSwipeFeedMode = PortraitFeedChromePolicy.usesUnifiedPortraitToolbarLayout(
            isPortraitFeedActive: isActive,
            allowsVerticalPaging: allowsVerticalPaging)
        let showsHomePageSwitcher = PortraitFeedChromePolicy.showsHomePageSwitcher(
            isPortraitFeedActive: isActive,
            allowsVerticalPaging: allowsVerticalPaging)
        let isVisible = isActive
            && !isScreenLocked
            && keepsChromeMounted
            && !isCollapsedChromeActive
            && controlsVisible
            && !isUserProgressScrubbing
        let showsCounts = runtimeSettings.isBound
            ? runtimeSettings.showsActionCounts : libraryStore.showsVideoDetailActionCounts
        let counts = isSwipeFeedMode
            ? PortraitFeedInteractionCounts(enabled: showsCounts, stat: overlaySnapshot.historyVideo.stat) : nil
        return PortraitFeedTopToolbarSyncState(
            isActive: isActive, isSwipeFeedMode: isSwipeFeedMode, showsHomePageSwitcher: showsHomePageSwitcher,
            isVisible: isVisible, interactionCounts: counts)
    }
    private func bindPortraitFeedToolbarActions(to model: PortraitFeedTopToolbarModel) {
        let fallbackVideo = detailViewModel.detail
        model.onCollapse = onExitFullscreen
        model.onPrepareOpenDetailRoute = { [weak detailViewModel] in
            guard let detailViewModel else { return (fallbackVideo, nil) }
            let currentVideo = detailViewModel.detail
            let resume = detailViewModel.currentPlaybackResumeTime()
            detailViewModel.markRelatedVideoNavigation()
            return (currentVideo, resume > 0.25 ? resume : nil)
        }
        model.onPrepareExitToRootPage = { [weak detailViewModel] in
            detailViewModel?.markExitingVideoDetailRoute()
            detailViewModel?.stopPlaybackForNavigation()
        }
        model.onPreparePushOverlayRoute = { [weak detailViewModel] in
            detailViewModel?.markRelatedVideoNavigation()
        }
        model.onCast = presentCast
        model.onShowMoreControls = presentMoreControls
        model.onBack = { [weak detailViewModel] in
            if let navigateBack = detailViewModel?.portraitFeedDetailActions?.navigateBack {
                navigateBack()
            } else {
                onExitFullscreen()
            }
        }
        model.onLike = { [weak detailViewModel] in detailViewModel?.togglePortraitFeedLike() }
        model.onComment = { [weak detailViewModel] in detailViewModel?.showPortraitFeedComments() }
        model.onCoin = { [weak playbackControlsVisibility, weak detailViewModel] in
            playbackControlsVisibility?.scheduleAutoHide(showsPlaybackControls: true, isLayoutTransitioning: false)
            detailViewModel?.portraitFeedDetailActions?.showCoinPicker()
        }
        model.onFavorite = { [weak playbackControlsVisibility, weak detailViewModel] in
            playbackControlsVisibility?.scheduleAutoHide(showsPlaybackControls: true, isLayoutTransitioning: false)
            detailViewModel?.portraitFeedDetailActions?.showFavoriteFolders()
        }
        model.onOpenDanmakuComposer = onOpenDanmakuComposer
    }
    private func syncPortraitFeedTopToolbar(_ state: PortraitFeedTopToolbarSyncState) {
        let model = detailViewModel.portraitFeedTopToolbarModel
        bindPortraitFeedToolbarActions(to: model)
        model.update(
            isPortraitFeedActive: state.isActive, isSwipeFeedMode: state.isSwipeFeedMode,
            showsHomePageSwitcher: state.showsHomePageSwitcher, isVisible: state.isVisible,
            interactionCounts: state.interactionCounts)
    }
    private var controlsVisibilityMode: PlayerPlaybackControlsVisibilityModel.Mode {
        guard isPortraitFeedChromeActive, keepsChromeMounted, !isBareSurfaceTransitionActive,
            !state.isFullscreenStageLoaned, !rotationCoordinator.isSystemRotationTransitioning, !isCollapsedChromeActive
        else { return .automatic }
        // Portrait playback keeps controls visible by default and toggles show/hide on single tap.
        return .pinned
    }
    /// Landscape sources get a rotate button and a top-leading collapse chevron instead of the collapse button.
    private var portraitFeedShowsRotateControl: Bool {
        isPortraitFeedChromeActive && videoAspectRatio > PortraitFeedChromePolicy.landscapeAspectRatioThreshold
    }
    private var portraitFeedGestures: PlayerSurfacePortraitFeedGestures? {
        guard isPortraitFeedChromeActive, let session = detailViewModel.portraitFeed, session.allowsVerticalPaging
        else { return nil }
        return PlayerSurfacePortraitFeedGestures(
            onPagingBegan: { session.beginPagingGesture() },
            onPagingChanged: { session.updatePagingGesture(translationY: $0) },
            onPagingEnded: { session.endPagingGesture(translationY: $0, velocityY: $1, cancelled: $2) },
            onAccessibilityPage: { session.page($0) })
    }
    /// Bottom toolbar for the single-video portrait player: leading back button plus a shared glass capsule for like,
    /// comments, coin and favorite. Swipe-feed mode mounts these actions directly in iOS's native `.bottomBar`.
    private var portraitFeedBottomToolbarAccessory: AnyView? {
        guard isPortraitFeedChromeActive, !isPortraitSwipeFeedActive, !isScreenLocked else { return nil }
        let detailViewModel = detailViewModel
        let actions = detailViewModel.portraitFeedDetailActions
        let showsCounts = runtimeSettings.isBound
            ? runtimeSettings.showsActionCounts : libraryStore.showsVideoDetailActionCounts
        return AnyView(
            PortraitFeedBottomToolbar(
                store: detailViewModel.interactionRenderStore,
                counts: PortraitFeedInteractionCounts(enabled: showsCounts, stat: overlaySnapshot.historyVideo.stat),
                onBack: {
                    if let navigateBack = actions?.navigateBack {
                        navigateBack()
                    } else {
                        onExitFullscreen()
                    }
                },
                onLike: { detailViewModel.togglePortraitFeedLike() },
                onComment: { detailViewModel.showPortraitFeedComments() },
                onCoin: {
                    playbackControlsVisibility.scheduleAutoHide(showsPlaybackControls: true, isLayoutTransitioning: false)
                    actions?.showCoinPicker()
                },
                onFavorite: {
                    playbackControlsVisibility.scheduleAutoHide(showsPlaybackControls: true, isLayoutTransitioning: false)
                    actions?.showFavoriteFolders()
                }))
    }
    /// The detail player's 竖屏 button, next to fullscreen: shown only when returning from portrait fullscreen
    /// (`detailViewModel.portraitFeed != nil`) or when Home mode is `.classic` on a portrait video.
    private var portraitFeedEntry: PlayerPortraitFeedEntry? {
        guard !isPortraitFullscreen, !isLandscape, !isAudioOnlyPlayback,
            PortraitFeedChromePolicy.showsDetailPortraitEntry(
                mode: libraryStore.homeVideoPlaybackMode,
                hasExistingPortraitSession: detailViewModel.portraitFeed != nil
                    || detailViewModel.returnsToPortraitSwipeFeedOnPop,
                videoAspectRatio: videoAspectRatio),
            detailViewModel.canEnterPortraitFeedPresentation,
            let enter = detailViewModel.portraitFeedDetailActions?.enterPortraitFeed,
            (detailViewModel.portraitFeed?.allowsVerticalPaging == true
                || detailViewModel.returnsToPortraitSwipeFeedOnPop)
                ? HomePortraitPlaybackPolicy.isPortraitSwipeFeedEligibleEnvironment(
                    window: UIApplication.shared.playbackDetailForegroundKeyWindow)
                : HomePortraitPlaybackPolicy.isEligibleEnvironment(
                    window: UIApplication.shared.playbackDetailForegroundKeyWindow)
        else { return nil }
        return PlayerPortraitFeedEntry(action: enter)
    }
    /// Upright fullscreen covers the status bar, so the speed and buffering indicators at the top move below the
    /// camera housing (Dynamic Island or notch) instead of sitting under it.
    private func surfaceOverlayChromeState(
        _ chromeState: BiliPlayerSurfaceChromeState, context: BiliPlayerViewRenderContext,
        renderState: BiliPlayerViewRenderState
    ) -> BiliPlayerSurfaceChromeState {
        guard isPortraitFullscreen, !isLandscape,
            let safeTop = UIApplication.shared.playbackDetailForegroundKeyWindow?.safeAreaInsets.top, safeTop > 0
        else { return chromeState }
        return surfaceChromeState(
            context: context, renderState: renderState,
            contentInsets: EdgeInsets(top: safeTop, leading: 0, bottom: 0, trailing: 0))
    }
    private var portraitFeedUploaderAccessory: AnyView? {
        guard isPortraitFeedChromeActive else { return nil }
        let detailViewModel = detailViewModel
        return AnyView(
            PortraitFeedUploaderRow(
                store: detailViewModel.descriptionRenderStore, interactionStore: detailViewModel.interactionRenderStore,
                onFollow: {
                    playbackControlsVisibility.scheduleAutoHide(showsPlaybackControls: true, isLayoutTransitioning: false)
                    detailViewModel.followFromPortraitFeed()
                },
                onOpenSpace: { owner in detailViewModel.portraitFeedDetailActions?.openUploaderSpace(owner) },
                pagingGestures: portraitFeedGestures,
                maximumExpandedTitleHeight: PortraitFeedTitleExpansion.maximumExpandedHeight(
                    containerHeight: UIApplication.shared.playbackDetailForegroundKeyWindow?.bounds.height ?? 0),
                onTitleExpansionChanged: { isExpanded in
                    playbackControlsVisibility.setReadingHold(isExpanded, showsPlaybackControls: true)
                }))
    }
    private var portraitFeedFullscreenToggleOverride: PlayerFullscreenToggleOverride? {
        guard portraitFeedShowsRotateControl else { return nil }
        let onRequestFullscreen = onRequestFullscreen
        return PlayerFullscreenToggleOverride(
            systemName: PortraitFeedChromePolicy.rotateSymbolName, accessibilityLabel: "横屏全屏播放",
            accessibilityIdentifier: "ui.player.portraitFeed.rotate", action: onRequestFullscreen)
    }
    init(
        detailViewModel: VideoDetailViewModel, state: VideoDetailShellSurfaceHost.State,
        playbackControlsVisibility: PlayerPlaybackControlsVisibilityModel,
        rotationCoordinator: PlaybackRotationCoordinator, overlayState: VideoDetailShellOverlayState,
        experimentState: VideoDetailPerformanceExperimentState, runtimeSettings: VideoDetailRuntimeSettingsStore,
        dependencies: AppDependencies, onShowMoreControls: @escaping (@escaping () -> Void) -> Void,
        onDismissMoreControls: @escaping () -> Void, onToggleDanmaku: @escaping () -> Void,
        onShowDanmakuSettings: @escaping () -> Void, onOpenDanmakuComposer: @escaping () -> Void = {},
        onRequestFullscreen: @escaping () -> Void, onExitFullscreen: @escaping () -> Void,
        onOpenFullscreenComments: (() -> Void)? = nil,
        onNavigateBack: (() -> Void)? = nil, onReturnToOrigin: (() -> Void)? = nil,
        onMinimizeToInAppMiniPlayer: (() -> Void)? = nil
    ) {
        self.detailViewModel = detailViewModel
        self.state = state
        self.playbackControlsVisibility = playbackControlsVisibility
        self.rotationCoordinator = rotationCoordinator
        self.overlayState = overlayState
        self.experimentState = experimentState
        self.runtimeSettings = runtimeSettings
        self.dependencies = dependencies
        self.libraryStore = dependencies.libraryStore
        self.onShowMoreControls = onShowMoreControls
        self.onDismissMoreControls = onDismissMoreControls
        self.onToggleDanmaku = onToggleDanmaku
        self.onShowDanmakuSettings = onShowDanmakuSettings
        self.onOpenDanmakuComposer = onOpenDanmakuComposer
        self.onRequestFullscreen = onRequestFullscreen
        self.onExitFullscreen = onExitFullscreen
        self.onOpenFullscreenComments = onOpenFullscreenComments
        self.onNavigateBack = onNavigateBack
        self.onReturnToOrigin = onReturnToOrigin
        self.onMinimizeToInAppMiniPlayer = onMinimizeToInAppMiniPlayer
        _chapterStore = ObservedObject(wrappedValue: detailViewModel.chapterStore)
        _surfaceState = StateObject(wrappedValue: PlayerSurfaceStateModel(viewModel: state.playerViewModel))
        _portraitFeedDuoBarAxis = State(initialValue: dependencies.libraryStore.duoBarAxis)
    }
    var body: some View {
        let context = runtimeContext
        let timeline = videoTimeline
        let picker = chapterPickerIdentity(for: timeline)
        let canvas = playbackCanvas(renderContext: context.renderContext, timeline: timeline, picker: picker)
        let lifecycle = withPlaybackLifecycle(canvas, context: context)
        let interaction = observePlaybackInteraction(lifecycle)
        let panels = observePlaybackPanels(interaction, picker: picker)
        let transitions = observePlaybackTransitions(panels, context: context)
        return observePlaybackPresentation(transitions)
    }

    private struct PlaybackCanvasRender {
        let context: BiliPlayerViewRenderContext
        let state: BiliPlayerViewRenderState
        let nativeActions: PlayerNativePlaybackControlsActions
        let shouldKeepChromeMounted: Bool
        let timeline: VideoChapterTimeline?
        let picker: VideoChapterPresentationIdentity?
    }

    private struct PlaybackCanvasLayout {
        let containerSize, playerSize: CGSize
        let fullscreenInsets: UIEdgeInsets
        let videoInsets: EdgeInsets
    }

    private func playbackCanvas(
        renderContext: BiliPlayerViewRenderContext, timeline: VideoChapterTimeline?,
        picker: VideoChapterPresentationIdentity?
    ) -> some View {
        let renderState = BiliPlayerViewRenderState(
            context: renderContext, verticalSizeClass: verticalSizeClass, horizontalSizeClass: horizontalSizeClass)
        let visibilityActions = renderState.visibilityActions
        let nativeActions = BiliPlayerNativeControlsActionBuilder(
            viewModel: viewModel, configuration: renderContext.configuration, visibilityActions: visibilityActions,
            seekPreviewModel: renderContext.seekPreviewModel, seekPreviewAPI: renderContext.seekPreviewAPI,
            seekPreviewContext: renderContext.seekPreviewContext, holdCurrentFrameForSeek: holdCurrentFrameForSeek,
            prepareUserSeekWarmup: prepareUserSeekWarmupIfNeeded,
            resetPreparedScrubProgress: { lastPreparedScrubProgress = -1 },
            isFullscreenActiveOverride: fullscreenMode != nil
        ).actions
        let shouldKeepChromeMounted = keepsChromeMounted && !isCollapsedChromeActive
        let render = PlaybackCanvasRender(
            context: renderContext, state: renderState, nativeActions: nativeActions,
            shouldKeepChromeMounted: shouldKeepChromeMounted, timeline: timeline, picker: picker)
        return GeometryReader { proxy in
            playbackCanvasContents(in: proxy.size, render: render)
        }
    }

    private func usesWideFullscreenEdges(in size: CGSize) -> Bool {
        PlayerNativeControlMetrics.shouldAlignWideLandscapeFullscreen(containerWidth: size.width,
            isLandscapeFullscreen: fullscreenMode?.isLandscape == true,
            isRegularWidth: horizontalSizeClass == .regular,
            isPad: (state.controlCanvasView?.traitCollection.userInterfaceIdiom ?? UIDevice.current.userInterfaceIdiom) == .pad,
            isPortraitFullscreen: isPortraitFullscreen && !isPortraitFeedChromeActive)
    }
    private func playbackCanvasLayout(in size: CGSize) -> PlaybackCanvasLayout {
        let fullscreenInsets = fullscreenSafeAreaInsets()
        // Chapters always present as a native bottom sheet in both portrait and landscape;
        // never shrink, shift, clip, or resize the video viewport / MPV drawable surface.
        let videoInsets = visibleVideoInsets(in: size)
        return PlaybackCanvasLayout(
            containerSize: size, playerSize: size, fullscreenInsets: fullscreenInsets,
            videoInsets: videoInsets)
    }

    private func playbackCanvasContents(in size: CGSize, render: PlaybackCanvasRender) -> some View {
        let layout = playbackCanvasLayout(in: size)
        return playbackColumn(render: render, layout: layout)
            .frame(width: size.width, height: size.height, alignment: .leading)
            .onChange(of: render.picker) { _, next in
                if let current = presentedChapterPicker, next != current { closeChapterPicker() }
            }
    }

    private func playbackColumn(render: PlaybackCanvasRender, layout: PlaybackCanvasLayout) -> some View {
        let layoutSpec = controlBarLayoutSpec(for: layout.playerSize)
        var dynamicMetrics = isPortraitFeedChromeActive
            ? PlayerNativeControlMetrics.portrait
            : PlayerNativeControlMetrics.adaptive(
                for: layout.playerSize, horizontalSizeClass: horizontalSizeClass, verticalSizeClass: verticalSizeClass,
                isFullscreen: isFullscreenOverlayActive,
                isLandscapeFullscreen: fullscreenMode?.isLandscape == true, isLive: false)
        let wideFullscreenEdges = usesWideFullscreenEdges(in: layout.playerSize)
        let chromeContentInsets: EdgeInsets = (isPortraitFullscreen && !isPortraitFeedChromeActive && !wideFullscreenEdges)
            ? EdgeInsets(
                top: layout.videoInsets.top, leading: 0, bottom: layout.videoInsets.bottom,
                trailing: portraitFeedControlsTrailingInset(for: layout.playerSize))
            : EdgeInsets(
                top: 0, leading: 0, bottom: 0, trailing: portraitFeedControlsTrailingInset(for: layout.playerSize))
        let chromeState = surfaceChromeState(
            context: render.context, renderState: render.state,
            contentInsets: chromeContentInsets,
            containerSize: layout.playerSize)
        // Measure once from the actual UIKit-hosted canvas before AnyView/glass
        // layout. The fullscreen overlay consumes this same safe-area snapshot,
        // so asymmetric window insets are accounted for exactly once.
        let baseTransportInset = dynamicMetrics.horizontalEdgeInset + chromeState.controlsHorizontalInset
        dynamicMetrics.configureEmbeddedTransport(
            containerWidth: layout.playerSize.width,
            leadingPad: baseTransportInset + max(chromeState.contentInsets.leading,
                wideFullscreenEdges ? layout.fullscreenInsets.left : 0),
            trailingPad: baseTransportInset + max(chromeState.contentInsets.trailing,
                wideFullscreenEdges ? layout.fullscreenInsets.right : 0),
            isPresentedFullscreen: isFullscreenOverlayActive,
            isAudioOnly: isAudioOnlyPlayback, isPortraitFeed: isPortraitFeedChromeActive,
            isLive: viewModel.isLiveStream, alignsWideLandscapeFullscreen: wideFullscreenEdges)
        let proposedChapterPlacement = !usesFullscreenChapterShelf && render.picker != nil
            ? chapterBottomPlacement(layout: layout, chromeState: chromeState, metrics: dynamicMetrics,
                layoutSpec: layoutSpec, configuration: render.context.configuration)
            : nil
        let chapterPlacement: VideoChapterBottomPlacementPolicy.Placement? = if usesFullscreenChapterShelf {
            nil
        } else if isUserProgressScrubbing {
            retainedChapterProgressSlotWidth.map { .progressRow(maxWidth: $0) }
        } else {
            proposedChapterPlacement
        }
        let chapterClearance = chapterPlacement?.additionalSubtitleClearance(
            progressRowHeight: PlayerNativeProgressSlider.bottomEdgeLayoutHeight) ?? 0
        return ZStack {
            if isAudioOnlyPlayback {
                VideoListenArtworkLayer(
                    video: overlaySnapshot.historyVideo,
                    isLandscape: isLandscape,
                    sleepTimerOption: detailViewModel.videoListenSleepTimerOption,
                    sleepTimerDeadline: detailViewModel.videoListenSleepTimerDeadline
                )
                .allowsHitTesting(false)
                .zIndex(0.5)
            }
            if render.shouldKeepChromeMounted {
                playbackChrome(
                    render: render, layout: layout, chromeState: chromeState, dynamicMetrics: dynamicMetrics,
                    chapterPlacement: chapterPlacement
                )
                    .opacity(isBareSurfaceTransitionActive ? 0 : 1).allowsHitTesting(!isBareSurfaceTransitionActive)
            }
            if showsCenterPlaybackControl { centerPlaybackControl.zIndex(5) }
            PlayerActiveCastPlaceholderOverlay(
                isFullscreen: isFullscreenOverlayActive || isBareSurfaceTransitionActive,
                isAudioOnly: isAudioOnlyPlayback,
                isCastPagePresented: isPortraitCastPresented,
                localPlayer: viewModel,
                onReturnToCastPage: presentCast,
                onExitCastToLocal: { resumeTime in
                    if let resumeTime, resumeTime > 1 {
                        let duration = viewModel.playbackClock.duration ?? viewModel.displayDuration ?? 0
                        if duration > 0 {
                            let progress = min(max(resumeTime / duration, 0), 1)
                            viewModel.seek(to: progress)
                        }
                    }
                    viewModel.play()
                }
            ).zIndex(6.5)
            if !isAudioOnlyPlayback {
                VideoDetailPlayerSurfaceSubtitleLayer(
                    store: detailViewModel.subtitleRenderStore, controlsVisibility: playbackControlsVisibility,
                    clock: viewModel.playbackClock, cid: overlaySnapshot.selectedCID,
                    isFullscreen: configuration.isFullscreenActive, contentInsets: layout.videoInsets,
                    extraControlsClearance: chapterClearance,
                    controlsOverlayVideo: true,
                    loadTracks: { await detailViewModel.loadSubtitleTracksForCurrentVideo() }
                ).frame(width: layout.playerSize.width, height: layout.playerSize.height)
                    .onReceive(detailViewModel.api.sessionStore.$accountConfigurationVersion.dropFirst()){_ in
                        Task { @MainActor in await detailViewModel.refreshSubtitleCredentialScopeIfNeeded() }
                    }
                    .allowsHitTesting(false).zIndex(2.55)
            }
        }.playerOfflineNotice(
            isBuffering: chromeState.isBuffering,
            isPresented: render.shouldKeepChromeMounted && !isBareSurfaceTransitionActive,
            bottomInset: chromeState.contentInsets.bottom)
            .environment(\.playerChapterStops, render.timeline?.stops ?? [])
            .frame(width: layout.playerSize.width, height: layout.playerSize.height)
            .contentShape(Rectangle())
            .onChange(of: proposedChapterPlacement, initial: true) { _, next in
                if !isUserProgressScrubbing {
                    retainedChapterProgressSlotWidth = next?.progressSlotWidth
                }
            }
            .onChange(of: isUserProgressScrubbing) { _, scrubbing in
                if !scrubbing {
                    retainedChapterProgressSlotWidth = proposedChapterPlacement?.progressSlotWidth
                }
            }
    }

    private func playbackChrome(
        render: PlaybackCanvasRender, layout: PlaybackCanvasLayout,
        chromeState: BiliPlayerSurfaceChromeState, dynamicMetrics: PlayerNativeControlMetrics,
        chapterPlacement: VideoChapterBottomPlacementPolicy.Placement?
    ) -> some View {
        let renderContext = render.context
        let renderState = render.state
        let visibilityActions = renderState.visibilityActions
        let speedActions = renderState.speedBoostActions
        let onSurfaceSingleTap: (() -> Void)? =
            (fullscreenShelfSelection != nil && canOfferFullscreenShelf) ? { self.closeFullscreenShelf() } : nil
        return Group {
            surfaceGestureLayer(
                renderContext: renderContext, visibilityActions: visibilityActions,
                speedActions: speedActions, onSurfaceSingleTap: onSurfaceSingleTap
            ).zIndex(1)
            let showsFirstFramePill =
                showsFirstFrameTimingHUD && !runtimeSettings.playerPerformanceOverlayEnabled
            let firstFrameHUD: VideoDetailFirstFrameTimingPresentation? = {
                guard showsFirstFramePill else { return nil }
                _ = firstFrameTimingRevision
                return VideoDetailFirstFrameTimingPresentation.make(
                    detailViewModel: detailViewModel, playerViewModel: viewModel)
            }()
            BiliPlayerSurfaceOverlayLayer(
                state: surfaceOverlayChromeState(
                    chromeState, context: renderContext, renderState: renderState),
                speedBoostModel: renderContext.speedBoostModel,
                seekPreviewModel: renderContext.seekPreviewModel, onUnlockSpeedBoost: speedActions.unlock,
                chapterTimeline: render.timeline,
                fullscreenBottomInset: isFullscreenOverlayActive ? layout.fullscreenInsets.bottom : 0,
                showsFirstFrameTimingHUD: showsFirstFramePill,
                firstFrameBadgeText: firstFrameHUD?.badgeText,
                firstFrameBadgeDotColor: firstFrameHUD?.dotColor,
                firstFrameCopyDetailsText: firstFrameHUD?.copyDetailsText,
                onTapFirstFrameBadge: { isFirstFrameDiagnosticsSheetPresented = true }
            )
                .onAppear {
                    if showsFirstFrameTimingHUD != libraryStore.showsFirstFrameTimingHUD {
                        showsFirstFrameTimingHUD = libraryStore.showsFirstFrameTimingHUD
                    }
                }
                .onReceive(libraryStore.$showsFirstFrameTimingHUD.removeDuplicates()) { isEnabled in
                    if showsFirstFrameTimingHUD != isEnabled {
                        showsFirstFrameTimingHUD = isEnabled
                        if isEnabled { firstFrameTimingRevision &+= 1 }
                    }
                }
                .onReceive(viewModel.firstFrameElapsedMillisecondsPublisher.removeDuplicates()) { _ in
                    guard showsFirstFrameTimingHUD else { return }
                    firstFrameTimingRevision &+= 1
                }
                .onReceive(viewModel.hasPresentedPlaybackPublisher.removeDuplicates()) { _ in
                    guard showsFirstFrameTimingHUD else { return }
                    firstFrameTimingRevision &+= 1
                }
                .onReceive(
                    NotificationCenter.default.publisher(for: StartupTapMeasurementLedger.snapshotDidChangeNotification)
                ) { notification in
                    guard showsFirstFrameTimingHUD else { return }
                    let ownerID = detailViewModel.startupDiagnosticsOwnerID
                    let matchesSingle =
                        (notification.userInfo?[StartupTapMeasurementLedger.snapshotOwnerIDUserInfoKey] as? UUID)
                        == ownerID
                    let matchesBatch =
                        (notification.userInfo?[StartupTapMeasurementLedger.snapshotOwnerIDsUserInfoKey]
                        as? Set<UUID>)?.contains(ownerID) == true
                    guard matchesSingle || matchesBatch else { return }
                    firstFrameTimingRevision &+= 1
                }
                .sheet(isPresented: $isFirstFrameDiagnosticsSheetPresented) {
                    PlaybackNetworkDiagnosticsSheet(
                        diagnosticsStore: detailViewModel.networkDiagnosticsRenderStore,
                        relatedStore: detailViewModel.relatedRenderStore,
                        libraryStore: libraryStore
                    ).softTopScrollEdgeContainer()
                }
                .zIndex(2)
            if isPortraitFeedChromeActive, !isScreenLocked {
                let safeInsets = fullscreenSafeAreaInsets()
                PortraitFeedLegibilityScrim(
                    topSafeInset: safeInsets.top, bottomSafeInset: safeInsets.bottom
                )
                .modifier(SurfaceOnlyControlsOpacityModifier(visibility: playbackControlsVisibility, requiresHitTesting: false))
                .zIndex(2.5)
            }
            playbackControlsChrome(
                render: render, layout: layout, chromeState: chromeState, dynamicMetrics: dynamicMetrics,
                chapterPlacement: chapterPlacement
            )
            if isPortraitSwipeFeedActive, portraitFeedShowsRotateControl, !isScreenLocked,
                !isUserProgressScrubbing
            {
                let safeBottom = fullscreenSafeAreaInsets().bottom
                let bottomBarReserve = PortraitFeedChromePolicy.swipeFeedBottomClearance(
                    usesVerticalRightRail: isPortraitFeedVerticalRailActive(for: layout.containerSize))
                let bottomReserve = safeBottom + bottomBarReserve + 150
                if let buttonTop = PortraitFeedChromePolicy.landscapeFullscreenButtonTop(
                    containerSize: layout.containerSize, aspectRatio: videoAspectRatio,
                    bottomOverlayReserve: bottomReserve)
                {
                    PortraitFeedLandscapeFullscreenButton(action: onRequestFullscreen)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .padding(.top, max(0, buttonTop - 5))
                        .modifier(SurfaceOnlyControlsOpacityModifier(visibility: playbackControlsVisibility, requiresHitTesting: true))
                        .zIndex(3.5)
                }
            }
            if isPortraitSwipeFeedActive, !isScreenLocked, !isCollapsedChromeActive,
                !isBareSurfaceTransitionActive, !showsCenterPlaybackControl,
                surfaceState.hasPresentedPlayback, !surfaceState.isPlaying, !surfaceState.isBuffering,
                !surfaceState.isUserSeeking, surfaceState.errorMessage == nil
            {
                let lift = PortraitFeedChromePolicy.videoLift(
                    containerSize: layout.containerSize, aspectRatio: videoAspectRatio)
                PortraitFeedPausedCenterPlayButton {
                    playbackControlsVisibility.markInteraction(
                        keepsVisible: false, showsPlaybackControls: keepsChromeMounted,
                        isLayoutTransitioning: isBareSurfaceTransitionActive)
                    viewModel.play()
                }
                .offset(y: -lift)
                .zIndex(4)
            }
            // The portrait player has no screen lock (per review); landscape fullscreen keeps it.
            SurfaceOnlyScreenLockOverlayHost(
                visibility: playbackControlsVisibility,
                isFullscreenActive: isFullscreenOverlayActive && !isAudioOnlyPlayback
                    && !isPortraitFeedChromeActive,
                isLocked: isScreenLocked,
                isUnlockButtonVisible: screenLockModel.isUnlockButtonVisible,
                showsPlaybackControlsAllowed: renderContext.configuration.showsPlaybackControls,
                onToggleLock: toggleFullscreenScreenLock
            ).environment(\.playerNativeControlMetrics, dynamicMetrics).zIndex(4.5)
            PlayerEndedRecommendationOverlayHost(
                controller: detailViewModel.endedOverlayController,
                playerViewportSize: layout.containerSize,
                deviceSafeAreaInsets: layout.fullscreenInsets,
                isSuppressed: isEndedOverlaySuppressed,
                isFullscreen: isFullscreenOverlayActive,
                onReplay: {
                    detailViewModel.replayCurrentVideoFromBeginning()
                },
                onSelectCandidate: { candidate in
                    detailViewModel.performEndedOverlayCandidate(candidate)
                },
                onCancelCountdown: {
                    detailViewModel.endedOverlayController.cancelCountdown()
                },
                onDismiss: {
                    detailViewModel.endedOverlayController.dismiss()
                },
                onExitFullscreen: {
                    detailViewModel.endedOverlayController.cancelCountdown()
                    onExitFullscreen()
                },
                onReturnToOrigin: onReturnToOrigin.map { action in
                    {
                        detailViewModel.endedOverlayController.cancelCountdown()
                        action()
                    }
                }
            )
            .onReceive(
                detailViewModel.endedOverlayController.$mode
                    .map(\.isVisible)
                    .removeDuplicates()
                    .combineLatest(detailViewModel.endedOverlayController.$isDismissedForCurrentEnd.removeDuplicates())
            ) { modeVisible, dismissed in
                let nextVisible = modeVisible && !dismissed
                if isEndedOverlayVisible != nextVisible {
                    isEndedOverlayVisible = nextVisible
                }
            }
            .zIndex(6.2)
            if isAudioOnlyPlayback { persistentMoreControlsButton(contentInsets: layout.videoInsets) }
            if runtimeSettings.playerPerformanceOverlayEnabled {
                performanceOverlay(contentInsets: layout.videoInsets, in: layout.containerSize).zIndex(8)
            }
            let rotationReportMetricsID = overlaySnapshot.historyVideo.bvid
            if runtimeSettings.videoRotationFrameReportOverlayEnabled, !rotationReportMetricsID.isEmpty {
                VideoRotationFrameReportFloatingWindow(
                    metricsID: rotationReportMetricsID, contentInsets: layout.videoInsets
                ).zIndex(8.5)
            }
            DanmakuStabilityFloatingHUD(contentInsets: layout.videoInsets, isLandscape: isLandscape).zIndex(8.6)
            if isLandscape, isMoreControlsPresented {
                SurfaceOnlyLandscapeMoreControlsOverlay(
                    detailViewModel: detailViewModel, viewModel: viewModel, libraryStore: libraryStore,
                    qualityStore: detailViewModel.playbackRenderStore.qualityControlStore,
                    selectPlayVariant: { detailViewModel.selectPlayVariant($0) },
                    onToggleDanmaku: onToggleDanmaku,
                    onStartPictureInPicture: startSystemPictureInPictureNow,
                    onMinimizeToInAppMiniPlayer: onMinimizeToInAppMiniPlayer.map { handler in
                        {
                            resetFullscreenScreenLockIfNeeded(force: true)
                            handler()
                        }
                    },
                    onOpenCast: presentCast,
                    close: {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.28)) {
                            isMoreControlsPresented = false
                        }
                    }
                ).zIndex(9)
            }
        }
    }

    private func playbackControlsChrome(
        render: PlaybackCanvasRender, layout: PlaybackCanvasLayout,
        chromeState: BiliPlayerSurfaceChromeState, dynamicMetrics: PlayerNativeControlMetrics,
        chapterPlacement: VideoChapterBottomPlacementPolicy.Placement?
    ) -> some View {
        let renderContext = render.context
        let fullscreenSafeAreaOverride: EdgeInsets? = isFullscreenOverlayActive
            ? EdgeInsets(top: layout.fullscreenInsets.top, leading: layout.fullscreenInsets.left,
                bottom: layout.fullscreenInsets.bottom, trailing: layout.fullscreenInsets.right)
            : nil
        let layoutSpec = controlBarLayoutSpec(for: layout.playerSize)
        var resolvedConfig = renderContext.configuration
        // Resolve the bottom controls with the same live presentation that
        // sized the host canvas, not the render snapshot's previous mode.
        resolvedConfig.presentation = isLandscape ? .fullScreen : .embedded
        resolvedConfig.fullscreenMode = fullscreenMode
        if !isAudioOnlyPlayback {
            resolvedConfig.controlsLeadingAccessory = nil
            resolvedConfig.controlsAccessory = AnyView(trailingVODControlsAccessory(layoutSpec: layoutSpec))
        }
        let resolvedContext = BiliPlayerViewRenderContext(
            viewModel: renderContext.viewModel,
            surfaceState: renderContext.surfaceState,
            playbackControlsVisibility: renderContext.playbackControlsVisibility,
            rotationTransitionSnapshotModel: renderContext.rotationTransitionSnapshotModel,
            seekTransitionSnapshotModel: renderContext.seekTransitionSnapshotModel,
            appBackgroundRecoverySnapshotModel: renderContext.appBackgroundRecoverySnapshotModel,
            rotationFallbackCoverURL: renderContext.rotationFallbackCoverURL,
            speedBoostModel: renderContext.speedBoostModel,
            seekPreviewModel: renderContext.seekPreviewModel,
            seekPreviewAPI: renderContext.seekPreviewAPI,
            seekPreviewContext: renderContext.seekPreviewContext,
            configuration: resolvedConfig,
            isPictureInPictureEnabled: renderContext.isPictureInPictureEnabled,
            holdCurrentFrameForSeek: renderContext.holdCurrentFrameForSeek,
            prepareUserSeekWarmup: renderContext.prepareUserSeekWarmup,
            resetPreparedScrubProgress: renderContext.resetPreparedScrubProgress)
        let nativeControls = BiliPlayerNativeControlsHost(
            context: resolvedContext, renderState: render.state, actions: render.nativeActions,
            progressStyle: resolvedProgressStyle, isFullscreenActiveOverride: fullscreenMode != nil,
            usesEnvironmentControlMetrics: true, controlMetricsOverride: dynamicMetrics)
        let resolvedDuration = surfaceState.snapshot.clockDuration ?? viewModel.playbackClock.duration ?? 0
        let hasDuration = resolvedDuration.isFinite && resolvedDuration > 0
        let activeScrubSource = renderContext.seekPreviewModel.scrubState.activeSource
        let isControlsContainerVisible = renderContext.configuration.showsPlaybackControls
            && activeScrubSource != nil && activeScrubSource != .pinnedProgress
        let isFullscreenForIdleBar = isFullscreenOverlayActive || isPortraitFullscreen
        let modeShowsIdleBottomBar = runtimeSettings.bottomProgressBarMode.showsIdleHairline(
            isFullscreen: isFullscreenForIdleBar,
            isControlsContainerVisible: isControlsContainerVisible,
            isLive: viewModel.isLiveStream,
            isAudioOnly: isAudioOnlyPlayback,
            isScreenLocked: isScreenLocked,
            isCollapsedChrome: isCollapsedChromeActive,
            isLayoutTransitioning: isBareSurfaceTransitionActive || rotationCoordinator.isTransitioning,
            isPictureInPicture: surfaceState.isPictureInPictureActive,
            hasDuration: hasDuration)
        let showsIdleBottomProgressBar = renderContext.configuration.showsPlaybackControls
            && (isIdleBottomBarDragging || (modeShowsIdleBottomBar && !isEndedOverlayActive))
        let idleProgressBar = PlayerBottomEdgeIdleProgressBar(
            clock: viewModel.playbackClock,
            canSeek: surfaceState.canSeek && hasDuration,
            isFullscreen: isFullscreenForIdleBar,
            onScrubStart: { progress in
                guard !viewModel.isTerminated else { return }
                let duration = viewModel.playbackClock.duration ?? viewModel.displayDuration ?? 0
                if let scope = viewModel.seekUndoScope {
                    viewModel.playbackClock.seekUndo.begin(time: viewModel.playbackClock.currentTime, scope: scope)
                }
                renderContext.seekPreviewModel.beginScrub(
                    api: renderContext.seekPreviewAPI, context: renderContext.seekPreviewContext,
                    source: .pinnedProgress, progress: progress, duration: duration)
                prepareUserSeekWarmupIfNeeded(progress, force: true)
                viewModel.beginUserScrubInteraction(source: .pinnedProgress)
            },
            onScrubChanged: { progress in
                guard !viewModel.isTerminated else { return }
                let duration = viewModel.playbackClock.duration ?? viewModel.displayDuration ?? 0
                renderContext.seekPreviewModel.updateScrub(progress: progress, duration: duration)
                prepareUserSeekWarmupIfNeeded(progress, force: false)
                viewModel.updateLiveScrubPreview(toProgress: progress)
            },
            onScrubEnded: { progress in
                renderContext.seekPreviewModel.endScrub()
                guard !viewModel.isTerminated else {
                    lastPreparedScrubProgress = -1
                    return
                }
                if let scope = viewModel.seekUndoScope, let duration = viewModel.playbackClock.duration {
                    viewModel.playbackClock.seekUndo.commit(progress: progress, duration: duration, scope: scope)
                } else { viewModel.playbackClock.seekUndo.cancel() }
                prepareUserSeekWarmupIfNeeded(progress, force: true)
                holdCurrentFrameForSeek()
                viewModel.seekAfterSliderCommit(to: progress)
                lastPreparedScrubProgress = -1
                if let entry = viewModel.playbackClock.seekUndo.state.entry, entry.scope == viewModel.seekUndoScope {
                    playbackControlsVisibility.showForSeekUndo(
                        showsPlaybackControls: keepsChromeMounted && !isScreenLocked,
                        isLayoutTransitioning: isBareSurfaceTransitionActive || rotationCoordinator.isSystemRotationTransitioning)
                }
            },
            onScrubCancelled: {
                viewModel.playbackClock.seekUndo.cancel()
                renderContext.seekPreviewModel.endScrub()
                viewModel.cancelUserScrubInteraction()
            },
            onFineScrubScaleChanged: { scale in
                renderContext.seekPreviewModel.updateFineScrubScale(scale)
            },
            onDraggingChanged: { dragging in
                isIdleBottomBarDragging = dragging
            })
        let offersShelf = canOfferFullscreenShelf
        let shelfHeight = min(max(layout.playerSize.height * 0.30, 112), 160)
        let shelf: AnyView? = if offersShelf, !isUserProgressScrubbing,
            let displayed = fullscreenShelfMotion.displayedSection {
            AnyView(fullscreenShelfContent(height: shelfHeight, render: render, selection: displayed,
                motion: fullscreenShelfMotion, showsTabs: false))
        } else { nil }
        // Retain the exact collapsed controls throughout the transition and scrubbing. The
        // chips must not disappear/rebuild before the entire bar rises/fades or releases.
        let shelfLeadingChips: AnyView? = offersShelf
            ? AnyView(fullscreenShelfContent(
                height: shelfHeight, render: render,
                selection: fullscreenShelfMotion.requestedSection, motion: fullscreenShelfMotion, showsCards: false)) : nil
        let chapterRowChip: AnyView? = if case .controlsRow(let maxWidth) = chapterPlacement {
            chapterControl(render.timeline, picker: render.picker, maxWidth: maxWidth, commit: render.nativeActions.onScrubEnded)
        } else { nil }
        let chapterProgressChip: AnyView? = if case .progressRow(let maxWidth) = chapterPlacement {
            // Keep exactly the same reserved geometry while the progress slider is being dragged,
            // even if chapter metadata changes or the picker itself becomes ineligible.
            if isUserProgressScrubbing {
                AnyView(Color.clear.frame(width: maxWidth, height: 44).allowsHitTesting(false).accessibilityHidden(true))
            } else {
                chapterControl(render.timeline, picker: render.picker, maxWidth: maxWidth,
                    commit: render.nativeActions.onScrubEnded).map { AnyView($0.frame(width: maxWidth, height: 44)) }
            }
        } else { nil }
        let bottomAccessory: AnyView? = offersShelf ? nil : portraitFeedBottomToolbarAccessory
        return BiliPlayerControlsOverlayLayer(
            state: chromeState,
            playbackControls: AnyView(nativeControls), usesFullscreenSafeArea: isPortraitFullscreen,
            usesEdgeToEdgeBottomProgress: usesUnifiedBottomProgressBar,
            scrubState: renderContext.seekPreviewModel.scrubState,
            allowsProgressOnlyOverlay: renderContext.configuration.showsPlaybackControls,
            fullscreenSafeAreaOverride: fullscreenSafeAreaOverride,
            idleBottomProgressBar: AnyView(idleProgressBar),
            showsIdleBottomProgressBar: showsIdleBottomProgressBar, fullscreenSupplementalShelf: shelf,
            fullscreenShelfMotion: offersShelf ? fullscreenShelfMotion : .init(),
            fullscreenShelfLift: offersShelf ? shelfHeight + PlayerShelfTabAlignmentPolicy.tabToContentSpacing : 0,
            visibilityModel: playbackControlsVisibility
        ).environment(\.playerNativeControlMetrics, dynamicMetrics)
            .environment(\.playerFullscreenToggleOverride, portraitFeedFullscreenToggleOverride)
            .environment(\.playerPortraitFeedEntry, portraitFeedEntry)
            .environment(\.playerControlsTopAccessory, portraitFeedUploaderAccessory)
            .environment(\.playerControlsLeadingAccessory, shelfLeadingChips ?? chapterRowChip)
            .environment(\.playerControlsLeadingAccessoryYieldsWidth,
                chapterRowChip != nil || (shelfLeadingChips != nil && dynamicMetrics.alignsEmbeddedTransportToContainer))
            .environment(\.playerControlsProgressLeadingAccessory, chapterProgressChip)
            .environment(\.playerControlsBottomAccessory, bottomAccessory)
            .environment(
                \.playerHidesFullscreenToggle,
                isPortraitFeedChromeActive && !portraitFeedShowsRotateControl)
            .environment(\.playerHidesControlButtonRow, isPortraitSwipeFeedActive)
            .environment(
                \.playerProgressCompactTrack,
                isPortraitFeedChromeActive && !isPortraitSwipeFeedActive)
            .zIndex(3)
    }

    private func surfaceGestureLayer(
        renderContext: BiliPlayerViewRenderContext, visibilityActions: BiliPlayerPlaybackControlsVisibilityActions,
        speedActions: BiliPlayerSpeedBoostActions, onSurfaceSingleTap: (() -> Void)?
    ) -> some View {
        BiliPlayerSurfaceGestureLayerHost(
            content: Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity),
            visibilityActions: visibilityActions, speedBoostActions: speedActions, viewModel: viewModel,
            allowsDoubleTapPlaybackToggle: true, seekPreviewModel: renderContext.seekPreviewModel,
            seekPreviewAPI: renderContext.seekPreviewAPI,
            seekPreviewContext: renderContext.seekPreviewContext,
            holdCurrentFrameForSeek: holdCurrentFrameForSeek,
            prepareUserSeekWarmup: prepareUserSeekWarmupIfNeeded,
            resetPreparedScrubProgress: { lastPreparedScrubProgress = -1 },
            isFullscreenActive: isPortraitFullscreen
                ? true : renderContext.configuration.isFullscreenActive,
            isScreenLocked: isScreenLocked,
            onLockedSingleTap: { screenLockModel.toggleUnlockButtonVisibility() },
            onRequestFullscreen: renderContext.configuration.onRequestFullscreen,
            onExitFullscreen: renderContext.configuration.onExitFullscreen,
            portraitFeedGestures: portraitFeedGestures,
            onSurfaceSingleTap: onSurfaceSingleTap,
            isDanmakuEnabled: overlaySnapshot.isDanmakuEnabled,
            onToggleDanmaku: isAudioOnlyPlayback ? nil : onToggleDanmaku
        )
    }

    private func withPlaybackLifecycle<Content: View>(
        _ content: Content, context: BiliPlayerViewRuntimeContext
    ) -> some View {
        content.frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.clear).background {
            PlaybackDetailPlayerReadinessProbe(
                playerViewModel: viewModel, context: .video(overlaySnapshot.historyVideo))
        }.environmentObject(dependencies).environmentObject(libraryStore).environment(
            \.appThemeTintColor, runtimeSettings.appTintColor
        ).environment(
            \.liquidGlassStylePreference, runtimeSettings.liquidGlassStylePreference
        ).environment(\.commentBodyCollapseLineLimit, runtimeSettings.commentBodyCollapseLineLimit).environment(
            \.commentInlineReplyExpandThreshold, runtimeSettings.commentInlineReplyExpandThreshold
        ).biliPlayerLifecycle(
            isFullscreenActive: configuration.isFullscreenActive, presentation: configuration.presentation,
            isLayoutTransitioning: configuration.isLayoutTransitioning,
            isSecondaryControlsPresented: configuration.isSecondaryControlsPresented,
            isPictureInPictureEnabled: effectivePictureInPictureEnabled, actions: context.lifecycleActions
        ).onChange(of: context.renderContext.seekPreviewContext) { _, _ in
            context.lifecycleActions.onSeekPreviewContextChanged()
        }.onAppear {
            if !isAudioOnlyPlayback { detailViewModel.scheduleDanmakuLoadIfNeeded() }
            VideoDetailMoreMenuActionBridge.setMiniPlayerHandler(onMinimizeToInAppMiniPlayer, for: detailViewModel)
            syncPortraitFeedTopToolbar(portraitFeedTopToolbarSyncState)
        }.onDisappear {
            closeFullscreenShelf(reschedule: false)
            VideoDetailMoreMenuActionBridge.setMiniPlayerHandler(nil, for: detailViewModel)
            closeChapterPicker()
            setQualitySelectionPresented(false)
            setCastSelectionPresented(false)
            pendingPortraitCastAfterFullscreenExit = false
            pendingPortraitCastTask?.cancel()
            pendingPortraitCastTask = nil
            resetFullscreenScreenLockIfNeeded(force: true)
            detailViewModel.portraitFeedTopToolbarModel.update(
                isPortraitFeedActive: false, isSwipeFeedMode: false, showsHomePageSwitcher: false, isVisible: false,
                interactionCounts: nil)
        }
    }

    private func observePlaybackInteraction<Content: View>(
        _ content: Content
    ) -> some View {
        let pgcIdentity = fullscreenPgcShelfIdentity
        return content.task(id: pgcIdentity) { await loadFullscreenPgcShelf(identity: pgcIdentity) }
        .onChange(of: canOfferFullscreenShelf) { _, allowed in
            if !allowed { closeFullscreenShelf(reschedule: false) }
        }.onChange(of: reduceMotion) { _, reduced in
            if reduced, fullscreenShelfMotion.isActive {
                var next = fullscreenShelfMotion
                next.request(fullscreenShelfSelection, immediately: true)
                applyFullscreenShelfMotion(next, immediately: true)
            }
        }.onChange(of: overlaySnapshot.historyVideo.bvid) { _, _ in
            closeFullscreenShelf(reschedule: false)
        }.onChange(of: overlaySnapshot.selectedCID) { _, _ in
            closeFullscreenShelf(reschedule: false)
        }.onReceive(playbackControlsVisibility.$acceptsHitTesting.removeDuplicates()) { visible in
            if !visible { closeFullscreenShelf(reschedule: false) }
            if isPortraitFeedChromeActive {
                syncPortraitFeedTopToolbar(portraitFeedTopToolbarSyncState(controlsVisible: visible))
            }
        }.onChange(of: controlsVisibilityMode, initial: true) { _, mode in
            playbackControlsVisibility.setMode(mode)
        }.onChange(of: portraitFeedTopToolbarSyncState, initial: true) { _, nextState in
            syncPortraitFeedTopToolbar(nextState)
        }.onReceive(seekPreviewModel.scrubState.$activeSource.map { $0 != nil }.removeDuplicates()) { isScrubbing in
            if isUserProgressScrubbing != isScrubbing {
                isUserProgressScrubbing = isScrubbing
                if isScrubbing { closeFullscreenShelf(reschedule: false) }
            }
        }.onChange(of: isPortraitFeedChromeActive) { _, isActive in
            // A lock set in landscape fullscreen must not carry into the portrait player, which has no unlock.
            if isActive { resetFullscreenScreenLockIfNeeded(force: true) }
        }.onReceive(viewModel.isFullscreenScreenLockedPublisher.removeDuplicates()) { locked in
            if isScreenLocked != locked { isScreenLocked = locked }
            if !locked { screenLockModel.reset() }
        }.onReceive(detailViewModel.portraitComments.$subject.map { $0 != nil }.removeDuplicates()) { isShowing in
            if isPortraitCommentsPresented != isShowing { isPortraitCommentsPresented = isShowing }
        }
    }

    private func observePlaybackPanels<Content: View>(
        _ content: Content, picker: VideoChapterPresentationIdentity?
    ) -> some View {
        content.onReceive(chapterBlockingCastRoutePublisher) { isActive in
            hasChapterBlockingCastRoute = isActive
            if isActive { closeChapterPicker() }
        }.onReceive(viewModel.isNativeFullScreenPresentedPublisher.removeDuplicates()) { isPresented in
            if isPresented { closeChapterPicker() }
        }.onReceive(detailViewModel.$isShowingSubtitleSelection.removeDuplicates()) { isShowing in
            isSubtitleSelectionPresented = isShowing
        }.onChange(of: picker) { _, next in
            if next != presentedChapterPicker { closeChapterPicker() }
            if next == nil, fullscreenShelfSelection == .chapters { closeFullscreenShelf(reschedule: false) }
        }.onReceive(detailViewModel.$isShowingQualitySelection.removeDuplicates()) { isShowing in
            guard isQualitySelectionPresented != isShowing else { return }
            isQualitySelectionPresented = isShowing
        }.onReceive(detailViewModel.$isShowingCastSelection.removeDuplicates()) { isShowing in
            guard isPortraitCastPresented != isShowing else { return }
            isPortraitCastPresented = isShowing
        }.onReceive(libraryStore.$duoBarAxis.removeDuplicates()) { axis in
            if portraitFeedDuoBarAxis != axis { portraitFeedDuoBarAxis = axis }
        }.onReceive(
            detailViewModel.portraitFeedTopToolbarModel.$verticalRailTrailingInset.removeDuplicates(),
            perform: updatePortraitFeedTrailingInset)
    }

    private func updatePortraitFeedTrailingInset(_ inset: CGFloat) {
        if abs(portraitFeedVerticalRailTrailingInset - inset) > 0.5 {
            portraitFeedVerticalRailTrailingInset = inset
        }
    }

    private func dismissTransientPlaybackPanels(
        dismissesMoreControls: Bool = false, cancelsPendingCast: Bool = false,
        clearsMorePressState: Bool = false, forcesScreenLockReset: Bool = false
    ) {
        if forcesScreenLockReset { resetFullscreenScreenLockIfNeeded(force: true) }
        if cancelsPendingCast {
            pendingPortraitCastAfterFullscreenExit = false
            pendingPortraitCastTask?.cancel()
            pendingPortraitCastTask = nil
        }
        isMoreControlsPresented = false
        isVideoListenQueuePresented = false
        portraitMoreControlsRequestID = nil
        setQualitySelectionPresented(false)
        setCastSelectionPresented(false)
        if clearsMorePressState { isMoreControlsButtonPressed = false }
        if dismissesMoreControls { onDismissMoreControls() }
    }

    private func observePlaybackTransitions<Content: View>(
        _ content: Content, context: BiliPlayerViewRuntimeContext
    ) -> some View {
        content.onChange(of: rotationCoordinator.isSystemRotationTransitioning) { _, isTransitioning in
            if isTransitioning {
                setQualitySelectionPresented(false)
                setCastSelectionPresented(false)
            } else {
                presentPendingPortraitCastIfReady()
            }
        }.onChange(of: ObjectIdentifier(viewModel)) { _, _ in
            context.lifecycleActions.onPlayerChanged()
            experimentState.recordPlayerRebind()
        }.onChange(of: isLandscape) { _, isLandscape in
            guard !isBareSurfaceTransitionActive, rotationCoordinator.prewarmLandscape == nil else { return }
            setQualitySelectionPresented(false)
            playbackControlsVisibility.hideForRotation()
            if isLandscape {
                dismissTransientPlaybackPanels(dismissesMoreControls: true)
                detailViewModel.isShowingSubtitleSelection = false
            } else {
                isMoreControlsPresented = false
                resetFullscreenScreenLockIfNeeded()
                presentPendingPortraitCastIfReady()
            }
        }.onChange(of: isPortraitFullscreen) { _, isPortraitFS in
            guard !isBareSurfaceTransitionActive else { return }
            setQualitySelectionPresented(false)
            setCastSelectionPresented(false)
            if isPortraitFS, controlsVisibilityMode == .pinned {
                playbackControlsVisibility.setMode(.pinned)
            } else {
                playbackControlsVisibility.hideForRotation()
            }
            resetFullscreenScreenLockIfNeeded()
            presentPendingPortraitCastIfReady()
        }.onChange(of: overlaySnapshot.playbackContentMode) { _, mode in
            if mode != .audioOnly { isVideoListenQueuePresented = false }
            guard mode == .audioOnly else { return }
            dismissTransientPlaybackPanels(
                dismissesMoreControls: true, cancelsPendingCast: true, forcesScreenLockReset: true)
            if isLandscape { onExitFullscreen() }
        }.onChange(of: isBareSurfaceTransitionActive) { _, isActive in
            if !isActive {
                presentPendingPortraitCastIfReady()
                return
            }
            guard rotationCoordinator.prewarmLandscape == nil else { return }
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                dismissTransientPlaybackPanels(clearsMorePressState: true)
            }
            onDismissMoreControls()
            playbackControlsVisibility.cancelAutoHide()
        }.onChange(of: state.playbackControlsHideRequestGeneration) { _, _ in
            closeChapterPicker()
            dismissTransientPlaybackPanels()
            playbackControlsVisibility.hideForRotation()
        }.onChange(of: state.playbackControlsRevealRequestGeneration) { _, _ in
            playbackControlsVisibility.markInteraction(
                keepsVisible: true, showsPlaybackControls: keepsChromeMounted,
                isLayoutTransitioning: isBareSurfaceTransitionActive)
        }.onChange(of: usesCustomControlsOverlay) { _, usesCustom in
            if usesCustom {
                playbackControlsVisibility.showAndSchedule(
                    showsPlaybackControls: keepsChromeMounted, isLayoutTransitioning: isBareSurfaceTransitionActive)
            } else {
                setQualitySelectionPresented(false)
                setCastSelectionPresented(false)
                playbackControlsVisibility.hide(animated: false)
            }
        }
    }

    private func observePlaybackPresentation<Content: View>(
        _ content: Content
    ) -> some View {
        content.onChange(of: surfaceState.isUserSeeking) { _, isUserSeeking in
            if isUserSeeking { closeFullscreenShelf(reschedule: false) }
            updateSeekTransitionSnapshot(isUserSeeking: isUserSeeking)
        }.onChange(of: isUserProgressScrubbing) { _, scrubbing in
            if scrubbing { closeFullscreenShelf(reschedule: false) }
        }.onReceive(surfaceState.$snapshot.dropFirst()) { _ in experimentState.recordPlayerStatePublish() }.onReceive(
            runtimeSettings.$snapshot.dropFirst()
        ) { _ in experimentState.recordSettingsStatePublish() }.onReceive(subtitleControlAvailabilityPublisher) {
            hasTracks in hasSelectableSubtitleTracks = hasTracks
        }.sheet(isPresented: $isVideoListenQueuePresented) {
            NavigationStack {
                SurfaceOnlyVideoListenQueuePage(
                    detailViewModel: detailViewModel, closeSheet: { isVideoListenQueuePresented = false }
                ).appNativeSheetRootChrome(title: "播放队列") {
                    isVideoListenQueuePresented = false
                }
            }.videoDetailBelowPlayerSheetDetents(fallback: [.medium, .large]).presentationDragIndicator(.visible)
                .appSynchronizedSheetAppearance(colorScheme: resolvedLocalSheetColorScheme)
        }.appFullWidthVideoSheet(
            item: $presentedChapterSheet,
            context: resolvedChapterVideoSheetContext,
            kind: .mediumOrLarge,
            anchorsToSplitCommentsColumn: true,
            splitCommentsAnchorView: state.chapterInlineHost?.splitCommentsAnchorView
        ) { request in
            unifiedChapterEpisodeSheet(request)
        }
        .onChange(of: presentedChapterSheet?.id) { _, nextID in
            if nextID == nil, presentedChapterPicker != nil {
                presentedChapterPicker = nil
            }
        }
    }
    private var resolvedChapterVideoSheetContext: AppVideoSheetContext {
        if let context = state.chapterInlineHost?.videoSheetContext {
            return context
        }
        let size = UIApplication.shared.playbackDetailForegroundKeyWindow?.bounds.size
            ?? CGSize(width: 393, height: 852)
        return AppVideoSheetContext(
            adaptiveMode: .compactStacked,
            horizontalSizeClassIsRegular: horizontalSizeClass == .regular,
            usesDuoFoldedHorizontalBounds: false,
            usesFullscreenLayout: isLandscape || isPortraitFullscreen,
            containerWidth: size.width,
            containerHeight: size.height,
            playerBottomY: 0,
            playerCenterX: size.width / 2,
            videoAspectRatio: videoAspectRatio
        )
    }
    private var resolvedLocalSheetColorScheme: ColorScheme {
        AppSheetAppearancePolicy.resolvedColorScheme(
            appearanceMode: libraryStore.appearanceMode,
            appContentColorScheme: state.pageColorScheme ?? appContentColorScheme,
            inheritedColorScheme: inheritedColorScheme)
    }
    private var fullscreenMode: PlayerFullscreenMode? {
        guard !isAudioOnlyPlayback else { return nil }
        if isLandscape { return .landscape(.landscapeRight) }
        return isPortraitFullscreen ? .portrait : nil
    }
    private var isAudioOnlyPlayback: Bool { overlaySnapshot.playbackContentMode == .audioOnly }
    private var hasOtherPlaybackPanel: Bool {
        isMoreControlsPresented || portraitMoreControlsRequestID != nil || isVideoListenQueuePresented
            || isQualitySelectionPresented || isPortraitCastPresented || isPortraitCommentsPresented
            || isSubtitleSelectionPresented || pendingPortraitCastAfterFullscreenExit
    }
    private var chapterBlockingCastRoutePublisher: AnyPublisher<Bool, Never> {
        let cast = DLNACastSessionManager.shared
        return cast.$activeDevice.map { $0 != nil }.combineLatest(cast.$airPlayRouteName.map { $0 != nil })
            .map { $0.0 || $0.1 }.removeDuplicates().eraseToAnyPublisher()
    }
    private var chapterProgressDuration: TimeInterval? {
        guard keepsChromeMounted, !isCollapsedChromeActive, !isScreenLocked, !isAudioOnlyPlayback,
            !detailViewModel.isPortraitFeedPresentationActive, !isBareSurfaceTransitionActive,
            !rotationCoordinator.isTransitioning,
            !overlaySnapshot.historyVideo.isPGCEpisode, !viewModel.isLiveStream, !viewModel.isTerminated,
            !surfaceState.isPictureInPictureActive, !surfaceState.snapshot.isExternalPlaybackActive,
            !hasChapterBlockingCastRoute, !surfaceState.snapshot.isPlaybackEnded, !showsCenterPlaybackControl,
            surfaceState.hasPresentedPlayback, surfaceState.errorMessage == nil, surfaceState.canSeek,
            detailViewModel.stablePlayerViewModel === viewModel,
            let duration = surfaceState.snapshot.clockDuration, duration.isFinite, duration > 0
        else { return nil }
        return duration
    }
    private var videoTimeline: VideoChapterTimeline? {
        chapterStore.timeline(forCID: overlaySnapshot.selectedCID, duration: chapterProgressDuration)
    }
    private func chapterPickerIdentity(for timeline: VideoChapterTimeline?) -> VideoChapterPresentationIdentity? {
        guard let timeline, !hasOtherPlaybackPanel, !viewModel.isNativeFullScreenPresented,
            isLandscape || (!isPortraitFullscreen && state.allowsInlineChapters)
        else { return nil }
        return .init(cid: timeline.cid, clock: ObjectIdentifier(viewModel.playbackClock), isLandscape: isLandscape)
    }
    private func chapterBottomPlacement(
        layout: PlaybackCanvasLayout, chromeState: BiliPlayerSurfaceChromeState, metrics: PlayerNativeControlMetrics,
        layoutSpec: PlayerControlBarLayoutSpec, configuration: BiliPlayerViewConfiguration
    ) -> VideoChapterBottomPlacementPolicy.Placement {
        let baseInset = metrics.horizontalEdgeInset + chromeState.controlsHorizontalInset
        let safeLeading = max(layout.fullscreenInsets.left, chromeState.contentInsets.leading)
        let safeTrailing = max(layout.fullscreenInsets.right, chromeState.contentInsets.trailing)
        let available = min(max(0, layout.playerSize.width - 2 * baseInset - safeLeading - safeTrailing),
            metrics.maxTransportChromeWidth ?? .greatestFiniteMagnitude)
        let h = metrics.controlHeight
        let showsEntry = configuration.canToggleFullscreen && !configuration.isFullscreenActive && portraitFeedEntry != nil
        let showsFullscreen = configuration.canToggleFullscreen
        let spacing = PlayerPortraitFeedEntryLayoutPolicy.rowSpacing(
            controlSpacing: metrics.controlSpacing, showsEntry: showsEntry)
        // Reserve each fixed ring plus the pre-existing quality, speed, danmaku and subtitle groups.
        // Measure the longest available native quality label with the same font/insets as its UIButton.
        var fixedGroups = (configuration.controlLayout.showsPlaybackToggle ? 1 : 0)
            + (showsEntry ? 1 : 0) + (showsFullscreen ? 1 : 0)
        var reserved = CGFloat(fixedGroups) * h
        var trailingWidths: [CGFloat] = []
        if layoutSpec.showsDanmakuToggle {
            trailingWidths.append(layoutSpec.showsDanmakuCompose ? 2 * h + 17 : h)
        }
        if layoutSpec.showsInlineSubtitleButton && hasSelectableSubtitleTracks { trailingWidths.append(h) }
        let qualityStore = detailViewModel.playbackRenderStore.qualityControlStore
        let showsQuality = layoutSpec.showsInlineQualityOnTrailing && qualityStore.hasQualityMenu
        let fontSize = max(metrics.iconSize - 2, 12)
        func measuredMenuWidth(_ titles: [String], font: UIFont) -> CGFloat {
            let textWidth = titles.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
            return max(h, ceil(textWidth) + 2 * metrics.qualityHorizontalPadding + 6)
        }
        if showsQuality {
            let titles = [qualityStore.qualityInlineButtonTitle] + qualityStore.qualityMenuItems.map {
                $0.variant.compactAccessoryTitle
            }
            trailingWidths.append(measuredMenuWidth(titles, font: .systemFont(ofSize: fontSize, weight: .semibold)))
        }
        if layoutSpec.showsInlineSpeed {
            let titles = ["倍速"] + BiliPlaybackRate.allCases.map(\.title)
            trailingWidths.append(measuredMenuWidth(titles,
                font: .monospacedDigitSystemFont(ofSize: fontSize, weight: .semibold)))
        }
        if !trailingWidths.isEmpty {
            let trailingSpacing = PlayerPortraitFeedEntryLayoutPolicy.rowSpacing(
                controlSpacing: metrics.controlSpacing, showsEntry: layoutSpec.mode == .compactInline)
            reserved += trailingWidths.reduce(0, +) + CGFloat(trailingWidths.count - 1) * trailingSpacing
            if showsQuality && layoutSpec.showsInlineSpeed { reserved += 9 }
            fixedGroups += 1
        }
        return VideoChapterBottomPlacementPolicy.resolve(availableWidth: available, reservedWidth: reserved,
            spacing: spacing, reservedGroups: fixedGroups)
    }
    private func chapterControl(
        _ timeline: VideoChapterTimeline?, picker: VideoChapterPresentationIdentity?, maxWidth: CGFloat,
        commit: @escaping (Double) -> Void
    ) -> AnyView? {
        guard let timeline, let picker else { return nil }
        return AnyView(VideoChapterButton(clock: viewModel.playbackClock, timeline: timeline, maxWidth: maxWidth) {
            guard chapterPickerIdentity(for: videoTimeline) == picker, detailViewModel.selectedCID == picker.cid,
                playbackControlsVisibility.acceptsHitTesting,
                !isUserProgressScrubbing, !surfaceState.isUserSeeking
            else { return }
            if presentedChapterPicker == picker {
                closeChapterPicker(animated: true)
                return
            }
            playbackControlsVisibility.scheduleAutoHide(
                showsPlaybackControls: configuration.showsPlaybackControls,
                isLayoutTransitioning: configuration.isLayoutTransitioning)
            // Present chapters identically as a native bottom sheet in both portrait and landscape
            // without shifting, clipping, resizing, pausing, or remounting the video viewport.
            presentedChapterPicker = picker
            presentedChapterSheet = VideoChapterSheetRequest(
                identity: picker, timeline: timeline, commit: commit)
        })
    }
    private func unifiedChapterEpisodeSheet(_ request: VideoChapterSheetRequest) -> some View {
        let video = overlaySnapshot.historyVideo
        let previewContext = PlayerSeekPreviewContext(bvid: video.bvid, cid: request.timeline.cid)
        let episodeData = resolvedUnifiedSheetEpisodes(for: video)
        return VideoDetailUnifiedChapterEpisodeSheet(
            clock: viewModel.playbackClock,
            timeline: request.timeline,
            previewContext: previewContext,
            fallbackCoverURL: video.pic,
            loadChapterFrame: { context, time in
                await seekPreviewModel.chapterFrame(
                    api: dependencies.api,
                    context: context,
                    time: time,
                    player: viewModel
                ) {
                    presentedChapterSheet != nil
                        && !isUserProgressScrubbing
                        && !surfaceState.isUserSeeking
                        && detailViewModel.detail.bvid == context.bvid
                        && detailViewModel.selectedCID == context.cid
                }
            },
            episodeSectionTitle: episodeData.title,
            episodeItems: episodeData.items,
            episodeSections: episodeData.sections,
            onSelectChapter: { chapter in
                selectChapter(from: request.timeline, chapter, commit: request.commit)
            },
            onSelectEpisode: { item in
                closeChapterPicker(animated: true)
                if let selectVideo = item.selectVideo {
                    if selectVideo.isPGCEpisode {
                        detailViewModel.selectPgcEpisode(selectVideo)
                    } else if selectVideo.bvid != detailViewModel.detail.bvid {
                        detailViewModel.selectUgcSeasonEpisode(selectVideo)
                    }
                } else if let page = (video.pages ?? []).first(where: { $0.cid == item.id }),
                          page.cid != detailViewModel.selectedCID {
                    detailViewModel.selectPage(page)
                }
            },
            onClose: { closeChapterPicker(animated: true) }
        )
    }

    private func resolvedUnifiedSheetEpisodes(
        for video: VideoItem
    ) -> (title: String, items: [VideoDetailCompactSelectionItem], sections: [VideoDetailSelectionSection]) {
        if fullscreenPgcItems.count > 1 {
            let items = fullscreenPgcItems.enumerated().map { index, ep in
                VideoDetailCompactSelectionItem(
                    id: ep.pgcEpisodeID ?? (index + 1),
                    displayTitle: ep.title,
                    numberLabel: "第\(index + 1)集",
                    durationText: ep.duration.map(BiliFormatters.duration),
                    badgeText: nil,
                    coverURLString: ep.pic?.normalizedBiliURL(),
                    isSelected: ep.pgcEpisodeID != nil && ep.pgcEpisodeID == video.pgcEpisodeID,
                    isSelectable: true,
                    selectVideo: ep)
            }
            return ("分集", items, [])
        }
        if let season = video.ugcSeason, season.episodes.count > 1 {
            let built = VideoDetailUgcSeasonSection.buildSelectionData(season: season, detail: video)
            return ("合集", built.items, built.sections)
        }
        let pages = video.pages ?? []
        if pages.count > 1 {
            let items = pages.map { page in
                VideoDetailCompactSelectionItem(
                    page: page,
                    isSelected: page.cid == overlaySnapshot.selectedCID,
                    fallbackCoverURL: video.pic?.normalizedBiliURL())
            }
            return ("分P", items, [])
        }
        return ("选集", [], [])
    }

    private func closeChapterPicker(animated: Bool = false) {
        guard presentedChapterPicker != nil || presentedChapterSheet != nil else { return }
        presentedChapterPicker = nil
        presentedChapterSheet = nil
    }
    private func chapterSelectionProgress(
        from shown: VideoChapterTimeline, picker: VideoChapterPresentationIdentity, chapter: VideoChapterTimeline.Chapter
    ) -> Double? {
        guard let current = videoTimeline,
            shown.cid == current.cid, chapterPickerIdentity(for: current) == picker,
            detailViewModel.selectedCID == current.cid, !isUserProgressScrubbing, !surfaceState.isUserSeeking,
            viewModel.canSeek, !viewModel.isPictureInPictureActive, !viewModel.isExternalPlaybackActive,
            DLNACastSessionManager.shared.activeDevice == nil,
            !DLNACastSessionManager.shared.isAirPlayRouteActive,
            viewModel.playbackClock.duration == current.duration
        else { return nil }
        return current.progress(for: chapter)
    }
    private func selectChapter(
        from shown: VideoChapterTimeline, _ chapter: VideoChapterTimeline.Chapter, commit: (Double) -> Void
    ) {
        guard let picker = presentedChapterPicker,
            let progress = chapterSelectionProgress(from: shown, picker: picker, chapter: chapter)
        else { return }
        closeChapterPicker(animated: true)
        Haptics.light()
        commit(progress)
    }
    private func selectShelfChapter(
        from shown: VideoChapterTimeline, picker: VideoChapterPresentationIdentity, sourceBVID: String,
        chapter: VideoChapterTimeline.Chapter
    ) {
        guard fullscreenShelfSelection == .chapters, canOfferFullscreenShelf,
            playbackControlsVisibility.acceptsHitTesting, detailViewModel.detail.bvid == sourceBVID,
            let progress = chapterSelectionProgress(from: shown, picker: picker, chapter: chapter)
        else { return }
        closeFullscreenShelf()
        Haptics.light()
        // Same in-place slider commit path; preserve the user's existing paused
        // or playing state. No second play/load call.
        seekPreviewModel.endScrub()
        prepareUserSeekWarmupIfNeeded(progress, force: true)
        holdCurrentFrameForSeek()
        viewModel.seekAfterSliderCommit(to: progress)
        lastPreparedScrubProgress = -1
    }
    private var usesUnifiedBottomProgressBar: Bool { !isAudioOnlyPlayback }
    private var resolvedProgressStyle: PlayerNativeProgressStyle {
        usesUnifiedBottomProgressBar ? .bottomEdgeHairline : .telegram
    }
    private var effectivePictureInPictureEnabled: Bool {
        runtimeSettings.allowsPictureInPictureController && !isAudioOnlyPlayback
    }
    private var usesCustomControlsOverlay: Bool { runtimeSettings.usesCustomPlaybackControlsOverlay }
    private var usesFullscreenChapterShelf: Bool { state.isFullscreenStageLoaned && isLandscape }
    private var canOfferFullscreenShelf: Bool {
        usesCustomControlsOverlay && usesFullscreenChapterShelf
            && !isAudioOnlyPlayback && !isPortraitFeedChromeActive && !viewModel.isLiveStream
            && surfaceState.hasPresentedPlayback && surfaceState.errorMessage == nil
            && !isScreenLocked && !isBareSurfaceTransitionActive && !rotationCoordinator.isTransitioning
            && !isIdleBottomBarDragging
            && !hasChapterBlockingCastRoute && !isMoreControlsPresented && portraitMoreControlsRequestID == nil
            && !isQualitySelectionPresented && !isPortraitCastPresented && !isSubtitleSelectionPresented
            && !surfaceState.isPictureInPictureActive && !surfaceState.snapshot.isExternalPlaybackActive
            && !surfaceState.snapshot.isPlaybackEnded && !isEndedOverlayActive
            && presentedChapterPicker == nil && !viewModel.isTerminated
    }
    private func closeFullscreenShelf(reschedule: Bool = true) {
        guard fullscreenShelfMotion.isActive else { return }
        // Route changes, locking, rotation and other forced closes must not
        // animate a stale panel into a new presentation.
        let immediate = reduceMotion || !reschedule
        var next = fullscreenShelfMotion
        next.request(nil, immediately: immediate)
        applyFullscreenShelfMotion(next, immediately: immediate)
        if reschedule {
            playbackControlsVisibility.showAndSchedule(
                showsPlaybackControls: keepsChromeMounted, isLayoutTransitioning: isBareSurfaceTransitionActive)
        }
    }
    private func selectFullscreenShelf(_ section: VideoDetailFullscreenShelfSection) {
        guard canOfferFullscreenShelf else { return }
        if fullscreenShelfSelection == section { closeFullscreenShelf(); return }
        playbackControlsVisibility.cancelAutoHide()
        var next = fullscreenShelfMotion
        next.request(section, immediately: reduceMotion)
        applyFullscreenShelfMotion(next, immediately: reduceMotion)
    }

    private func applyFullscreenShelfMotion(_ next: FullscreenShelfMotionState, immediately: Bool = false) {
        guard next != fullscreenShelfMotion else { return }
        if immediately {
            fullscreenShelfMotionGeneration &+= 1
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { fullscreenShelfMotion = next }
            return
        }
        fullscreenShelfMotionGeneration &+= 1
        let generation = fullscreenShelfMotionGeneration
        let phase = next.phase
        guard let duration = phase.duration else {
            // Outgoing panel cleanup is not a second disappearance animation.
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { fullscreenShelfMotion = next }
            return
        }
        withAnimation(.easeInOut(duration: duration), completionCriteria: .logicallyComplete) {
            fullscreenShelfMotion = next
        } completion: {
            // SwiftUI may deliver an earlier completion after a fast reverse.
            guard fullscreenShelfMotionGeneration == generation, fullscreenShelfMotion.phase == phase else { return }
            var advanced = fullscreenShelfMotion
            advanced.complete(phase)
            applyFullscreenShelfMotion(advanced)
        }
    }

    private func fullscreenShelfContent(
        height: CGFloat, render: PlaybackCanvasRender, selection: VideoDetailFullscreenShelfSection?,
        motion: FullscreenShelfMotionState, showsCards: Bool = true, showsTabs: Bool = true
    ) -> some View {
        let timeline = render.picker == nil ? nil : render.timeline
        let sourceBVID = overlaySnapshot.historyVideo.bvid
        let previewContext: PlayerSeekPreviewContext? = render.context.seekPreviewContext.flatMap { context in
            context.bvid == sourceBVID && context.cid == timeline?.cid ? context : nil
        }
        return VideoDetailFullscreenShelf(
            detail: overlaySnapshot.historyVideo, selectedCID: overlaySnapshot.selectedCID,
            relatedStore: detailViewModel.relatedRenderStore, selection: selection, motion: motion,
            height: height,
            chapterTimeline: timeline, clock: viewModel.playbackClock,
            previewContext: previewContext, pgcItems: fullscreenPgcItems,
            activePlayVariant: detailViewModel.playbackRenderStore.selectedPlayVariant,
            streamInfo: PlayerShelfStreamInfo(
                dynamicRange: viewModel.engineDiagnostics.dynamicRange,
                frameRate: viewModel.engineDiagnostics.frameRate,
                audioCodecIdentifier: viewModel.engineDiagnostics.audioCodecIdentifier),
            hasSubtitles: hasSelectableSubtitleTracks,
            showsCards: showsCards, showsTabs: showsTabs, onSelect: selectFullscreenShelf,
            onChapter: { chapter in
                guard let timeline, let picker = render.picker else { return }
                selectShelfChapter(from: timeline, picker: picker, sourceBVID: sourceBVID, chapter: chapter)
            },
            loadChapterFrame: { context, time in
                await seekPreviewModel.chapterFrame(api: render.context.seekPreviewAPI, context: context,
                    time: time, player: viewModel) {
                    fullscreenShelfSelection == .chapters && canOfferFullscreenShelf
                        && !isUserProgressScrubbing && !surfaceState.isUserSeeking
                        && detailViewModel.detail.bvid == context.bvid && detailViewModel.selectedCID == context.cid
                }
            },
            onClose: { closeFullscreenShelf() },
            onComments: onOpenFullscreenComments == nil ? nil : {
                closeFullscreenShelf(reschedule: false)
                onOpenFullscreenComments?()
            },
            onRestartPlayback: {
                closeFullscreenShelf()
                Haptics.light()
                seekPreviewModel.endScrub()
                prepareUserSeekWarmupIfNeeded(0, force: true)
                holdCurrentFrameForSeek()
                viewModel.seekAfterSliderCommit(to: 0)
                viewModel.playFromUserInteraction()
                lastPreparedScrubProgress = -1
            },
            onOpenDetail: {
                closeFullscreenShelf(reschedule: false)
                onExitFullscreen()
            },
            onPage: { page in closeFullscreenShelf(); if page.cid != detailViewModel.selectedCID { detailViewModel.selectPage(page) } },
            onSeasonEpisode: { video in
                closeFullscreenShelf()
                if video.isPGCEpisode { detailViewModel.selectPgcEpisode(video) }
                else if video.bvid != detailViewModel.detail.bvid { detailViewModel.selectUgcSeasonEpisode(video) }
            },
            onRelated: { video in
                closeFullscreenShelf()
                if video.bvid != detailViewModel.detail.bvid { detailViewModel.selectRelatedVideoInPlace(video) }
            })
    }
    private var keepsChromeMounted: Bool {
        usesCustomControlsOverlay && (!isBareSurfaceTransitionActive || retainsChromeDuringBareSurfaceTransition)
    }
    private var isEndedOverlaySuppressed: Bool {
        !PlayerEndedOverlayPolicy.shouldShow(
            isPlaybackEnded: surfaceState.snapshot.isPlaybackEnded
                || isEndedOverlayVisible
                || detailViewModel.endedOverlayController.mode.isVisible,
            isDismissedForCurrentEnd: false,
            isAudioOnly: isAudioOnlyPlayback,
            isPortraitFeedPagingActive: isPortraitSwipeFeedActive,
            hasError: surfaceState.errorMessage != nil,
            isPictureInPictureActive: surfaceState.isPictureInPictureActive,
            isExternalPlaybackActive: surfaceState.snapshot.isExternalPlaybackActive,
            isScreenLocked: isScreenLocked,
            isBareSurfaceTransitionActive: isBareSurfaceTransitionActive,
            isCollapsedChromeActive: isCollapsedChromeActive,
            isUserSeeking: surfaceState.isUserSeeking)
    }
    private var isEndedOverlayActive: Bool {
        !isEndedOverlaySuppressed && isEndedOverlayVisible
    }
    private var showsCenterPlaybackControl: Bool {
        keepsChromeMounted && !isScreenLocked && !isCollapsedChromeActive && !isBareSurfaceTransitionActive
            && !isEndedOverlayActive
            && surfaceState.showsExplicitPlaybackStartControl && surfaceState.errorMessage == nil
    }
    private func toggleFullscreenScreenLock() {
        Haptics.light()
        if isScreenLocked {
            isScreenLocked = false
            viewModel.setFullscreenScreenLocked(false)
            screenLockModel.hideUnlockButton(animated: true)
            playbackControlsVisibility.showAndSchedule(
                showsPlaybackControls: keepsChromeMounted, isLayoutTransitioning: isBareSurfaceTransitionActive)
            AccessibilityNotification.Announcement("已解除屏幕锁定").post()
        } else {
            isMoreControlsPresented = false
            pendingPortraitCastAfterFullscreenExit = false
            pendingPortraitCastTask?.cancel()
            pendingPortraitCastTask = nil
            setQualitySelectionPresented(false)
            setCastSelectionPresented(false)
            portraitMoreControlsRequestID = nil
            onDismissMoreControls()
            isScreenLocked = true
            viewModel.setFullscreenScreenLocked(true)
            playbackControlsVisibility.hide(animated: true)
            screenLockModel.showUnlockButtonAndScheduleAutoHide(animated: true)
            AccessibilityNotification.Announcement("已锁定屏幕").post()
        }
    }
    private func resetFullscreenScreenLockIfNeeded(force: Bool = false) {
        guard force || PlayerFullscreenScreenLockPolicy.shouldResetLock(
            isFullscreenActive: isFullscreenOverlayActive, isAudioOnlyPlayback: isAudioOnlyPlayback
        ) else { return }
        if isScreenLocked { isScreenLocked = false }
        if viewModel.isFullscreenScreenLocked { viewModel.setFullscreenScreenLocked(false) }
        screenLockModel.reset()
    }
    private var centerPlaybackControl: some View {
        PlayerNativeGlassIconButton(
            systemName: "play.fill", accessibilityLabel: "播放", accessibilityIdentifier: "ui.player.playback.start",
            metrics: controlMetrics.sized(controlHeight: 56, iconSize: 24)
        ) {
            viewModel.playFromUserInteraction()
            playbackControlsVisibility.showAndSchedule(
                showsPlaybackControls: keepsChromeMounted, isLayoutTransitioning: isBareSurfaceTransitionActive)
        }.biliLiquidGlassForeground(shadowOpacity: 0.20)
    }
    private var configuration: BiliPlayerViewConfiguration {
        BiliPlayerViewOptions(
            presentation: isLandscape ? .fullScreen : .embedded, showsNavigationChrome: false,
            showsPlaybackControls: keepsChromeMounted && !isScreenLocked, showsStartupLoadingIndicator: false, pausesOnDisappear: false,
            controlsLeadingAccessory: nil,
            controlsAccessory: isAudioOnlyPlayback
                ? AnyView(videoListenQuickControls) : nil,
            isDanmakuEnabled: keepsChromeMounted && overlaySnapshot.isDanmakuEnabled && !isAudioOnlyPlayback,
            onToggleDanmaku: isAudioOnlyPlayback ? nil : onToggleDanmaku,
            onShowDanmakuSettings: isAudioOnlyPlayback ? nil : onShowDanmakuSettings,
            isSecondaryControlsPresented: keepsChromeMounted && hasOtherPlaybackPanel,
            ignoresContainerSafeArea: true, keepsPlayerSurfaceStable: true, fullscreenMode: fullscreenMode,
            isLayoutTransitioning: isBareSurfaceTransitionActive || rotationCoordinator.isSystemRotationTransitioning,
            usesLiveSurfaceDuringLayoutTransition: true,
            disablesSurfaceImplicitLayoutAnimations: true, showsRotationTransitionSnapshot: false,
            onRequestFullscreen: isAudioOnlyPlayback ? nil : onRequestFullscreen,
            onExitFullscreen: isAudioOnlyPlayback ? nil : onExitFullscreen,
            allowsPlaybackActivation: { [weak detailViewModel, weak viewModel] in
                guard let detailViewModel, let viewModel, detailViewModel.stablePlayerViewModel === viewModel else { return false }
                return detailViewModel.canAutomaticallyActivatePlaybackForRoute
            }
        ).configuration()
    }
    private var videoListenQuickControls: some View {
        let metrics = controlMetrics
        let isSwitchingToVideo = overlaySnapshot.isSwitchingVideoListenMode
        return HStack(spacing: metrics.controlSpacing) {
            Button {
                guard !isSwitchingToVideo else { return }
                Haptics.light()
                detailViewModel.setVideoListenModeEnabled(false)
            } label: {
                HStack(spacing: 5) {
                    if isSwitchingToVideo {
                        ProgressView().controlSize(.mini).tint(.white).accessibilityHidden(true)
                    } else {
                        Image(systemName: "video.fill")
                            .font(.system(size: max(metrics.iconSize - 1, 12), weight: .semibold))
                    }
                    Text("看画面")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
                .padding(.horizontal, 11)
                .frame(height: metrics.controlHeight)
            }
            .disabled(isSwitchingToVideo)
            .biliPlayerCompactGlassCapsule(metrics: metrics)
            .accessibilityLabel("切回视频画面")
            .accessibilityIdentifier("ui.player.listen.returnToVideo")
            PlayerNativeGlassIconButton(
                systemName: "list.bullet", accessibilityLabel: "播放列表，\(detailViewModel.videoListenQueueAccessoryTitle)",
                metrics: metrics
            ) { isVideoListenQueuePresented = true }
            Menu {
                ForEach(VideoListenPlaybackOrder.allCases) { order in
                    Button(
                        order.title,
                        systemImage: libraryStore.videoListenPlaybackOrder == order ? "checkmark" : order.systemImage
                    ) { libraryStore.setVideoListenPlaybackOrder(order) }
                }
            } label: {
                Image(systemName: libraryStore.videoListenPlaybackOrder.systemImage).font(
                    .system(size: metrics.iconSize, weight: .semibold)
                ).frame(width: metrics.controlHeight, height: metrics.controlHeight)
            }.biliPlayerCompactGlassCircle(metrics: metrics).accessibilityLabel(
                "播放顺序，\(libraryStore.videoListenPlaybackOrder.title)")
            Menu {
                ForEach(VideoListenSleepTimerOption.allCases) { option in
                    Button(
                        option.title,
                        systemImage: detailViewModel.videoListenSleepTimerOption == option
                            ? "checkmark" : option.systemImage
                    ) { detailViewModel.setVideoListenSleepTimer(option) }
                }
            } label: {
                if let deadline = detailViewModel.videoListenSleepTimerDeadline {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(VideoListenSleepTimerCountdownFormatter.text(deadline: deadline, now: context.date)).font(
                            .caption2.monospacedDigit().weight(.semibold)
                        ).lineLimit(1).frame(width: max(48, metrics.controlHeight + 20), height: metrics.controlHeight)
                    }
                } else {
                    Image(systemName: detailViewModel.videoListenSleepTimerOption.systemImage).font(
                        .system(size: metrics.iconSize, weight: .semibold)
                    ).frame(width: metrics.controlHeight, height: metrics.controlHeight)
                }
            }.biliPlayerCompactGlassCapsule(metrics: metrics).accessibilityLabel(
                "定时关闭，\(detailViewModel.videoListenSleepTimerAccessoryTitle)")
        }
    }
    private func controlBarLayoutSpec(for containerSize: CGSize) -> PlayerControlBarLayoutSpec {
        let resolvedWidth = containerSize.width > 0
            ? containerSize.width
            : (UIApplication.shared.playbackDetailForegroundKeyWindow?.bounds.width ?? 0)
        return PlayerControlBarLayoutPolicy.resolve(
            containerWidth: resolvedWidth,
            isFullscreen: isFullscreenOverlayActive,
            isLandscapeFullscreen: fullscreenMode?.isLandscape == true || isLandscape,
            isAudioOnly: isAudioOnlyPlayback,
            isPortraitFeed: isPortraitFeedChromeActive,
            isPad: UIDevice.current.userInterfaceIdiom == .pad,
            canUseListenMode: detailViewModel.isVideoListenModeEnabled || detailViewModel.canUseVideoListenMode,
            hasMiniPlayerAction: onMinimizeToInAppMiniPlayer != nil)
    }
    private func startSystemPictureInPictureNow() {
        playbackControlsVisibility.cancelAutoHide()
        viewModel.startPictureInPictureForMiniPlayer { [weak detailViewModel] in
            detailViewModel?.commentActionCoordinator.showToast("当前播放模式暂不支持画中画")
        }
    }
    private func trailingVODControlsAccessory(layoutSpec: PlayerControlBarLayoutSpec) -> some View {
        let usesInlineMenus = layoutSpec.mode != .compactInline
        return VideoDetailTrailingVODControlsGroup(
            layoutSpec: layoutSpec,
            viewModel: viewModel,
            qualityStore: detailViewModel.playbackRenderStore.qualityControlStore,
            subtitleStore: detailViewModel.subtitleRenderStore,
            isDanmakuEnabled: overlaySnapshot.isDanmakuEnabled,
            hasSelectableSubtitleTracks: hasSelectableSubtitleTracks,
            usesInlineMenus: usesInlineMenus,
            onToggleDanmaku: {
                playbackControlsVisibility.markInteraction(
                    keepsVisible: false, showsPlaybackControls: keepsChromeMounted,
                    isLayoutTransitioning: isBareSurfaceTransitionActive)
                onToggleDanmaku()
            },
            onOpenDanmakuComposer: onOpenDanmakuComposer,
            onQualityPress: {
                guard !usesInlineMenus else { return }
                playbackControlsVisibility.cancelAutoHide()
                setQualitySelectionPresented(true)
            },
            onMenuWillOpen: {
                guard usesInlineMenus else { return }
                playbackControlsVisibility.cancelAutoHide()
            },
            onMenuDidClose: {
                guard usesInlineMenus else { return }
                playbackControlsVisibility.showAndSchedule(
                    showsPlaybackControls: keepsChromeMounted, isLayoutTransitioning: isBareSurfaceTransitionActive)
            },
            selectPlayVariant: { detailViewModel.selectPlayVariant($0) },
            onSelectSubtitleTrack: { lan in
                Task { await detailViewModel.selectSubtitleTrack(lan: lan) }
                playbackControlsVisibility.showAndSchedule(
                    showsPlaybackControls: keepsChromeMounted, isLayoutTransitioning: isBareSurfaceTransitionActive)
            },
            onShowPortraitSubtitleSheet: {
                playbackControlsVisibility.cancelAutoHide()
                detailViewModel.isShowingSubtitleSelection = true
            },
            onSelectPlaybackRate: { rate in
                viewModel.setPlaybackRate(rate)
                playbackControlsVisibility.showAndSchedule(
                    showsPlaybackControls: keepsChromeMounted, isLayoutTransitioning: isBareSurfaceTransitionActive)
            })
    }
    private func handleMorePressBegan() {
        isMoreControlsButtonPressed = true
        playbackControlsVisibility.cancelAutoHide()
    }
    private func handleMorePressEnded() {
        isMoreControlsButtonPressed = false
        guard portraitMoreControlsRequestID == nil, !isMoreControlsPresented else { return }
        playbackControlsVisibility.scheduleAutoHide(
            showsPlaybackControls: keepsChromeMounted, isLayoutTransitioning: isBareSurfaceTransitionActive)
    }
    private func presentMoreControls() {
        closeFullscreenShelf(reschedule: false)
        playbackControlsVisibility.cancelAutoHide()
        if isLandscape {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.28)) { isMoreControlsPresented = true }
        } else {
            let requestID = UUID()
            portraitMoreControlsRequestID = requestID
            onShowMoreControls {
                guard portraitMoreControlsRequestID == requestID else { return }
                portraitMoreControlsRequestID = nil
            }
        }
    }
    private var subtitleControlAvailabilityPublisher: AnyPublisher<Bool, Never> {
        let store = detailViewModel.subtitleRenderStore
        return Publishers.CombineLatest(store.$selectableTracksCID, detailViewModel.$selectedCID).map { values in
            values.0.map { $0 == values.1 } ?? false
        }.removeDuplicates().eraseToAnyPublisher()
    }
    private func setQualitySelectionPresented(_ isPresented: Bool) {
        if isQualitySelectionPresented != isPresented { isQualitySelectionPresented = isPresented }
        if detailViewModel.isShowingQualitySelection != isPresented {
            detailViewModel.isShowingQualitySelection = isPresented
        }
    }
    private func setCastSelectionPresented(_ isPresented: Bool) {
        if isPortraitCastPresented != isPresented { isPortraitCastPresented = isPresented }
        if detailViewModel.isShowingCastSelection != isPresented {
            detailViewModel.isShowingCastSelection = isPresented
        }
    }
    private func presentCast() {
        playbackControlsVisibility.cancelAutoHide()
        if isLandscape || isPortraitFullscreen {
            isMoreControlsPresented = false
            resetFullscreenScreenLockIfNeeded(force: true)
            pendingPortraitCastAfterFullscreenExit = true
            pendingPortraitCastTask?.cancel()
            onExitFullscreen()
            pendingPortraitCastTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled else { return }
                presentPendingPortraitCastIfReady()
            }
        } else {
            setCastSelectionPresented(true)
        }
    }
    private func presentPendingPortraitCastIfReady() {
        guard pendingPortraitCastAfterFullscreenExit,
              !isLandscape,
              !isPortraitFullscreen,
              !isBareSurfaceTransitionActive,
              !rotationCoordinator.isSystemRotationTransitioning
        else { return }
        pendingPortraitCastAfterFullscreenExit = false
        pendingPortraitCastTask?.cancel()
        pendingPortraitCastTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled, !isLandscape, !isPortraitFullscreen else { return }
            setCastSelectionPresented(true)
        }
    }
    private var runtimeContext: BiliPlayerViewRuntimeContext {
        BiliPlayerViewRuntimeContextBuilder(
            dependencies: dependencies, libraryStore: libraryStore, viewModel: viewModel, surfaceState: surfaceState,
            playbackControlsVisibility: playbackControlsVisibility,
            rotationTransitionSnapshotModel: rotationTransitionSnapshotModel,
            seekTransitionSnapshotModel: seekTransitionSnapshotModel,
            appBackgroundRecoverySnapshotModel: appBackgroundRecoverySnapshotModel, speedBoostModel: speedBoostModel,
            seekPreviewModel: seekPreviewModel, playbackProgressCoordinator: playbackProgressCoordinator,
            progressReporter: progressReporter,
            historyVideo: overlaySnapshot.recordsPlaybackHistory ? overlaySnapshot.historyVideo : nil,
            historyCID: overlaySnapshot.historyCID, historyDuration: overlaySnapshot.historyDuration,
            previewVideo: overlaySnapshot.historyVideo,
            previewCID: overlaySnapshot.selectedCID ?? overlaySnapshot.historyVideo.cid,
            configuration: configuration, isPictureInPictureEnabled: effectivePictureInPictureEnabled,
            videoGravity: viewModel.videoAspectMode.videoGravity, holdCurrentFrameForSeek: holdCurrentFrameForSeek,
            prepareUserSeekWarmup: prepareUserSeekWarmupIfNeeded,
            resetPreparedScrubProgress: { lastPreparedScrubProgress = -1 }
        ).context
    }
    private var moreControlsButton: some View {
        SurfaceOnlyUIKitMoreControlsButton(
            metrics: controlMetrics, systemImageName: "gear", onPressBegan: handleMorePressBegan,
            onPressEnded: handleMorePressEnded, action: presentMoreControls
        ).frame(width: controlMetrics.controlHeight, height: controlMetrics.controlHeight).accessibilityLabel("更多播放设置")
            .biliPlayerClearGlass(interactive: true, in: Circle()).biliPlayerExpandedHitTarget(metrics: controlMetrics)
    }
    private func persistentMoreControlsButton(contentInsets: EdgeInsets) -> some View {
        GeometryReader { _ in
            let safeAreaInsets = fullscreenSafeAreaInsets()
            let topInset = max(safeAreaInsets.top, contentInsets.top)
            let trailingInset = max(safeAreaInsets.right, contentInsets.trailing)
            VStack {
                HStack {
                    Spacer()
                    moreControlsButton.padding(.top, topControlsPadding + topInset).padding(
                        .trailing, horizontalControlsPadding + trailingInset)
                }
                Spacer()
            }
        }.modifier(SurfaceOnlyControlsOpacityModifier(
            visibility: playbackControlsVisibility,
            requiresHitTesting: true,
            forcesVisible: isMoreControlsButtonPressed)
        ).zIndex(4)
    }
    private func performanceOverlay(contentInsets: EdgeInsets, in size: CGSize) -> some View {
        let safeAreaInsets = fullscreenSafeAreaInsets()
        let statusRowClearance = showsFullscreenStatusControls ? controlMetrics.controlHeight + 8 : 0
        let topInset = max(safeAreaInsets.top + statusRowClearance, contentInsets.top)
        let leadingInset = max(safeAreaInsets.left, contentInsets.leading)
        let trailingInset = max(safeAreaInsets.right, contentInsets.trailing)
        let bottomInset = max(safeAreaInsets.bottom, contentInsets.bottom)
        let availableWidth = max(1, size.width - leadingInset - trailingInset - horizontalControlsPadding * 2)
        let availableHeight = max(1, size.height - topInset - bottomInset - topControlsPadding - 14)
        let panelWidth = min(isLandscape ? 340 : 320, max(260, availableWidth))
        let maximumHeight = min(isLandscape ? 420 : 360, max(180, availableHeight))
        return VStack {
            HStack {
                VideoDetailPerformanceOverlayContainer(
                    store: detailViewModel.networkDiagnosticsRenderStore, experimentState: experimentState,
                    panelWidth: panelWidth, maximumHeight: maximumHeight
                ).padding(.top, topControlsPadding + topInset).padding(
                    .leading, horizontalControlsPadding + leadingInset)
                Spacer(minLength: 0)
            }
            Spacer(minLength: 0)
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
    private func visibleVideoInsets(in size: CGSize) -> EdgeInsets {
        guard configuration.isFullscreenActive else { return EdgeInsets() }
        let insets = DanmakuVideoViewport.fullscreenContentInsets(
            in: size, videoAspectRatio: videoAspectRatio, isPortraitFullscreen: isPortraitFullscreen)
        let lift = isPortraitFeedChromeActive
            ? PortraitFeedChromePolicy.videoLift(containerSize: size, aspectRatio: videoAspectRatio) : 0
        return EdgeInsets(
            top: max(0, insets.top - lift), leading: insets.leading, bottom: insets.bottom + lift,
            trailing: insets.trailing)
    }
    private var usesFullscreenChromeSpacing: Bool {
        configuration.presentation == .fullScreen || configuration.isFullscreenActive
    }
    private var topControlsPadding: CGFloat { usesFullscreenChromeSpacing ? 14 : 10 }
    private var horizontalControlsPadding: CGFloat { 20 }
    private func fullscreenSafeAreaInsets() -> UIEdgeInsets {
        guard configuration.isFullscreenActive || isFullscreenOverlayActive else { return .zero }
        if let window = state.controlCanvasView?.window {
            return window.safeAreaInsets
        }
        return UIApplication.shared.playbackDetailForegroundKeyWindow?.safeAreaInsets ?? .zero
    }
    private var isFullscreenOverlayActive: Bool { fullscreenMode != nil || isLandscape || isPortraitFullscreen }
    private var controlMetrics: PlayerNativeControlMetrics {
        PlayerNativeControlMetrics.adaptive(
            for: .zero, horizontalSizeClass: horizontalSizeClass, verticalSizeClass: verticalSizeClass,
            isFullscreen: isFullscreenOverlayActive, isLandscapeFullscreen: fullscreenMode?.isLandscape == true,
            isLive: false)
    }
    private var usesFullscreenStatusChrome: Bool { !isAudioOnlyPlayback }
    private var showsFullscreenStatusControls: Bool {
        configuration.isFullscreenActive
            && VideoDetailSurfaceChromePolicy.showsFullscreenStatusControls(
                usesFullscreenChrome: usesFullscreenStatusChrome && fullscreenMode?.isLandscape == true,
                isPortraitFullscreen: isPortraitFullscreen)
    }
    private func surfaceChromeState(
        context: BiliPlayerViewRenderContext, renderState: BiliPlayerViewRenderState, contentInsets: EdgeInsets,
        containerSize: CGSize = .zero
    ) -> BiliPlayerSurfaceChromeState {
        let layoutSpec = controlBarLayoutSpec(for: containerSize)
        let topLeadingAccessory: AnyView?
        let topCenterAccessory: AnyView?
        let topTrailingAccessory: AnyView?
        if isPortraitFeedChromeActive || isAudioOnlyPlayback {
            topLeadingAccessory = nil
            topCenterAccessory = nil
            topTrailingAccessory = nil
        } else {
            let toggleListenAction: () -> Void = {
                playbackControlsVisibility.markInteraction(
                    keepsVisible: false, showsPlaybackControls: keepsChromeMounted,
                    isLayoutTransitioning: isBareSurfaceTransitionActive)
                detailViewModel.setVideoListenModeEnabled(!detailViewModel.isVideoListenModeEnabled)
            }
            switch layoutSpec.mode {
            case .landscapeFullscreen, .wideEmbedded:
                let isFullscreenBar = layoutSpec.mode == .landscapeFullscreen
                topLeadingAccessory = nil
                topCenterAccessory = AnyView(
                    VideoDetailTopChromeBar(
                        title: overlaySnapshot.historyVideo.title,
                        isFullscreen: isFullscreenBar,
                        showsListenButton: layoutSpec.showsTopTrailingListenButton,
                        isSwitchingListenMode: overlaySnapshot.isSwitchingVideoListenMode,
                        onToggleListen: toggleListenAction,
                        onMinimizeToInAppMiniPlayer: !isFullscreenBar && layoutSpec.showsTopTrailingMiniPlayerButton
                            ? onMinimizeToInAppMiniPlayer : nil,
                        onOpenCast: presentCast,
                        onMorePressBegan: handleMorePressBegan,
                        onMorePressEnded: handleMorePressEnded,
                        onMoreAction: presentMoreControls,
                        onNavigateBack: onNavigateBack,
                        onExitFullscreen: onExitFullscreen,
                        onReturnToOrigin: onReturnToOrigin))
                topTrailingAccessory = nil
            case .compactInline:
                topLeadingAccessory = context.configuration.topLeadingControlsAccessory
                topCenterAccessory = nil
                let onCastAction: (() -> Void)? = layoutSpec.showsTopTrailingCastButton ? { presentCast() } : nil
                let onMoreAction: (() -> Void)? = layoutSpec.showsTopTrailingMoreButton ? { presentMoreControls() } : nil
                topTrailingAccessory = AnyView(
                    VideoDetailTopTrailingActionCluster(
                        showsListenButton: false,
                        isSwitchingListenMode: overlaySnapshot.isSwitchingVideoListenMode,
                        onToggleListen: toggleListenAction,
                        onMinimizeToInAppMiniPlayer: layoutSpec.showsTopTrailingMiniPlayerButton
                            ? onMinimizeToInAppMiniPlayer : nil,
                        onOpenCast: onCastAction,
                        onMorePressBegan: handleMorePressBegan,
                        onMorePressEnded: handleMorePressEnded,
                        onMoreAction: onMoreAction))
            }
        }
        return BiliPlayerSurfaceChromeState(
            presentation: isLandscape ? .fullScreen : .embedded, surfaceOverlay: context.configuration.surfaceOverlay,
            seekSnapshot: seekTransitionSnapshotModel.snapshot,
            appBackgroundRecoverySnapshot: appBackgroundRecoverySnapshotModel.snapshot,
            seekSnapshotOpacity: seekTransitionSnapshotModel.opacity,
            appBackgroundRecoverySnapshotOpacity: appBackgroundRecoverySnapshotModel.opacity,
            showsPlayerLoadingChrome: renderState.showsPlayerLoadingChrome && !overlaySnapshot.isSwitchingPlayQuality,
            isBuffering: context.surfaceState.isBuffering, isPlaying: context.surfaceState.isPlaying,
            hasPresentedPlayback: context.surfaceState.hasPresentedPlayback,
            showsInlineLoadingProgress: renderState.showsInlineLoadingProgress,
            isUserSeeking: context.surfaceState.isUserSeeking,
            showsActivePlaybackControls: renderState.showsActivePlaybackControls,
            playbackControlsOpacity: playbackControlsVisibility.opacity,
            playbackControlsAllowsHitTesting: playbackControlsVisibility.acceptsHitTesting,
            topLeadingControlsAccessory: topLeadingAccessory,
            topCenterControlsAccessory: topCenterAccessory,
            topTrailingControlsAccessory: topTrailingAccessory,
            isFullscreenActive: fullscreenMode != nil,
            controlsBottomLift: isPortraitSwipeFeedActive
                ? PortraitFeedChromePolicy.swipeFeedBottomClearance(
                    usesVerticalRightRail: isPortraitFeedVerticalRailActive(for: containerSize))
                : context.configuration.controlsBottomLift,
            controlsHorizontalInset: context.configuration.controlsHorizontalInset, contentInsets: contentInsets,
            errorMessage: context.surfaceState.errorMessage,
            recentSponsorBlockSkipNotice: context.surfaceState.recentSponsorBlockSkipNotice,
            onUndoSponsorBlockSkip: { viewModel.undoRecentSponsorBlockSkip() },
            seekUndoController: viewModel.playbackClock.seekUndo,
            seekUndoScope: viewModel.seekUndoScope,
            onRetryPlayback: {
                Haptics.light()
                if detailViewModel.selectedPlayVariant == nil {
                    Task { await detailViewModel.retryPlayURL() }
                } else {
                    viewModel.retryPlaybackFromError()
                }
            })
    }
    private func prepareUserSeekWarmupIfNeeded(_ progress: Double, force: Bool = false) {
        let clampedProgress = min(max(progress, 0), 1)
        guard force || abs(clampedProgress - lastPreparedScrubProgress) >= 0.008 else { return }
        lastPreparedScrubProgress = clampedProgress
        configuration.onPrepareForUserSeek?(clampedProgress)
    }
    private func holdCurrentFrameForSeek() {
        guard !viewModel.usesNativePlaybackSurfaceController else {
            seekTransitionSnapshotModel.release(immediate: true)
            return
        }
        seekTransitionSnapshotModel.hold(
            hasPresentedPlayback: surfaceState.hasPresentedPlayback,
            surfaceLayoutGeneration: viewModel.surfaceLayoutGeneration
        ) { viewModel.makePlaybackTransitionSnapshot() }
    }
    private func updateSeekTransitionSnapshot(isUserSeeking: Bool) {
        if isUserSeeking {
            guard viewModel.shouldHoldSeekSnapshotAtInteractionStart, !viewModel.usesNativePlaybackSurfaceController
            else { return }
            holdCurrentFrameForSeek()
        } else if viewModel.usesNativePlaybackSurfaceController {
            seekTransitionSnapshotModel.release(immediate: true) { viewModel.finishUserSeekVisualReveal() }
        } else {
            seekTransitionSnapshotModel.releaseForSeekTransition(
                isReadyForReveal: { viewModel.isSeekRecoverySnapshotReadyForReveal() },
                onReleased: { viewModel.finishUserSeekVisualReveal() })
        }
    }
}

private struct VideoListenArtworkLayer: View {
    let video: VideoItem
    let isLandscape: Bool
    var sleepTimerOption: VideoListenSleepTimerOption = .off
    var sleepTimerDeadline: Date? = nil
    private let artworkAspectRatio: CGFloat = 16.0 / 9.0
    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.black
                backgroundArtwork.frame(width: proxy.size.width, height: proxy.size.height).clipped()
                Color.black.opacity(0.52)
                if proxy.size.height < 280 { compactContent(in: proxy.size) } else { regularContent(in: proxy.size) }
            }
        }.clipped().accessibilityElement(children: .ignore).accessibilityLabel(accessibilitySummary)
    }
    private var accessibilitySummary: String {
        if sleepTimerOption == .endOfCurrent {
            return "听视频中，播完当前后暂停，\(video.title)，\(ownerName)"
        }
        if let deadline = sleepTimerDeadline {
            return "听视频中，定时关闭剩余 \(VideoListenSleepTimerCountdownFormatter.text(deadline: deadline))，\(video.title)，\(ownerName)"
        }
        return "听视频中，\(video.title)，\(ownerName)"
    }
    private var backgroundArtwork: some View {
        CachedRemoteImage(
            url: artworkURL, fallbackURL: artworkFallbackURL, targetPixelSize: 240, animatesAppearance: false
        ) { image in
            image.resizable().scaledToFill().scaleEffect(1.12).blur(radius: 24)
        } placeholder: {
            Color.black
        }
    }
    private func compactContent(in size: CGSize) -> some View {
        let horizontalPadding = min(20.0, max(size.width * 0.05, 12.0))
        let spacing = min(14.0, max(size.width * 0.035, 10.0))
        let availableWidth = max(size.width - horizontalPadding * 2 - spacing, 0)
        let artworkSize = fittedArtworkSize(
            maximumWidth: min(148.0, availableWidth * 0.43), maximumHeight: max(size.height - 28, 0))
        return HStack(spacing: spacing) {
            foregroundArtwork.frame(width: artworkSize.width, height: artworkSize.height)
            metadata(alignment: .leading, textAlignment: .leading).frame(
                width: max(availableWidth - artworkSize.width, 0), alignment: .leading
            ).layoutPriority(1)
        }.padding(.horizontal, horizontalPadding).frame(width: size.width, height: size.height).clipped()
    }
    private func regularContent(in size: CGSize) -> some View {
        let artworkSize = fittedArtworkSize(
            maximumWidth: min(isLandscape ? 300 : 220, size.width * 0.52), maximumHeight: max(size.height * 0.55, 0))
        return VStack(spacing: isLandscape ? 14 : 12) {
            foregroundArtwork.frame(width: artworkSize.width, height: artworkSize.height)
            metadata(alignment: .center, textAlignment: .center).frame(maxWidth: min(460, size.width * 0.70))
        }.padding(.horizontal, 28).padding(.vertical, 22).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private var foregroundArtwork: some View {
        CachedRemoteImage(
            url: artworkURL, fallbackURL: artworkFallbackURL, targetPixelSize: 960, animatesAppearance: true
        ) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            BiliMediaPlaceholder(style: .video, iconSize: 22)
        }.clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous)).overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Color.white.opacity(0.16), lineWidth: 0.7)
        }.shadow(color: .black.opacity(0.34), radius: 12, x: 0, y: 7)
    }
    private func metadata(alignment: HorizontalAlignment, textAlignment: TextAlignment) -> some View {
        VStack(alignment: alignment, spacing: 6) {
            HStack(spacing: 6) {
                Label("听视频中", systemImage: "headphones")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                sleepTimerPassiveBadge
            }
            Text(video.title).font(.headline).foregroundStyle(.white).multilineTextAlignment(textAlignment).lineLimit(2)
            Text(ownerName).font(.subheadline).foregroundStyle(.white.opacity(0.76)).lineLimit(1)
        }
    }
    @ViewBuilder private var sleepTimerPassiveBadge: some View {
        if let deadline = sleepTimerDeadline {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Label(
                    "\(VideoListenSleepTimerCountdownFormatter.text(deadline: deadline, now: context.date)) 后暂停",
                    systemImage: "moon.zzz.fill"
                )
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(.white.opacity(0.92))
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(Color.white.opacity(0.16), in: Capsule())
            }
        } else if sleepTimerOption == .endOfCurrent {
            Label("播完当前暂停", systemImage: "moon.zzz.fill")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white.opacity(0.92))
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(Color.white.opacity(0.16), in: Capsule())
        }
    }
    private var ownerName: String {
        let name = video.owner?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? "未知 UP 主" : name
    }
    private var rawArtworkURL: URL? { video.pic.flatMap { URL(string: $0.normalizedBiliURL()) } }
    private var artworkURL: URL? {
        guard let picture = video.pic?.normalizedBiliURL(), !picture.isEmpty else { return nil }
        return URL(string: picture.biliCoverThumbnailURL(width: 960, height: 540)) ?? URL(string: picture)
    }
    private var artworkFallbackURL: URL? { rawArtworkURL != artworkURL ? rawArtworkURL : nil }
    private func fittedArtworkSize(maximumWidth: CGFloat, maximumHeight: CGFloat) -> CGSize {
        guard maximumWidth > 0, maximumHeight > 0 else { return .zero }
        let width = min(maximumWidth, maximumHeight * artworkAspectRatio)
        return CGSize(width: width, height: width / artworkAspectRatio)
    }
}

private struct SurfaceOnlyUIKitSendDanmakuButton: UIViewRepresentable {
    let metrics: PlayerNativeControlMetrics
    let action: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(action: action) }
    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(primaryAction: context.coordinator.primaryAction)
        button.accessibilityLabel = DanmakuControlIconPolicy.sendAccessibilityLabel
        button.accessibilityHint = DanmakuControlIconPolicy.sendAccessibilityHint
        button.accessibilityIdentifier = "ui.player.danmaku.send"
        button.tintColor = .white
        button.imageView?.contentMode = .center
        button.configuration = Self.configuration(metrics: metrics)
        return button
    }
    func updateUIView(_ button: UIButton, context: Context) {
        context.coordinator.action = action
        button.configuration = Self.configuration(metrics: metrics)
    }
    private static func configuration(metrics: PlayerNativeControlMetrics) -> UIButton.Configuration {
        var configuration = UIButton.Configuration.plain()
        configuration.baseForegroundColor = .white
        configuration.contentInsets = .zero
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(
            pointSize: PlayerPlaybackGlyphSizing.danmakuSendPointSize(base: metrics.iconSize), weight: .semibold)
        configuration.image = UIImage(systemName: DanmakuControlIconPolicy.sendSystemImageName)
        return configuration
    }
    @MainActor final class Coordinator {
        var action: () -> Void
        lazy var primaryAction = UIAction { [weak self] _ in self?.action() }
        init(action: @escaping () -> Void) { self.action = action }
    }
}

private struct SurfaceOnlyUIKitMoreControlsButton: UIViewRepresentable {
    let metrics: PlayerNativeControlMetrics
    let systemImageName: String
    let onPressBegan: () -> Void
    let onPressEnded: () -> Void
    let action: () -> Void
    func makeCoordinator() -> Coordinator {
        Coordinator(onPressBegan: onPressBegan, onPressEnded: onPressEnded, action: action)
    }
    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(configuration: configuration, primaryAction: context.coordinator.primaryAction)
        configure(button)
        button.addAction(context.coordinator.pressBeganAction, for: .touchDown)
        button.addAction(context.coordinator.pressEndedAction, for: [.touchUpInside, .touchUpOutside, .touchCancel])
        button.accessibilityLabel = "更多播放设置"
        button.accessibilityIdentifier = "ui.player.more"
        return button
    }
    func updateUIView(_ button: UIButton, context: Context) {
        context.coordinator.onPressBegan = onPressBegan
        context.coordinator.onPressEnded = onPressEnded
        context.coordinator.action = action
        configure(button)
    }
    private var configuration: UIButton.Configuration {
        var configuration = UIButton.Configuration.plain()
        configuration.baseForegroundColor = .white
        configuration.contentInsets = .zero
        return configuration
    }
    private func configure(_ button: UIButton) {
        button.configuration = configuration
        button.tintColor = .white
        let iconView: UIImageView
        if let existingIconView = button.viewWithTag(Self.iconViewTag) as? UIImageView {
            iconView = existingIconView
        } else {
            iconView = UIImageView()
            iconView.tag = Self.iconViewTag
            iconView.contentMode = .center
            iconView.tintColor = .white
            iconView.isUserInteractionEnabled = false
            iconView.translatesAutoresizingMaskIntoConstraints = false
            button.addSubview(iconView)
            NSLayoutConstraint.activate([
                iconView.centerXAnchor.constraint(equalTo: button.centerXAnchor),
                iconView.centerYAnchor.constraint(equalTo: button.centerYAnchor),
            ])
        }
        iconView.image = UIImage(
            systemName: systemImageName,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: metrics.iconSize + 3, weight: .semibold))
    }
    private static let iconViewTag = 1_634_081
    final class Coordinator {
        var onPressBegan: () -> Void
        var onPressEnded: () -> Void
        var action: () -> Void
        init(onPressBegan: @escaping () -> Void, onPressEnded: @escaping () -> Void, action: @escaping () -> Void) {
            self.onPressBegan = onPressBegan
            self.onPressEnded = onPressEnded
            self.action = action
        }
        lazy var pressBeganAction = UIAction { [weak self] _ in self?.onPressBegan() }
        lazy var pressEndedAction = UIAction { [weak self] _ in self?.onPressEnded() }
        lazy var primaryAction = UIAction { [weak self] _ in self?.action() }
    }
}

private struct VideoDetailDanmakuToggleButton: View {
    let isEnabled: Bool
    let metrics: PlayerNativeControlMetrics
    var diameter: CGFloat? = nil
    let action: () -> Void
    private var resolvedDiameter: CGFloat { diameter ?? metrics.controlHeight }
    var body: some View {
        let iconSize = PlayerPlaybackGlyphSizing.danmakuToggleSide(base: metrics.iconSize)
        Button {
            Haptics.light()
            action()
        } label: {
            Image(DanmakuControlIconPolicy.visibilityAssetName(isEnabled: isEnabled))
                .resizable().scaledToFit().frame(width: iconSize, height: iconSize)
                .foregroundStyle(isEnabled ? Color.white : Color.white.opacity(0.62))
                .frame(width: resolvedDiameter, height: resolvedDiameter)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(DanmakuControlIconPolicy.visibilityAccessibilityLabel(isEnabled: isEnabled))
        .accessibilityValue(DanmakuControlIconPolicy.visibilityAccessibilityValue(isEnabled: isEnabled))
        .accessibilityHint(DanmakuControlIconPolicy.visibilityAccessibilityHint)
        .accessibilityIdentifier("ui.player.danmaku.toggle")
    }
}

private struct VideoDetailTrailingVODControlsGroup: View {
    @Environment(\.playerNativeControlMetrics) private var metrics
    let layoutSpec: PlayerControlBarLayoutSpec
    var viewModel: PlayerStateViewModel
    @ObservedObject var qualityStore: VideoDetailQualityControlRenderStore
    @ObservedObject var subtitleStore: VideoDetailSubtitleStore
    let isDanmakuEnabled: Bool
    let hasSelectableSubtitleTracks: Bool
    let usesInlineMenus: Bool
    let onToggleDanmaku: () -> Void
    let onOpenDanmakuComposer: () -> Void
    let onQualityPress: () -> Void
    let onMenuWillOpen: () -> Void
    let onMenuDidClose: () -> Void
    let selectPlayVariant: (PlayVariant) -> Void
    let onSelectSubtitleTrack: (String?) -> Void
    let onShowPortraitSubtitleSheet: () -> Void
    let onSelectPlaybackRate: (BiliPlaybackRate) -> Void
    var body: some View {
        let spacing = PlayerPortraitFeedEntryLayoutPolicy.rowSpacing(
            controlSpacing: metrics.controlSpacing, showsEntry: layoutSpec.mode == .compactInline)
        HStack(spacing: spacing) {
            if layoutSpec.showsDanmakuToggle && layoutSpec.showsDanmakuCompose && layoutSpec.mode == .landscapeFullscreen {
                VideoDetailDanmakuToggleButton(isEnabled: isDanmakuEnabled, metrics: metrics, action: onToggleDanmaku)
                    .biliPlayerClearGlass(interactive: true, in: Circle())
                    .biliPlayerExpandedHitTarget(metrics: metrics)
                SurfaceOnlyUIKitSendDanmakuButton(metrics: metrics, action: onOpenDanmakuComposer)
                    .frame(width: metrics.controlHeight, height: metrics.controlHeight)
                    .biliPlayerClearGlass(interactive: true, in: Circle())
                    .biliPlayerExpandedHitTarget(metrics: metrics)
            } else if layoutSpec.showsDanmakuToggle && layoutSpec.showsDanmakuCompose {
                HStack(spacing: 4) {
                    VideoDetailDanmakuToggleButton(
                        isEnabled: isDanmakuEnabled, metrics: metrics, action: onToggleDanmaku)
                    Color.white.opacity(0.28).frame(width: 0.5, height: metrics.controlHeight * 0.44)
                    SurfaceOnlyUIKitSendDanmakuButton(metrics: metrics, action: onOpenDanmakuComposer)
                        .frame(width: metrics.controlHeight, height: metrics.controlHeight)
                }
                .padding(.horizontal, 4)
                .biliPlayerClearGlass(interactive: true, in: Capsule())
                .biliPlayerExpandedHitTarget(metrics: metrics)
            } else if layoutSpec.showsDanmakuToggle {
                VideoDetailDanmakuToggleButton(
                    isEnabled: isDanmakuEnabled, metrics: metrics, action: onToggleDanmaku)
                    .biliPlayerClearGlass(interactive: true, in: Circle())
                    .biliPlayerExpandedHitTarget(metrics: metrics)
            }
            if layoutSpec.showsInlineSubtitleButton && hasSelectableSubtitleTracks {
                subtitleButton
                    .frame(width: metrics.controlHeight, height: metrics.controlHeight)
                    .biliPlayerClearGlass(interactive: true, in: Circle())
                    .biliPlayerExpandedHitTarget(metrics: metrics)
            }
            if layoutSpec.mode == .landscapeFullscreen && layoutSpec.showsInlineSpeed
                && layoutSpec.showsInlineQualityOnTrailing && qualityStore.hasQualityMenu {
                VideoDetailInlineQualityMenuControl(
                    store: qualityStore, metrics: metrics, isLandscape: usesInlineMenus,
                    usesInlineMenu: usesInlineMenus, usesStandaloneGlass: true,
                    onPress: onQualityPress, onMenuWillOpen: onMenuWillOpen, onMenuDidClose: onMenuDidClose,
                    selectPlayVariant: selectPlayVariant)
                PlayerNativeSelectorPill(metrics: metrics) {
                    VideoDetailPlaybackSpeedMenuButton(
                        playbackRate: viewModel.playbackRate, metrics: metrics,
                        onMenuWillOpen: onMenuWillOpen, onMenuDidClose: onMenuDidClose,
                        onSelectRate: onSelectPlaybackRate)
                }
            } else if layoutSpec.showsInlineSpeed && layoutSpec.showsInlineQualityOnTrailing && qualityStore.hasQualityMenu {
                HStack(spacing: 2) {
                    VideoDetailInlineQualityMenuControl(
                        store: qualityStore, metrics: metrics, isLandscape: usesInlineMenus,
                        usesInlineMenu: usesInlineMenus, usesStandaloneGlass: false,
                        onPress: onQualityPress, onMenuWillOpen: onMenuWillOpen, onMenuDidClose: onMenuDidClose,
                        selectPlayVariant: selectPlayVariant)
                    Color.white.opacity(0.28).frame(width: 0.5, height: metrics.controlHeight * 0.44)
                    VideoDetailPlaybackSpeedMenuButton(
                        playbackRate: viewModel.playbackRate, metrics: metrics,
                        onMenuWillOpen: onMenuWillOpen, onMenuDidClose: onMenuDidClose,
                        onSelectRate: onSelectPlaybackRate
                    ).fixedSize(horizontal: true, vertical: false).frame(height: metrics.controlHeight)
                }
                .padding(.horizontal, 4)
                .biliPlayerClearGlass(interactive: true, in: Capsule())
                .biliPlayerExpandedHitTarget(metrics: metrics)
            } else if layoutSpec.showsInlineSpeed {
                PlayerNativeSelectorPill(metrics: metrics) {
                    VideoDetailPlaybackSpeedMenuButton(
                        playbackRate: viewModel.playbackRate, metrics: metrics,
                        onMenuWillOpen: onMenuWillOpen, onMenuDidClose: onMenuDidClose,
                        onSelectRate: onSelectPlaybackRate)
                }
            } else if layoutSpec.showsInlineQualityOnTrailing && qualityStore.hasQualityMenu {
                VideoDetailInlineQualityMenuControl(
                    store: qualityStore, metrics: metrics, isLandscape: usesInlineMenus,
                    usesInlineMenu: usesInlineMenus, usesStandaloneGlass: true,
                    onPress: onQualityPress, onMenuWillOpen: onMenuWillOpen, onMenuDidClose: onMenuDidClose,
                    selectPlayVariant: selectPlayVariant)
            }
        }
    }
    @ViewBuilder private var subtitleButton: some View {
        if usesInlineMenus {
            VideoDetailSubtitleMenuButton(
                store: subtitleStore, metrics: metrics, onMenuWillOpen: onMenuWillOpen,
                onMenuDidClose: onMenuDidClose, onSelect: onSelectSubtitleTrack)
        } else {
            VideoDetailSubtitleControlButton(
                store: subtitleStore, metrics: metrics, onSelect: onShowPortraitSubtitleSheet)
        }
    }
}

private struct VideoDetailClusterCastButton: View {
    @Environment(\.appThemeTintColor) private var appTintColor
    @ObservedObject private var castManager = DLNACastSessionManager.shared
    let diameter: CGFloat
    let iconSize: CGFloat
    let action: () -> Void
    var body: some View {
        let isActive = castManager.isAnyCastActive
        Button {
            Haptics.light()
            action()
        } label: {
            ZStack {
                if isActive {
                    Circle()
                        .fill(appTintColor.opacity(0.36))
                        .frame(width: max(diameter - 4, 22), height: max(diameter - 4, 22))
                        .overlay {
                            Circle().strokeBorder(Color.white.opacity(0.55), lineWidth: 0.8)
                        }
                }
                Image(systemName: "tv.badge.wifi")
                    .font(.system(size: iconSize, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .offset(y: -0.25)
            }
            .frame(width: diameter, height: diameter)
            .overlay(alignment: .topTrailing) {
                if isActive {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 6.5, height: 6.5)
                        .overlay {
                            Circle().strokeBorder(Color.black.opacity(0.55), lineWidth: 0.9)
                        }
                        .offset(x: -2, y: 2)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isActive ? "投屏中" : "投屏")
        .accessibilityHint("轻点打开投屏控台，支持隔空播放与局域网设备")
        .accessibilityValue(isActive ? "已连接" : "未连接")
        .accessibilityIdentifier("ui.player.cast.button")
    }
}

private struct VideoDetailTopTrailingActionCluster: View {
    @Environment(\.playerNativeControlMetrics) private var metrics
    var diameter: CGFloat? = nil
    var usesIndependentGlass = false
    let showsListenButton: Bool
    let isSwitchingListenMode: Bool
    let onToggleListen: () -> Void
    let onMinimizeToInAppMiniPlayer: (() -> Void)?
    let onOpenCast: (() -> Void)?
    let onMorePressBegan: () -> Void
    let onMorePressEnded: () -> Void
    let onMoreAction: (() -> Void)?
    private var resolvedDiameter: CGFloat { diameter ?? metrics.controlHeight }
    private var iconSize: CGFloat {
        PlayerFullscreenChromeMetricsPolicy.topBarIconSize(
            diameter: resolvedDiameter, metrics: metrics, usesIndependentGlass: usesIndependentGlass)
    }
    private var divider: some View {
        Color.white.opacity(0.24).frame(width: 0.5, height: resolvedDiameter * 0.44)
    }
    @ViewBuilder private func controlGlass<Control: View>(_ control: Control) -> some View {
        if usesIndependentGlass {
            control.biliPlayerClearGlass(interactive: true, in: Circle())
        } else { control }
    }
    var body: some View {
        let showsMini = onMinimizeToInAppMiniPlayer != nil
        let showsCast = onOpenCast != nil
        let showsMore = onMoreAction != nil
        let itemCount = (showsListenButton ? 1 : 0) + (showsMini ? 1 : 0) + (showsCast ? 1 : 0) + (showsMore ? 1 : 0)
        if itemCount > 0 {
            let hitInset = max((44 - resolvedDiameter) / 2, 0)
            HStack(spacing: usesIndependentGlass ? 8 : 2) {
                if showsListenButton {
                    controlGlass(Button {
                        guard !isSwitchingListenMode else { return }
                        Haptics.light()
                        onToggleListen()
                    } label: {
                        Group {
                            if isSwitchingListenMode {
                                ProgressView().controlSize(.mini).tint(.white)
                            } else {
                                Image(systemName: "headphones")
                                    .font(.system(size: iconSize, weight: .semibold))
                                    .foregroundStyle(.white)
                            }
                        }
                        .frame(width: resolvedDiameter, height: resolvedDiameter)
                        .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isSwitchingListenMode)
                    .accessibilityLabel("听视频")
                    .accessibilityIdentifier("ui.player.listen.top"))
                    if !usesIndependentGlass && (showsMini || showsCast || showsMore) { divider }
                }
                if let onMinimizeToInAppMiniPlayer {
                    controlGlass(Button {
                        Haptics.light()
                        onMinimizeToInAppMiniPlayer()
                    } label: {
                        Image(systemName: "pip.enter")
                            .font(.system(size: iconSize, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: resolvedDiameter, height: resolvedDiameter)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("应用内小窗")
                    .accessibilityHint("轻点将当前视频收起为应用内悬浮小窗")
                    .accessibilityIdentifier("ui.player.inAppMiniPlayer.button"))
                    if !usesIndependentGlass && (showsCast || showsMore) { divider }
                }
                if let onOpenCast {
                    controlGlass(VideoDetailClusterCastButton(diameter: resolvedDiameter, iconSize: iconSize, action: onOpenCast))
                    if !usesIndependentGlass && showsMore { divider }
                }
                if let onMoreAction {
                    controlGlass(SurfaceOnlyUIKitMoreControlsButton(
                        metrics: metrics.sized(controlHeight: resolvedDiameter, iconSize: usesIndependentGlass ? iconSize : max(iconSize - 2, 11)),
                        systemImageName: "ellipsis",
                        onPressBegan: onMorePressBegan,
                        onPressEnded: onMorePressEnded,
                        action: onMoreAction
                    )
                    .frame(width: resolvedDiameter, height: resolvedDiameter))
                }
            }
            .padding(.horizontal, !usesIndependentGlass && itemCount > 1 ? 4 : 0)
            .frame(height: resolvedDiameter)
            .biliPlayerClearGlass(interactive: true, in: Capsule(), isEnabled: !usesIndependentGlass)
            .biliPlayerExpandedHitTarget(horizontal: hitInset, vertical: hitInset)
        }
    }
}

private struct VideoDetailTopChromeBar: View {
    @Environment(\.playerNativeControlMetrics) private var metrics
    let title: String
    let isFullscreen: Bool
    var showsListenButton = false
    var isSwitchingListenMode = false
    var onToggleListen: () -> Void = {}
    var onMinimizeToInAppMiniPlayer: (() -> Void)? = nil
    let onOpenCast: () -> Void
    var onMorePressBegan: () -> Void = {}
    var onMorePressEnded: () -> Void = {}
    var onMoreAction: (() -> Void)? = nil
    var onNavigateBack: (() -> Void)? = nil
    var onExitFullscreen: (() -> Void)? = nil
    var onReturnToOrigin: (() -> Void)? = nil
    var body: some View {
        let controlHeight = PlayerFullscreenChromeMetricsPolicy.topBarControlHeight(
            metrics: metrics, isFullscreen: isFullscreen)
        PlayerNativeTopBar(title: title, metrics: metrics) {
            if isFullscreen {
                if VideoDetailIPadPlayerBackButtonPolicy.showsFullscreenStatusBarBackButton(
                    userInterfaceIdiom: UIDevice.current.userInterfaceIdiom,
                    hasBackAction: onNavigateBack != nil
                ) {
                    VideoDetailIPadPlayerBackButton(
                        diameter: controlHeight,
                        iconSizeOverride: metrics.iconSize,
                        isFullscreenActive: true,
                        onBack: onNavigateBack ?? {},
                        onExitFullscreen: onExitFullscreen ?? onNavigateBack ?? {},
                        onReturnToOrigin: onReturnToOrigin)
                } else if let onExitFullscreen {
                    VideoDetailFullscreenCloseButton(
                        diameter: controlHeight, iconSizeOverride: metrics.iconSize, action: onExitFullscreen)
                }
            }
        } trailing: {
            VideoDetailTopTrailingActionCluster(
                diameter: controlHeight,
                usesIndependentGlass: isFullscreen,
                showsListenButton: showsListenButton,
                isSwitchingListenMode: isSwitchingListenMode,
                onToggleListen: onToggleListen,
                onMinimizeToInAppMiniPlayer: isFullscreen ? nil : onMinimizeToInAppMiniPlayer,
                onOpenCast: onOpenCast,
                onMorePressBegan: onMorePressBegan,
                onMorePressEnded: onMorePressEnded,
                onMoreAction: onMoreAction)
        }
    }
}

private struct VideoDetailFullscreenCloseButton: View {
    let diameter: CGFloat
    var iconSizeOverride: CGFloat? = nil
    let action: () -> Void
    var body: some View {
        let iconSize = iconSizeOverride ?? min(max((diameter * 0.40).rounded(.toNearestOrEven), 13), 16)
        let hitInset = max((44 - diameter) / 2, 0)
        Button {
            Haptics.light()
            action()
        } label: {
            PlayerNativeNavigationGlyph(symbol:"xmark",diameter:diameter,iconSize:iconSize)
        }
        .frame(width: diameter, height: diameter)
        .fixedSize()
        .buttonStyle(.plain)
        .biliPlayerClearGlass(interactive: true, in: Circle())
        .biliPlayerExpandedHitTarget(horizontal: hitInset, vertical: hitInset)
        .accessibilityLabel("退出全屏")
        .accessibilityIdentifier("ui.player.fullscreen.close")
    }
}

nonisolated enum VideoDetailIPadPlayerBackButtonPolicy {
    enum ShortTapActionKind: Equatable, Sendable {
        case navigateBack
        case exitFullscreen
    }

    static func showsEmbeddedTopLeadingBackButton(
        userInterfaceIdiom: UIUserInterfaceIdiom,
        isPortraitFeedChromeActive: Bool,
        showsFullscreenStatusControls: Bool,
        isFullscreenActive: Bool = false,
        hasBackAction: Bool
    ) -> Bool {
        // Non-fullscreen navigation back lives exclusively in the detail bottom toolbar so the
        // 16:9 video frame is never obscured by a top-left back button on iPhone or iPad.
        false
    }

    static func showsFullscreenStatusBarBackButton(
        userInterfaceIdiom: UIUserInterfaceIdiom,
        hasBackAction: Bool
    ) -> Bool {
        userInterfaceIdiom == .pad && hasBackAction
    }

    static func shortTapActionKind(isFullscreenActive: Bool) -> ShortTapActionKind {
        isFullscreenActive ? .exitFullscreen : .navigateBack
    }
}

struct VideoDetailIPadPlayerBackButton: View {
    @Environment(\.playerNativeControlMetrics) private var metrics
    var diameter: CGFloat? = nil
    var iconSizeOverride: CGFloat? = nil
    let isFullscreenActive: Bool
    let onBack: () -> Void
    let onExitFullscreen: () -> Void
    var onReturnToOrigin: (() -> Void)? = nil

    private var resolvedDiameter: CGFloat {
        diameter ?? metrics.controlHeight
    }

    private var iconSize: CGFloat {
        iconSizeOverride ?? min(max((resolvedDiameter * 0.42).rounded(.toNearestOrEven), 13), max(metrics.iconSize, 14))
    }

    private func performShortTap() {
        Haptics.light()
        switch VideoDetailIPadPlayerBackButtonPolicy.shortTapActionKind(isFullscreenActive: isFullscreenActive) {
        case .exitFullscreen:
            onExitFullscreen()
        case .navigateBack:
            onBack()
        }
    }

    private func performLongPressReturnToOrigin() {
        Haptics.light()
        if let onReturnToOrigin {
            onReturnToOrigin()
        } else {
            onBack()
        }
    }

    var body: some View {
        let hitInset = max((44 - resolvedDiameter) / 2, 0)
        PlayerNativeNavigationGlyph(symbol:"chevron.backward",diameter:resolvedDiameter,
            iconSize:iconSize,horizontalOffset:-0.5)
            .biliPlayerClearGlass(interactive: true, in: Circle())
            .biliPlayerExpandedHitTarget(horizontal: hitInset, vertical: hitInset)
            .gesture(
                LongPressGesture(minimumDuration: 0.45)
                    .onEnded { _ in performLongPressReturnToOrigin() }
                    .exclusively(before: TapGesture().onEnded { performShortTap() })
            )
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(isFullscreenActive ? "退出全屏" : "返回")
            .accessibilityHint(isFullscreenActive ? "轻点退出全屏，长按返回首页" : "轻点返回上一页，长按返回首页")
            .accessibilityAction { performShortTap() }
            .accessibilityAction(named: Text("返回首页")) { performLongPressReturnToOrigin() }
            .accessibilityIdentifier("video.detail.ipad.player-back")
    }
}

// MARK: - Portrait player paging (Issue #78)

extension VideoDetailShellSurfaceHost: PortraitFeedPagingPresenting {
    fileprivate func installPortraitFeedPaging(for session: PortraitFeedSession) {
        guard portraitFeedPagingViews == nil else { return }
        let views = PortraitFeedSurfacePagingViews()
        portraitFeedPagingViews = views
        playerClipContainerView.insertSubview(views.neighborImageView, belowSubview: playerContentContainerView)
        playerContentContainerView.insertSubview(views.placeholderImageView, aboveSubview: playbackTransitionImageView)
        views.placeholderImageView.pinEdges(to: playerContentContainerView)
        views.onRestoreNeighborContainer = { [weak self] in
            self?.restoreNeighborToClipContainerIfNeeded()
        }
        views.onLiveStandbyHandoffEnded = { [weak self] in
            self?.cancelLiveStandbyHandoffInvalidationObservation()
        }
        session.pagingPresenter = self
        let center = NotificationCenter.default
        center.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in
                self?.portraitFeedPagingViews?.clearStandbyPreview()
                self?.detailViewModel?.clearPortraitFeedStandby()
            }
            .store(in: &cancellables)
        center.publisher(for: UIApplication.didReceiveMemoryWarningNotification)
            .sink { [weak self] _ in
                self?.portraitFeedPagingViews?.clearStandbyPreview()
                self?.detailViewModel?.clearPortraitFeedStandby()
            }
            .store(in: &cancellables)
    }
    /// A detail page that enters the portrait player from its 竖屏 button gets the paging views then.
    func attachPortraitFeedPagingIfNeeded() {
        guard !isTornDown, portraitFeedPagingViews == nil, let session = detailViewModel?.portraitFeed else { return }
        installPortraitFeedPaging(for: session)
        setNeedsLayout()
    }
    /// Landscape pictures sit above the middle in the portrait player, as in the official client. Only the
    /// picture layers move (video, transition frame, danmaku, incoming cover); the controls stay in place.
    fileprivate func applyPortraitFeedVideoLift() {
        // Pages that never showed the portrait player keep their layers untouched.
        guard portraitFeedPagingViews != nil else { return }
        let isActive = detailViewModel?.isPortraitFeedPresentationActive == true
            && rotationCoordinator.isPortraitFullscreen && !rotationCoordinator.layoutLandscape
        func translation(forAspectRatio aspectRatio: CGFloat) -> CGAffineTransform {
            guard isActive else { return .identity }
            let lift = PortraitFeedChromePolicy.videoLift(containerSize: bounds.size, aspectRatio: aspectRatio)
            return lift == 0 ? .identity : CGAffineTransform(translationX: 0, y: -lift)
        }
        let pictureTransform = translation(forAspectRatio: state.videoAspectRatio)
        // Danmaku uses the full visible portrait-feed canvas for lifted landscape pictures so `displayArea`
        // (`1/4` / `半屏` / `3/4` / `全屏`) scales naturally without covering top/bottom controls.
        let topSafeInset = window.map { max(0, $0.safeAreaInsets.top - convert(CGPoint.zero, to: $0).y) } ?? 0
        let bottomSafeInset =
            window.map {
                max(0, $0.safeAreaInsets.bottom - max(0, $0.bounds.height - convert(CGPoint(x: 0, y: bounds.height), to: $0).y))
            } ?? safeAreaInsets.bottom
        let usesVerticalRightRail =
            AdaptiveLayoutPolicy.usesVerticalTrailingChromeRail(for: window)
            && !(detailViewModel?.libraryStore.duoBarAxis.disablesVerticalBar ?? false)
        let bottomBarClearance = PortraitFeedChromePolicy.swipeFeedBottomClearance(
            usesVerticalRightRail: usesVerticalRightRail)
        let danmakuBand =
            isActive
            ? PortraitFeedChromePolicy.danmakuBand(
                containerSize: bounds.size, aspectRatio: state.videoAspectRatio,
                topSafeInset: topSafeInset, bottomSafeInset: bottomSafeInset,
                bottomBarClearance: bottomBarClearance)
            : nil
        let liftedPictureFrame =
            danmakuBand == nil
            ? nil
            : PortraitFeedChromePolicy.coverFrame(in: bounds.size, aspectRatio: state.videoAspectRatio)
        nativeDanmakuController.setPortraitFeedBand(danmakuBand, pictureFrame: liftedPictureFrame)
        let danmakuTransform = danmakuBand == nil ? pictureTransform : .identity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        UIView.performWithoutAnimation {
            for view: UIView in [surfaceHostView, playbackTransitionImageView] where view.transform != pictureTransform {
                view.transform = pictureTransform
            }
            if nativeDanmakuController.containerView.transform != danmakuTransform {
                nativeDanmakuController.containerView.transform = danmakuTransform
            }
            if let placeholder = portraitFeedPagingViews?.placeholderImageView {
                if placeholder.transform != .identity { placeholder.transform = .identity }
                placeholder.setNeedsLayout()
            }
        }
        CATransaction.commit()
    }
    private func syncPortraitFeedVideoGeometryBeforeReveal(video: VideoItem?, player: PlayerStateViewModel?) {
        guard !isTornDown, !isContentLoanedToFullscreenStage else { return }
        if let ratio = player?.videoAspectRatio ?? video.flatMap(VideoDetailInitialVideoGeometry.metadataAspectRatio(for:)),
            ratio.isFinite, ratio > 0.1
        {
            setVideoAspectRatio(ratio)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        UIView.performWithoutAnimation {
            applyPortraitFeedVideoLift()
        }
        CATransaction.commit()
    }
    /// Landscape fullscreen borrows the picture layers, which must not carry the portrait player's lift.
    fileprivate func resetPortraitFeedVideoLift() {
        nativeDanmakuController.setPortraitFeedBand(nil, pictureFrame: nil)
        for view: UIView in [surfaceHostView, playbackTransitionImageView, nativeDanmakuController.containerView]
        where view.transform != .identity {
            view.transform = .identity
        }
    }
    fileprivate func tearDownPortraitFeedPaging() {
        cancelLiveStandbyHandoffInvalidationObservation()
        resetPortraitFeedPagingOverlayAlpha(animated: false)
        guard let views = portraitFeedPagingViews else { return }
        views.tearDown()
        views.neighborImageView.removeFromSuperview()
        views.placeholderImageView.removeFromSuperview()
        portraitFeedPagingViews = nil
        portraitFeedPagingOffset = 0
        cachedNeighborLift = 0
        cachedNeighborBaseY = 0
        cachedNeighborDirection = nil
        cachedNeighborImage = nil
        isPortraitFeedPagingInteractive = false
        isCommittingPortraitFeedLiveStandbyHandoff = false
        committingPortraitFeedLiveStandbyVideo = nil
    }
    private func restoreNeighborToClipContainerIfNeeded() {
        guard let views = portraitFeedPagingViews else { return }
        if views.neighborImageView.superview !== playerClipContainerView {
            playerClipContainerView.insertSubview(views.neighborImageView, belowSubview: playerContentContainerView)
        }
        views.neighborImageView.transform = .identity
        layoutPortraitFeedNeighbor()
    }
    /// Keeps the incoming cover or parked standby preview layer positioned cleanly for drag or live handoff.
    fileprivate func layoutPortraitFeedNeighbor() {
        guard !isPortraitFeedPagingInteractive, let views = portraitFeedPagingViews, !views.neighborImageView.isHidden
        else { return }
        if views.isLiveStandbyHandoffActive {
            views.neighborImageView.transform = .identity
            views.neighborImageView.frame = playerContentContainerView.bounds
            return
        }
        let baseOffset: CGFloat
        if let direction = views.direction {
            baseOffset = direction == .next ? bounds.height : -bounds.height
        } else if views.hasStandbyPreview {
            // Park inside the visible viewport underneath opaque `playerContentContainerView` so CoreAnimation
            // never culls `AVPlayerLayer` Frame-0 rendering before the swipe gesture begins.
            views.neighborImageView.transform = .identity
            views.neighborImageView.frame = bounds
            return
        } else {
            return
        }
        views.neighborImageView.transform = .identity
        views.neighborImageView.frame = bounds.offsetBy(dx: 0, dy: baseOffset + portraitFeedPagingOffset)
    }
    private func canBeginPortraitFeedLiveStandbyHandoff(
        for video: VideoItem, views: PortraitFeedSurfacePagingViews
    ) -> Bool {
        guard views.canBeginLiveStandbyHandoff(for: video),
            let previewPlayer = views.standbyPreviewPlayer,
            let detailViewModel
        else { return false }
        return detailViewModel.canBeginPortraitFeedLiveStandbyHandoff(for: video, previewPlayer: previewPlayer)
    }
    private static func isPortraitFeedAirPlayRouteActive(routeName: String?) -> Bool {
        #if DEBUG
            if let override = PortraitFeedStandbyTestHooks.airPlayRouteActiveOverride {
                return override
            }
        #endif
        return routeName != nil
    }
    private func hasActivePromotedLiveStandbyHandoff(
        for video: VideoItem? = nil, views: PortraitFeedSurfacePagingViews,
        detailViewModel: VideoDetailViewModel? = nil
    ) -> Bool {
        guard let detailViewModel = detailViewModel ?? self.detailViewModel,
            let livePlayer = views.neighborImageView.previewPlayer,
            let stablePlayer = detailViewModel.stablePlayerViewModel,
            detailViewModel.playbackContentMode != .audioOnly,
            !stablePlayer.isTerminated,
            !stablePlayer.isStandbyPrewarmFailed,
            stablePlayer.errorMessage == nil,
            !stablePlayer.isExternalPlaybackActive,
            !stablePlayer.isExternalPlaybackActivePublished,
            !Self.isPortraitFeedAirPlayRouteActive(routeName: DLNACastSessionManager.shared.airPlayRouteName),
            stablePlayer.standbyPreviewAVPlayer === livePlayer
        else { return false }
        if case .failed = stablePlayer.playbackPhase { return false }
        if let expectedBVID = video?.bvid ?? views.liveStandbyHandoffVideo?.bvid {
            return stablePlayer.metricsID == expectedBVID
        }
        return true
    }
    private func cancelLiveStandbyHandoffInvalidationObservation() {
        referenceStandbyVisualWait?.cancel();referenceStandbyVisualWait=nil
        liveStandbyHandoffCancellables.removeAll()
    }
    /// Hold only an exact paused preview's visual layer while the actual
    /// confirmed shared receipt resolves. Never wait on the playback/native
    /// path, activate audio, or retain a speculative media permit here.
    @discardableResult private func waitForConfirmedReferenceStandbyVisualHandoff(
        for video:VideoItem,views:PortraitFeedSurfacePagingViews,detailViewModel:VideoDetailViewModel)->Bool {
        guard views.isLiveStandbyHandoffActive,
              ReferencePortraitStandbyVisualHandoffPolicy.decide(promoted:false,
                exactPending:detailViewModel.hasPendingReferencePortraitLiveHandoff(for:video,previewPlayer:views.neighborImageView.previewPlayer),
                deadlineElapsed:false) == .holdPreview else{return false}
        if referenceStandbyVisualWait != nil{return true}
        cancelLiveStandbyHandoffInvalidationObservation()
        let generation=views.placeholderGeneration
        detailViewModel.$stablePlayerViewModel
            .sink{[weak self,weak views,weak detailViewModel] _ in
                Task{@MainActor in
                    guard let self,let views,let detailViewModel,!self.isTornDown,
                          self.portraitFeedPagingViews===views,views.isLiveStandbyHandoffActive,
                          views.placeholderGeneration==generation else{return}
                    switch ReferencePortraitStandbyVisualHandoffPolicy.decide(
                        promoted:self.hasActivePromotedLiveStandbyHandoff(for:video,views:views,detailViewModel:detailViewModel),
                        exactPending:detailViewModel.hasPendingReferencePortraitLiveHandoff(for:video,previewPlayer:views.neighborImageView.previewPlayer),
                        deadlineElapsed:false) {
                    case .promoted:
                        self.observePromotedLiveStandbyHandoffInvalidation(for:video,views:views,detailViewModel:detailViewModel)
                    case .cover:
                        self.rollbackPortraitFeedLiveStandbyHandoff(for:video,views:views)
                    case .holdPreview:break
                    }
                }
            }.store(in:&liveStandbyHandoffCancellables)
        referenceStandbyVisualWait=Task{@MainActor [weak self,weak views,weak detailViewModel] in
            do{try await Task.sleep(nanoseconds:ReferencePortraitStandbyVisualHandoffPolicy.deadlineNanoseconds)}catch{return}
            guard let self,let views,let detailViewModel,!self.isTornDown,
                  self.portraitFeedPagingViews===views,views.isLiveStandbyHandoffActive,
                  views.placeholderGeneration==generation else{return}
            self.referenceStandbyVisualWait=nil
            switch ReferencePortraitStandbyVisualHandoffPolicy.decide(
                promoted:self.hasActivePromotedLiveStandbyHandoff(for:video,views:views,detailViewModel:detailViewModel),
                exactPending:detailViewModel.hasPendingReferencePortraitLiveHandoff(for:video,previewPlayer:views.neighborImageView.previewPlayer),
                deadlineElapsed:true) {
            case .promoted:self.observePromotedLiveStandbyHandoffInvalidation(for:video,views:views,detailViewModel:detailViewModel)
            case .cover,.holdPreview:self.rollbackPortraitFeedLiveStandbyHandoff(for:video,views:views)
            }
        }
        return true
    }
    private func withdrawPromotedLiveStandbyHandoffIfCurrent(expectedBVID: String, generation: UInt64) {
        guard !isTornDown, let views = portraitFeedPagingViews else { return }
        if views.withdrawLiveStandbyHandoff(expectedBVID: expectedBVID, generation: generation) {
            cancelLiveStandbyHandoffInvalidationObservation()
        }
    }
    private func observePromotedLiveStandbyHandoffInvalidation(
        for video: VideoItem, views: PortraitFeedSurfacePagingViews, detailViewModel: VideoDetailViewModel
    ) {
        cancelLiveStandbyHandoffInvalidationObservation()
        guard !isTornDown, !isContentLoanedToFullscreenStage, views.isLiveStandbyHandoffActive else { return }
        let expectedBVID = video.bvid
        let generation = views.placeholderGeneration
        guard let promotedPlayer = detailViewModel.stablePlayerViewModel,
            let livePlayer = views.neighborImageView.previewPlayer,
            hasActivePromotedLiveStandbyHandoff(for: video, views: views, detailViewModel: detailViewModel)
        else {
            withdrawPromotedLiveStandbyHandoffIfCurrent(expectedBVID: expectedBVID, generation: generation)
            return
        }
        let initialEngineBindingRevision = promotedPlayer.engineBindingRevision
        var observers = Set<AnyCancellable>()
        detailViewModel.$stablePlayerViewModel
            .sink { [weak self, weak promotedPlayer] currentPlayer in
                guard let promotedPlayer,
                    currentPlayer === promotedPlayer,
                    currentPlayer?.metricsID == expectedBVID
                else {
                    self?.withdrawPromotedLiveStandbyHandoffIfCurrent(
                        expectedBVID: expectedBVID, generation: generation)
                    return
                }
            }
            .store(in: &observers)
        detailViewModel.$playbackContentMode
            .sink { [weak self] contentMode in
                if contentMode == .audioOnly {
                    self?.withdrawPromotedLiveStandbyHandoffIfCurrent(
                        expectedBVID: expectedBVID, generation: generation)
                }
            }
            .store(in: &observers)
        promotedPlayer.errorMessagePublisher
            .sink { [weak self, weak promotedPlayer] errorMessage in
                guard let promotedPlayer else {
                    self?.withdrawPromotedLiveStandbyHandoffIfCurrent(
                        expectedBVID: expectedBVID, generation: generation)
                    return
                }
                if errorMessage != nil || promotedPlayer.isTerminated || promotedPlayer.isStandbyPrewarmFailed {
                    self?.withdrawPromotedLiveStandbyHandoffIfCurrent(
                        expectedBVID: expectedBVID, generation: generation)
                }
            }
            .store(in: &observers)
        promotedPlayer.playbackPhasePublisher
            .sink { [weak self, weak promotedPlayer, weak livePlayer] phase in
                guard let promotedPlayer, let livePlayer else {
                    self?.withdrawPromotedLiveStandbyHandoffIfCurrent(
                        expectedBVID: expectedBVID, generation: generation)
                    return
                }
                if case .failed = phase {
                    self?.withdrawPromotedLiveStandbyHandoffIfCurrent(
                        expectedBVID: expectedBVID, generation: generation)
                    return
                }
                if promotedPlayer.isTerminated
                    || promotedPlayer.isStandbyPrewarmFailed
                    || promotedPlayer.standbyPreviewAVPlayer !== livePlayer
                {
                    self?.withdrawPromotedLiveStandbyHandoffIfCurrent(
                        expectedBVID: expectedBVID, generation: generation)
                }
            }
            .store(in: &observers)
        promotedPlayer.engineBindingRevisionPublisher
            .sink { [weak self, weak promotedPlayer, weak livePlayer] revision in
                guard let promotedPlayer, let livePlayer,
                    revision == initialEngineBindingRevision,
                    promotedPlayer.standbyPreviewAVPlayer === livePlayer
                else {
                    self?.withdrawPromotedLiveStandbyHandoffIfCurrent(
                        expectedBVID: expectedBVID, generation: generation)
                    return
                }
            }
            .store(in: &observers)
        promotedPlayer.isExternalPlaybackActivePublishedPublisher
            .sink { [weak self, weak promotedPlayer] isExternalActive in
                guard let promotedPlayer else {
                    self?.withdrawPromotedLiveStandbyHandoffIfCurrent(
                        expectedBVID: expectedBVID, generation: generation)
                    return
                }
                if isExternalActive || promotedPlayer.isExternalPlaybackActive {
                    self?.withdrawPromotedLiveStandbyHandoffIfCurrent(
                        expectedBVID: expectedBVID, generation: generation)
                }
            }
            .store(in: &observers)
        DLNACastSessionManager.shared.$airPlayRouteName
            .sink { [weak self] routeName in
                if Self.isPortraitFeedAirPlayRouteActive(routeName: routeName) {
                    self?.withdrawPromotedLiveStandbyHandoffIfCurrent(
                        expectedBVID: expectedBVID, generation: generation)
                }
            }
            .store(in: &observers)
        if views.isLiveStandbyHandoffActive, views.placeholderGeneration == generation {
            liveStandbyHandoffCancellables = observers
        }
    }
    private func rollbackPortraitFeedLiveStandbyHandoff(
        for video: VideoItem?, views: PortraitFeedSurfacePagingViews
    ) {
        cancelLiveStandbyHandoffInvalidationObservation()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        UIView.performWithoutAnimation {
            views.rollbackLiveStandbyHandoff(showingPlaceholderFor: video)
            self.portraitFeedPagingOffset = 0
            self.updatePausedHeaderClipLayout()
            self.restoreNeighborToClipContainerIfNeeded()
        }
        CATransaction.commit()
    }
    func portraitFeedUpdateStandbyPreview(for video: VideoItem?, player: AVPlayer?) {
        guard let views = portraitFeedPagingViews, !isTornDown, !isContentLoanedToFullscreenStage else { return }
        if video == nil,player == nil,views.isLiveStandbyHandoffActive,
           let target=views.liveStandbyHandoffVideo,let detailViewModel,
           detailViewModel.hasPendingReferencePortraitLiveHandoff(for:target,previewPlayer:views.neighborImageView.previewPlayer) {
            return
        }
        if video == nil, player == nil, views.isLiveStandbyHandoffActive,
            isCommittingPortraitFeedLiveStandbyHandoff || !hasActivePromotedLiveStandbyHandoff(views: views)
        {
            rollbackPortraitFeedLiveStandbyHandoff(
                for: committingPortraitFeedLiveStandbyVideo ?? views.liveStandbyHandoffVideo, views: views)
            return
        }
        views.bindStandbyPreview(for: video, player: player)
        if player != nil, !isPortraitFeedPagingInteractive, !views.isLiveStandbyHandoffActive {
            layoutPortraitFeedNeighbor()
        }
    }
    private func updateCachedNeighborGeometryIfNeeded(
        direction: PortraitFeedDirection?, neighborImageView: PortraitFeedAlignedCoverView
    ) {
        let currentImage = neighborImageView.image
        guard cachedNeighborDirection != direction || cachedNeighborImage !== currentImage else { return }
        cachedNeighborDirection = direction
        cachedNeighborImage = currentImage
        if let direction {
            cachedNeighborBaseY = direction == .next ? bounds.height : -bounds.height
            cachedNeighborLift = 0
        } else {
            cachedNeighborBaseY = 0
            cachedNeighborLift = 0
        }
    }
    private func applyPortraitFeedPagingTransformsFastPath() {
        let targetTy = portraitFeedPagingOffset
        let contentTransform: CGAffineTransform =
            targetTy == 0 ? .identity : CGAffineTransform(translationX: 0, y: targetTy)
        playerContentContainerView.transform = contentTransform
        if !playerFadeCoverView.isHidden {
            playerFadeCoverView.transform = contentTransform
        }
        guard let views = portraitFeedPagingViews, !views.neighborImageView.isHidden else { return }
        let neighborView = views.neighborImageView
        let targetCenter = CGPoint(x: bounds.midX, y: bounds.midY)
        if neighborView.bounds != bounds { neighborView.bounds = bounds }
        if neighborView.center != targetCenter { neighborView.center = targetCenter }
        neighborView.transform = CGAffineTransform(
            translationX: 0, y: cachedNeighborBaseY + targetTy - cachedNeighborLift)
    }
    var portraitFeedPagingContainerHeight: CGFloat { bounds.height }
    func portraitFeedPagingDidBegin(previous: VideoItem?, next: VideoItem?) {
        guard let views = portraitFeedPagingViews, !isTornDown else { return }
        if views.isLiveStandbyHandoffActive {
            views.hidePlaceholder(animated: false)
        }
        isPortraitFeedPagingInteractive = true
        portraitFeedPagingOverlayFadeGeneration &+= 1
        let currentAlpha = CGFloat(
            overlayHostingController.view.layer.presentation()?.opacity ?? Float(portraitFeedPagingOverlayAlpha))
        overlayHostingController.view.layer.removeAnimation(forKey: "opacity")
        portraitFeedPagingInitialOverlayAlpha = isTransitionChromeHidden ? 1 : max(0, min(1, currentAlpha))
        portraitFeedPagingOverlayAlpha = portraitFeedPagingInitialOverlayAlpha
        applyEffectiveOverlayAlpha()
        cachedNeighborDirection = nil
        cachedNeighborImage = nil
        views.prepareImages(for: [next, previous].compactMap { $0 })
    }
    func portraitFeedPagingUpdate(offset: CGFloat, direction: PortraitFeedDirection?, neighbor: VideoItem?) {
        guard let views = portraitFeedPagingViews, !isTornDown, !isContentLoanedToFullscreenStage else { return }
        views.showNeighbor(neighbor, direction: direction)
        updateCachedNeighborGeometryIfNeeded(direction: direction, neighborImageView: views.neighborImageView)
        portraitFeedPagingOffset = offset
        portraitFeedPagingOverlayAlpha = PortraitFeedPagingOverlayFadePolicy.interactiveOverlayAlpha(
            forOffset: offset, initialAlpha: portraitFeedPagingInitialOverlayAlpha)
        applyEffectiveOverlayAlpha()
        applyPortraitFeedPagingTransformsFastPath()
    }
    func portraitFeedPagingFinish(
        direction: PortraitFeedDirection?, neighbor: VideoItem?, velocity: CGFloat,
        completion: @escaping @MainActor () -> Void
    ) {
        guard let views = portraitFeedPagingViews, !isTornDown, !isContentLoanedToFullscreenStage else {
            isPortraitFeedPagingInteractive = false
            portraitFeedPagingOffset = 0
            resetPortraitFeedPagingOverlayAlpha(animated: false)
            completion()
            return
        }
        let committedNeighbor: VideoItem? = direction == nil ? nil : neighbor
        if let direction, let committedNeighbor {
            views.showNeighbor(committedNeighbor, direction: direction)
            updateCachedNeighborGeometryIfNeeded(direction: direction, neighborImageView: views.neighborImageView)
            if portraitFeedPagingOffset == 0 {
                UIView.performWithoutAnimation {
                    self.applyPortraitFeedPagingTransformsFastPath()
                }
            }
        }
        let height = max(bounds.height, 1)
        let targetOffset: CGFloat = committedNeighbor == nil ? 0 : (direction == .next ? -height : height)
        let distance = abs(targetOffset - portraitFeedPagingOffset)
        let reducesMotion = UIAccessibility.isReduceMotionEnabled
        let springVelocity: CGFloat = reducesMotion || distance < 1 ? 0 : min(abs(velocity) / distance, 6)
        portraitFeedPagingOverlayFadeGeneration &+= 1
        UIView.animate(
            withDuration: reducesMotion ? 0.18 : 0.32, delay: 0, usingSpringWithDamping: reducesMotion ? 1 : 0.9,
            initialSpringVelocity: springVelocity, options: [.beginFromCurrentState, .allowUserInteraction]
        ) {
            self.portraitFeedPagingOffset = targetOffset
            self.portraitFeedPagingOverlayAlpha = committedNeighbor == nil ? 1 : 0
            self.applyEffectiveOverlayAlpha()
            self.applyPortraitFeedPagingTransformsFastPath()
        } completion: { _ in
            self.isPortraitFeedPagingInteractive = false
            self.cachedNeighborDirection = nil
            self.cachedNeighborImage = nil
            if let committedNeighbor {
                var didBeginLiveHandoff = false
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                UIView.performWithoutAnimation {
                    self.nativeDanmakuController.resetForContentSwitch()
                    if let ratio = VideoDetailInitialVideoGeometry.metadataAspectRatio(for: committedNeighbor),
                        ratio.isFinite, ratio > 0.1
                    {
                        self.setVideoAspectRatio(ratio)
                    }
                    if let views = self.portraitFeedPagingViews,
                        self.canBeginPortraitFeedLiveStandbyHandoff(for: committedNeighbor, views: views)
                    {
                        views.beginLiveStandbyHandoff(for: committedNeighbor)
                        didBeginLiveHandoff = true
                        if self.nativeDanmakuController.containerView.superview === self.playerContentContainerView {
                            self.playerContentContainerView.insertSubview(
                                views.neighborImageView, belowSubview: self.nativeDanmakuController.containerView)
                        } else {
                            self.playerContentContainerView.insertSubview(
                                views.neighborImageView, aboveSubview: views.placeholderImageView)
                        }
                        views.neighborImageView.transform = .identity
                        views.neighborImageView.frame = self.playerContentContainerView.bounds
                        self.portraitFeedPagingOffset = 0
                        self.updatePausedHeaderClipLayout()
                        views.neighborImageView.setNeedsLayout()
                        views.neighborImageView.layoutIfNeeded()
                    } else {
                        self.portraitFeedPagingViews?.clearStandbyPreview()
                        self.portraitFeedPagingViews?.showPlaceholder(for: committedNeighbor)
                        self.portraitFeedPagingOffset = 0
                        self.updatePausedHeaderClipLayout()
                        self.portraitFeedPagingViews?.hideNeighbor(keepsStandbyPreview: false)
                        self.portraitFeedPagingViews?.neighborImageView.transform = .identity
                        self.layoutPortraitFeedNeighbor()
                    }
                }
                CATransaction.commit()
                self.isCommittingPortraitFeedLiveStandbyHandoff = didBeginLiveHandoff
                self.committingPortraitFeedLiveStandbyVideo = didBeginLiveHandoff ? committedNeighbor : nil
                completion()
                self.isCommittingPortraitFeedLiveStandbyHandoff = false
                self.committingPortraitFeedLiveStandbyVideo = nil
                if didBeginLiveHandoff, let views = self.portraitFeedPagingViews, views.isLiveStandbyHandoffActive {
                    if !self.hasActivePromotedLiveStandbyHandoff(for: committedNeighbor, views: views) {
                        if let detailViewModel=self.detailViewModel,
                           self.waitForConfirmedReferenceStandbyVisualHandoff(for:committedNeighbor,views:views,detailViewModel:detailViewModel) {
                            // The bounded preview-only observer will adopt or
                            // roll back. Do not block this native UI callback.
                        }else{self.rollbackPortraitFeedLiveStandbyHandoff(for:committedNeighbor,views:views)}
                    } else if self.liveStandbyHandoffCancellables.isEmpty, let detailViewModel = self.detailViewModel {
                        self.observePromotedLiveStandbyHandoffInvalidation(
                            for: committedNeighbor, views: views, detailViewModel: detailViewModel)
                    }
                }
                self.schedulePortraitFeedPagingOverlayReveal()
            } else {
                self.portraitFeedPagingViews?.hideNeighbor(keepsStandbyPreview: true)
                self.portraitFeedPagingViews?.neighborImageView.transform = .identity
                completion()
                UIView.performWithoutAnimation {
                    self.portraitFeedPagingOffset = 0
                    self.layoutPortraitFeedNeighbor()
                    self.updatePausedHeaderClipLayout()
                }
                self.portraitFeedPagingOverlayAlpha = 1
                self.applyEffectiveOverlayAlpha()
            }
        }
    }
    func portraitFeedPagingDidSettle(switchedTo video: VideoItem?) {
        guard let views = portraitFeedPagingViews else { return }
        guard let video, let detailViewModel else {
            if let detailViewModel, !state.playerViewModel.isTerminated {
                nativeDanmakuController.bind(
                    store: detailViewModel.danmakuRenderStore, playerViewModel: state.playerViewModel
                ) { [weak detailViewModel] playbackTime, underLoad in
                    detailViewModel?.updateDanmakuPlaybackTime(playbackTime, underLoad: underLoad)
                }
            }
            if !isPortraitFeedPagingInteractive { schedulePortraitFeedPagingOverlayReveal() }
            views.hidePlaceholder(animated: true)
            return
        }
        if views.isLiveStandbyHandoffActive,
            !hasActivePromotedLiveStandbyHandoff(for: video, views: views, detailViewModel: detailViewModel),
            !waitForConfirmedReferenceStandbyVisualHandoff(for:video,views:views,detailViewModel:detailViewModel)
        {
            rollbackPortraitFeedLiveStandbyHandoff(for:video,views:views)
        }
        if let ratio = VideoDetailInitialVideoGeometry.metadataAspectRatio(for: video),
            ratio.isFinite, ratio > 0.1
        {
            setVideoAspectRatio(ratio)
        }
        views.hidePlaceholderOnFirstFrame(
            of: detailViewModel.$stablePlayerViewModel.eraseToAnyPublisher(),
            expectedBVID: video.bvid,
            onBeforeReveal: { [weak self, weak detailViewModel] player in
                self?.syncPortraitFeedVideoGeometryBeforeReveal(video: detailViewModel?.detail, player: player)
            })
        if views.isLiveStandbyHandoffActive,
           hasActivePromotedLiveStandbyHandoff(for:video,views:views,detailViewModel:detailViewModel) {
            observePromotedLiveStandbyHandoffInvalidation(
                for:video,views:views,detailViewModel:detailViewModel)
        }
    }
}

// MARK: - Fullscreen supplemental shelf (one immutable video viewport, independent cards)

private struct SurfaceOnlyControlsOpacityModifier: ViewModifier {
    @ObservedObject var visibility: PlayerPlaybackControlsVisibilityModel
    let requiresHitTesting: Bool
    var forcesVisible = false
    func body(content: Content) -> some View {
        content
            .opacity(forcesVisible ? 1 : (visibility.isVisible ? visibility.opacity : 0))
            .allowsHitTesting(requiresHitTesting ? (forcesVisible || visibility.acceptsHitTesting) : false)
    }
}

private struct SurfaceOnlyScreenLockOverlayHost: View {
    @ObservedObject var visibility: PlayerPlaybackControlsVisibilityModel
    let isFullscreenActive: Bool
    let isLocked: Bool
    let isUnlockButtonVisible: Bool
    let showsPlaybackControlsAllowed: Bool
    let onToggleLock: () -> Void
    var body: some View {
        PlayerFullscreenScreenLockOverlay(
            isFullscreenActive: isFullscreenActive,
            isLocked: isLocked,
            isUnlockButtonVisible: isUnlockButtonVisible,
            showsPlaybackControls: showsPlaybackControlsAllowed && visibility.isVisible,
            playbackControlsOpacity: visibility.opacity,
            playbackControlsAllowsHitTesting: visibility.acceptsHitTesting,
            onToggleLock: onToggleLock)
    }
}

private struct FullscreenShelfHorizontalClip: Shape {
    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX, y: rect.minY - 8, width: rect.width, height: rect.height + 16))
    }
}

private struct VideoDetailFullscreenShelf: View {
    let detail: VideoItem
    let selectedCID: Int?
    @ObservedObject var relatedStore: VideoDetailRelatedRenderStore
    let selection: VideoDetailFullscreenShelfSection?
    let motion: FullscreenShelfMotionState
    let height: CGFloat
    let chapterTimeline: VideoChapterTimeline?
    let clock: PlayerPlaybackClock
    let previewContext: PlayerSeekPreviewContext?
    @State private var currentChapterID: TimeInterval? = nil
    @Environment(\.layoutDirection) private var layoutDirection
    var pgcItems: [VideoItem] = []
    var activePlayVariant: PlayVariant? = nil
    var streamInfo: PlayerShelfStreamInfo? = nil
    var hasSubtitles: Bool = false
    var showsCards: Bool = true
    var showsTabs: Bool = true
    let onSelect: (VideoDetailFullscreenShelfSection) -> Void
    let onChapter: (VideoChapterTimeline.Chapter) -> Void
    let loadChapterFrame: @MainActor (PlayerSeekPreviewContext, TimeInterval) async -> UIImage?
    let onClose: () -> Void
    let onComments: (() -> Void)?
    var onRestartPlayback: (() -> Void)? = nil
    var onOpenDetail: (() -> Void)? = nil
    let onPage: (VideoPage) -> Void
    let onSeasonEpisode: (VideoItem) -> Void
    let onRelated: (VideoItem) -> Void

    private var pages: [VideoPage] {
        var seen = Set<Int>()
        return (detail.pages ?? []).filter { seen.insert($0.cid).inserted }
    }
    private var seasonItems: [VideoItem] {
        guard let season = detail.ugcSeason else { return [] }
        var seen = Set<String>()
        return season.episodes.compactMap { $0.videoItem(in: season) }.filter { seen.insert($0.bvid).inserted }
    }
    private var nextItems: [VideoItem] {
        guard relatedStore.sourceBVID == detail.bvid else { return [] }
        var seen = Set<String>()
        return Array(relatedStore.related.filter { $0.bvid != detail.bvid && seen.insert($0.bvid).inserted }.prefix(12))
    }
    private var availableSections: [VideoDetailFullscreenShelfSection] {
        PlayerShelfTabAlignmentPolicy.orderedSections(
            hasWatching: !nextItems.isEmpty,
            hasChapters: chapterTimeline?.chapters.isEmpty == false,
            hasEpisodes: pages.count > 1 || seasonItems.count > 1 || pgcItems.count > 1)
    }
    private var currentChapter: VideoChapterTimeline.Chapter? {
        guard let chapterTimeline else { return nil }
        let id = currentChapterID ?? chapterTimeline.current(at: clock.currentTime)?.id
        return chapterTimeline.chapters.first { $0.id == id }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: PlayerShelfTabAlignmentPolicy.tabToContentSpacing) {
            if showsTabs {
                PlayerNativeShelfTabs(availableSections: availableSections, selection: selection,
                    chapterTitle: currentChapter?.title, showsCards: motion.isActive, onSelect: onSelect, onClose: onClose)
            }
            if showsCards, let selection, availableSections.contains(selection) {
                GeometryReader { geometry in
                    let width = max(0, geometry.size.width)
                    let logicalSign: CGFloat = layoutDirection == .rightToLeft ? -1 : 1
                    let insertion = CGFloat(motion.insertionDirection) * logicalSign * width
                    // Every card strip keeps its keyed identity, full viewport
                    // width and height. Only complete panels slide horizontally.
                    ZStack(alignment: .leading) {
                        ForEach(motion.cardSections.filter { availableSections.contains($0) }) { section in
                            let isSelected = section == selection
                            shelfCards(for: section)
                                .frame(width: width, height: height, alignment: .leading)
                                .offset(x: CGFloat(motion.offsetDirection(for: section)) * logicalSign * width)
                                .allowsHitTesting(isSelected && motion.shelfInteractive)
                                .accessibilityHidden(!isSelected || !motion.shelfInteractive)
                                .transition(isSelected && motion.phase == .switching
                                    ? .asymmetric(insertion: .offset(x: insertion), removal: .identity) : .identity)
                                .zIndex(isSelected ? 2 : (section == motion.transitionFromSection ? 1 : 0))
                        }
                    }
                    .frame(width: width, height: height, alignment: .leading)
                    // Clip horizontal travel at the actual player viewport;
                    // preserve the vertical press halo of the native card glass.
                    .clipShape(FullscreenShelfHorizontalClip())
                }.frame(height: height)
            }
        }
        // Independent individual card/capsule surfaces, never a common glass backing.
        // Same native legible clear glass and local contrast backing for chips and cards.
        // Force one dark appearance so white text stays legible on single-layer Liquid Glass
        // in both Light and Dark app modes and under Reduce Transparency / Increased Contrast.
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .accessibilityIdentifier("ui.player.fullscreenShelf")
        .onChange(of: availableSections) { _, available in
            if let selection, !available.contains(selection) { onClose() }
        }
        .onReceive(clock.$currentTime.map { time in chapterTimeline?.current(at: time)?.id }.removeDuplicates()) { id in
            if currentChapterID != id { currentChapterID = id }
        }
        .onChange(of: chapterTimeline?.cid) { _, _ in
            currentChapterID = chapterTimeline?.current(at: clock.currentTime)?.id
        }
    }

    private func shelfCards(for section: VideoDetailFullscreenShelfSection) -> some View {
        PlayerNativeShelfCards(selection: section, detail: detail, selectedCID: selectedCID,
            pages: pages, seasonItems: seasonItems, nextItems: nextItems, pgcItems: pgcItems,
            currentChapterID: currentChapter?.id, chapterCount: chapterTimeline?.chapters.count ?? 0,
            activePlayVariant: activePlayVariant, streamInfo: streamInfo,
            hasSubtitles: hasSubtitles, height: height, onComments: onComments,
            onRestartPlayback: onRestartPlayback, onOpenDetail: onOpenDetail,
            onPage: onPage, onSeasonEpisode: onSeasonEpisode, onRelated: onRelated) {
                if let chapterTimeline {
                        ForEach(chapterTimeline.chapters) { chapter in
                            chapterCard(chapter, isCurrent: currentChapter?.id == chapter.id)
                                .id(PlayerShelfChapterIdentity.id(for: chapter))
                        }
                    }
            } artwork: { raw, avatar in
                CachedRemoteImage(url: raw.flatMap { value in
                    let normalized = value.normalizedBiliURL()
                    return normalized.isEmpty ? nil : URL(string: normalized)
                }, targetPixelSize: avatar ? 160 : 480, animatesAppearance: false) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    if avatar { Image(systemName: "person.crop.circle.fill").resizable().scaledToFit().foregroundStyle(.white.opacity(0.85)) }
                    else { BiliMediaPlaceholder(style: .video) }
                }
            }
    }

    private func chapterCard(_ chapter: VideoChapterTimeline.Chapter, isCurrent: Bool) -> some View {
        PlayerNativeShelfChapterCard(chapter:chapter,isCurrent:isCurrent,height:height,
            showsThumbnail:true,action:{onChapter(chapter)}) {
            VideoChapterThumbnailView(chapter: chapter, previewContext: previewContext,
                loadVideoShotFrame: loadChapterFrame, fallbackCoverURL: detail.pic)
        }
    }

}

private struct VideoChapterSheetRequest: Identifiable {
    let identity: VideoChapterPresentationIdentity
    let timeline: VideoChapterTimeline
    let commit: (Double) -> Void
    var id: String { identity.id }
}
