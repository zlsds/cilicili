import Combine
import SwiftUI
import UIKit

struct InAppMiniPlayerOverlayView: View {
    @ObservedObject var coordinator: InAppMiniPlayerCoordinator
    let isTabBarVisible: Bool
    let onRestore: (VideoItem) -> Void

    var body: some View {
        if let session = coordinator.activeSession {
            InAppMiniPlayerActiveOverlayView(
                session: session,
                coordinator: coordinator,
                isTabBarVisible: isTabBarVisible,
                onRestore: onRestore
            )
        }
    }
}

private struct InAppMiniPlayerActiveOverlayView: View {
    let session: SystemMiniPlayerCoordinator.RetainedSession
    @ObservedObject var coordinator: InAppMiniPlayerCoordinator
    let isTabBarVisible: Bool
    let onRestore: (VideoItem) -> Void

    @StateObject private var keyboardObserver = InAppMiniPlayerKeyboardObserver()
    @State private var measuredSafeAreaInsets = EdgeInsets()

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
                .ignoresSafeArea(.keyboard)
                .allowsHitTesting(false)
                .background(
                    GeometryReader { safeProxy in
                        Color.clear
                            .onAppear {
                                measuredSafeAreaInsets = safeProxy.safeAreaInsets
                            }
                            .onChange(of: safeProxy.safeAreaInsets) { _, newInsets in
                                measuredSafeAreaInsets = newInsets
                            }
                    }
                )

            GeometryReader { fullProxy in
                ZStack(alignment: .topLeading) {
                    Color.clear
                        .allowsHitTesting(false)
                    InAppMiniPlayerCardView(
                        session: session,
                        player: session.playerViewModel,
                        coordinator: coordinator,
                        containerSize: fullProxy.size,
                        safeAreaInsets: resolvedSafeAreaInsets(from: measuredSafeAreaInsets),
                        isTabBarVisible: isTabBarVisible,
                        keyboardHeight: keyboardObserver.height,
                        onRestore: onRestore
                    )
                    .id(ObjectIdentifier(session.playerViewModel))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .ignoresSafeArea()
        }
    }

    private func resolvedSafeAreaInsets(from proxyInsets: EdgeInsets) -> EdgeInsets {
        let windowInsets = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })?
            .windows.first(where: \.isKeyWindow)?
            .safeAreaInsets
            ?? UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?
            .safeAreaInsets
        let windowEdgeInsets = windowInsets.map {
            EdgeInsets(top: $0.top, leading: $0.left, bottom: $0.bottom, trailing: $0.right)
        }
        return InAppMiniPlayerLayoutPolicy.mergedSafeAreaInsets(proxy: proxyInsets, window: windowEdgeInsets)
    }
}

private struct InAppMiniPlayerCardView: View {
    let session: SystemMiniPlayerCoordinator.RetainedSession
    let player: PlayerStateViewModel
    @ObservedObject var coordinator: InAppMiniPlayerCoordinator
    let containerSize: CGSize
    let safeAreaInsets: EdgeInsets
    let isTabBarVisible: Bool
    let keyboardHeight: CGFloat
    let onRestore: (VideoItem) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var currentCenter: CGPoint?
    @State private var dragStartCenter: CGPoint?
    @State private var isDragging = false
    @State private var isDismissing = false
    @State private var showsControls = true
    @State private var observedAspectRatio: CGFloat?
    @State private var dismissTask: Task<Void, Never>?

    private var isPad: Bool {
        UIDevice.current.userInterfaceIdiom == .pad || horizontalSizeClass == .regular
    }

    private var isCompactWidth: Bool {
        horizontalSizeClass == .compact
    }

    private var snapAnimation: Animation? {
        reduceMotion
            ? nil
            : .spring(
                response: InAppMiniPlayerLayoutPolicy.snapSpringResponse,
                dampingFraction: InAppMiniPlayerLayoutPolicy.snapSpringDampingFraction
            )
    }

    private var resolvedAspectRatio: CGFloat? {
        if let ratio = observedAspectRatio ?? player.videoAspectRatio, ratio.isFinite, ratio > 0 {
            return ratio
        }
        if let ratio = session.video.dimension?.aspectRatio, ratio.isFinite, ratio > 0 {
            return CGFloat(ratio)
        }
        return nil
    }

    private var cardSize: CGSize {
        InAppMiniPlayerLayoutPolicy.cardSize(
            containerSize: containerSize,
            videoAspectRatio: resolvedAspectRatio,
            isPad: isPad
        )
    }

    private var safeBounds: CGRect {
        InAppMiniPlayerLayoutPolicy.safeBounds(
            containerSize: containerSize,
            safeAreaInsets: safeAreaInsets,
            isTabBarVisible: isTabBarVisible,
            keyboardHeight: keyboardHeight,
            isPad: isPad,
            isCompactWidth: isCompactWidth
        )
    }

    private var anchorCenter: CGPoint {
        InAppMiniPlayerLayoutPolicy.centerPoint(
            for: coordinator.dockPosition,
            cardSize: cardSize,
            safeBounds: safeBounds
        )
    }

    private var cardShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
    }

    var body: some View {
        let size = cardSize
        let bounds = safeBounds
        let resolvedCenter = currentCenter ?? anchorCenter

        ZStack {
            InAppMiniPlayerSurfaceContainer(player: player, coordinator: coordinator)
                .frame(width: size.width, height: size.height)
                .allowsHitTesting(false)

            // Keep tap recognition strictly below interactive control buttons so
            // button taps fire immediately without fighting single/double tap.
            Color.clear
                .contentShape(cardShape)
                .gesture(
                    TapGesture(count: 2)
                        .onEnded {
                            triggerRestore()
                        }
                        .exclusively(
                            before: TapGesture(count: 1)
                                .onEnded {
                                    toggleControlsVisibility()
                                }
                        )
                )

            InAppMiniPlayerControlsLayer(
                player: player,
                coordinator: coordinator,
                showsControls: $showsControls,
                isDragging: isDragging,
                reduceMotion: reduceMotion,
                onRestore: triggerRestore
            )

            VStack {
                Spacer(minLength: 0)
                InAppMiniPlayerProgressBar(clock: player.playbackClock)
            }
            .allowsHitTesting(false)
        }
        .frame(width: size.width, height: size.height)
        .clipShape(cardShape)
        .background {
            cardShape
                .fill(Color.black)
                .shadow(color: Color.black.opacity(0.34), radius: 14, x: 0, y: 6)
        }
        .overlay {
            cardShape
                .strokeBorder(Color.white.opacity(0.20), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .opacity(isDismissing ? 0 : 1)
        .scaleEffect(isDragging ? 1.03 : 1.0)
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.85), value: isDragging)
        .contentShape(cardShape)
        .gesture(dragGesture(cardSize: size, anchor: resolvedCenter, bounds: bounds))
        .offset(x: resolvedCenter.x - size.width / 2, y: resolvedCenter.y - size.height / 2)
        .onReceive(player.videoPresentationSizePublisher.removeDuplicates()) { size in
            observedAspectRatio = (size.width > 0 && size.height > 0) ? size.width / size.height : nil
        }
        .onAppear {
            observedAspectRatio = player.videoAspectRatio
            if containerSize.width > 0 && containerSize.height > 0 {
                setCurrentCenterWithoutAnimation(anchorCenter)
            }
            showsControls = true
        }
        .onDisappear {
            dismissTask?.cancel()
            dismissTask = nil
        }
        .onChange(of: anchorCenter) { _, newCenter in
            guard !isDragging, !isDismissing, containerSize.width > 0, containerSize.height > 0 else { return }
            guard currentCenter != nil else {
                setCurrentCenterWithoutAnimation(newCenter)
                return
            }
            guard currentCenter != newCenter else { return }
            withAnimation(snapAnimation) {
                currentCenter = newCenter
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("应用内小窗：\(session.video.title)")
    }



    private func setCurrentCenterWithoutAnimation(_ point: CGPoint) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            currentCenter = point
        }
    }

    private func dragGesture(cardSize: CGSize, anchor: CGPoint, bounds: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .onChanged { value in
                guard !isDismissing else { return }
                let start: CGPoint
                if let existing = dragStartCenter {
                    start = existing
                } else {
                    start = currentCenter ?? anchor
                    dragStartCenter = start
                    isDragging = true
                }
                let rawX = start.x + value.translation.width
                let clampedY = InAppMiniPlayerLayoutPolicy.clampedDragCenterY(
                    rawCenterY: start.y + value.translation.height,
                    cardHeight: cardSize.height,
                    safeBounds: bounds
                )
                setCurrentCenterWithoutAnimation(CGPoint(x: rawX, y: clampedY))
            }
            .onEnded { value in
                guard !isDismissing else { return }
                let start = dragStartCenter ?? currentCenter ?? anchor
                dragStartCenter = nil
                isDragging = false

                let rawX = start.x + value.translation.width
                let clampedY = InAppMiniPlayerLayoutPolicy.clampedDragCenterY(
                    rawCenterY: start.y + value.translation.height,
                    cardHeight: cardSize.height,
                    safeBounds: bounds
                )
                let releasedCenter = CGPoint(x: rawX, y: clampedY)

                let shouldDismiss = InAppMiniPlayerLayoutPolicy.shouldSwipeDismiss(
                    releasedCenterX: releasedCenter.x,
                    velocityX: value.velocity.width,
                    containerWidth: containerSize.width,
                    cardWidth: cardSize.width
                )

                if shouldDismiss {
                    Haptics.light()
                    let exitX = releasedCenter.x < containerSize.width / 2
                        ? -cardSize.width
                        : containerSize.width + cardSize.width
                    let exitPoint = CGPoint(x: exitX, y: releasedCenter.y)
                    if reduceMotion {
                        isDismissing = true
                        setCurrentCenterWithoutAnimation(exitPoint)
                        coordinator.close(flushHistory: true)
                    } else {
                        withAnimation(.easeIn(duration: 0.20)) {
                            isDismissing = true
                            currentCenter = exitPoint
                        }
                        let dismissingPlayer = session.playerViewModel
                        dismissTask?.cancel()
                        dismissTask = Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 210_000_000)
                            guard !Task.isCancelled,
                                coordinator.activeSession?.playerViewModel === dismissingPlayer
                            else { return }
                            coordinator.close(flushHistory: true)
                        }
                    }
                    return
                }

                let projected = InAppMiniPlayerLayoutPolicy.projectedPoint(
                    from: releasedCenter,
                    velocity: value.velocity
                )
                let targetDockPosition = InAppMiniPlayerLayoutPolicy.dockPosition(
                    forProjectedPoint: projected,
                    velocity: value.velocity,
                    cardSize: cardSize,
                    safeBounds: bounds
                )
                let targetCenter = InAppMiniPlayerLayoutPolicy.centerPoint(
                    for: targetDockPosition,
                    cardSize: cardSize,
                    safeBounds: bounds
                )

                withAnimation(snapAnimation) {
                    currentCenter = targetCenter
                }
                coordinator.dockPosition = targetDockPosition
            }
    }

    private func toggleControlsVisibility() {
        if !player.isPlaying || player.playbackPhase == .ended {
            showsControls = true
            return
        }
        showsControls.toggle()
    }

    private func triggerRestore() {
        Haptics.light()
        coordinator.beginRestoreToDetail()
        onRestore(session.video)
    }
}

private struct InAppMiniPlayerControlsLayer: View {
    var player: PlayerStateViewModel
    let coordinator: InAppMiniPlayerCoordinator
    @Binding var showsControls: Bool
    let isDragging: Bool
    let reduceMotion: Bool
    let onRestore: () -> Void

    @State private var autoHideTask: Task<Void, Never>?

    private var isPlaybackEnded: Bool {
        player.playbackPhase == .ended
    }

    private var areControlsDisplayed: Bool {
        showsControls || !player.isPlaying || isPlaybackEnded
    }

    var body: some View {
        Group {
            if areControlsDisplayed {
                ZStack {
                    Color.black.opacity(0.32)
                        .allowsHitTesting(false)

                    VStack {
                        HStack {
                            controlCircleButton(
                                systemImage: "xmark",
                                size: 26,
                                hitSize: 34,
                                iconSize: 10.5,
                                label: "关闭小窗"
                            ) {
                                Haptics.light()
                                autoHideTask?.cancel()
                                autoHideTask = nil
                                coordinator.close(flushHistory: true)
                            }

                            Spacer(minLength: 4)

                            controlCircleButton(
                                systemImage: "arrow.up.left.and.arrow.down.right",
                                size: 26,
                                hitSize: 34,
                                iconSize: 10.5,
                                label: "展开视频详情"
                            ) {
                                autoHideTask?.cancel()
                                autoHideTask = nil
                                onRestore()
                            }
                        }

                        Spacer(minLength: 0)

                        HStack {
                            Spacer(minLength: 0)

                            controlCircleButton(
                                systemImage: player.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                                size: 26,
                                hitSize: 34,
                                iconSize: 10.5,
                                label: player.isMuted ? "取消静音" : "静音"
                            ) {
                                Haptics.light()
                                coordinator.toggleMute()
                                scheduleAutoHideIfPlaying()
                            }
                        }
                        .padding(.bottom, 2)
                    }
                    .padding(2)

                    Button {
                        Haptics.light()
                        if isPlaybackEnded {
                            coordinator.replayFromStart()
                        } else {
                            coordinator.togglePlayPause()
                        }
                        scheduleAutoHideIfPlaying()
                    } label: {
                        Image(systemName: centerIconName)
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                            .background(Color.black.opacity(0.45), in: Circle())
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(centerAccessibilityLabel)
                }
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: areControlsDisplayed)
        .onAppear {
            scheduleAutoHideIfPlaying()
        }
        .onDisappear {
            autoHideTask?.cancel()
            autoHideTask = nil
        }
        .onChange(of: showsControls) { _, visible in
            if visible && !isDragging {
                scheduleAutoHideIfPlaying()
            } else if !visible {
                autoHideTask?.cancel()
                autoHideTask = nil
            }
        }
        .onChange(of: isDragging) { _, dragging in
            if dragging {
                autoHideTask?.cancel()
                autoHideTask = nil
            } else if showsControls {
                scheduleAutoHideIfPlaying()
            }
        }
        .onChange(of: player.isPlaying) { _, isPlaying in
            if isPlaying {
                if !isDragging && showsControls {
                    scheduleAutoHideIfPlaying()
                }
            } else {
                autoHideTask?.cancel()
                autoHideTask = nil
                showsControls = true
            }
        }
        .onChange(of: player.playbackPhase) { _, phase in
            if phase == .ended {
                autoHideTask?.cancel()
                autoHideTask = nil
                showsControls = true
            }
        }
    }

    private var centerIconName: String {
        if isPlaybackEnded { return "arrow.counterclockwise" }
        return player.isPlaying ? "pause.fill" : "play.fill"
    }

    private var centerAccessibilityLabel: String {
        if isPlaybackEnded { return "重新播放" }
        return player.isPlaying ? "暂停" : "播放"
    }

    private func controlCircleButton(
        systemImage: String,
        size: CGFloat,
        hitSize: CGFloat,
        iconSize: CGFloat,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: iconSize, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(Color.black.opacity(0.48), in: Circle())
                .frame(width: hitSize, height: hitSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func scheduleAutoHideIfPlaying() {
        autoHideTask?.cancel()
        guard player.isPlaying && !isPlaybackEnded && !isDragging else { return }
        autoHideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            if player.isPlaying && !isPlaybackEnded && !isDragging {
                showsControls = false
            }
        }
    }
}

private struct InAppMiniPlayerProgressBar: View {
    @ObservedObject var clock: PlayerPlaybackClock
    @Environment(\.appThemeTintColor) private var tintColor

    var body: some View {
        let clamped = min(max(clock.displayProgress, 0), 1)
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(Color.white.opacity(0.24))
                Rectangle()
                    .fill(tintColor)
                    .frame(width: proxy.size.width * clamped)
            }
        }
        .frame(height: 2.5)
    }
}

private struct InAppMiniPlayerSurfaceContainer: UIViewRepresentable {
    let player: PlayerStateViewModel
    let coordinator: InAppMiniPlayerCoordinator

    func makeCoordinator() -> SurfaceCoordinator {
        SurfaceCoordinator(miniPlayerCoordinator: coordinator)
    }

    func makeUIView(context: Context) -> VideoSurfaceContainerView {
        let surface = VideoSurfaceContainerView()
        surface.backgroundColor = .black
        surface.disablesImplicitLayoutAnimations = true
        surface.isUserInteractionEnabled = false
        surface.configureSurfaceHandoff(
            usesLiveSurfaceDuringLayoutTransition: true,
            isLayoutTransitioning: true
        )
        surface.setShowsSystemPlaybackControls(false)
        surface.setNativePlaybackControllerEnabled(false)
        bind(player: player, to: surface, coordinator: context.coordinator)
        return surface
    }

    func updateUIView(_ uiView: VideoSurfaceContainerView, context: Context) {
        context.coordinator.miniPlayerCoordinator = coordinator
        if context.coordinator.boundPlayer !== player || !uiView.isBound(to: player) {
            bind(player: player, to: uiView, coordinator: context.coordinator)
        }
    }

    static func dismantleUIView(_ uiView: VideoSurfaceContainerView, coordinator: SurfaceCoordinator) {
        guard let player = coordinator.boundPlayer,
            let miniCoordinator = coordinator.miniPlayerCoordinator
        else { return }
        if miniCoordinator.activeSession?.playerViewModel !== player, !miniCoordinator.isRestoring(player: player) {
            player.detachSurface(uiView, preservesReadinessDuringSurfaceHandoff: true)
            uiView.detachPlayerSurface(preservingReadinessDuringSurfaceHandoff: true)
        }
        coordinator.boundPlayer = nil
    }

    private func bind(
        player: PlayerStateViewModel,
        to surface: VideoSurfaceContainerView,
        coordinator: SurfaceCoordinator
    ) {
        coordinator.boundPlayer = player
        surface.configureBoundsRefresh(for: player, synchronously: true)
        surface.setShowsSystemPlaybackControls(false)
        surface.setNativePlaybackControllerEnabled(false)
        surface.setPlayerViewModel(player, prefersNativePlaybackControls: false)
        player.attachSurface(
            surface,
            prefersNativePlaybackControls: false,
            preservesReadinessDuringSurfaceHandoff: true
        )
        surface.setNeedsLayout()
        surface.invalidateVideoLayout()
    }

    @MainActor final class SurfaceCoordinator {
        weak var boundPlayer: PlayerStateViewModel?
        weak var miniPlayerCoordinator: InAppMiniPlayerCoordinator?

        init(miniPlayerCoordinator: InAppMiniPlayerCoordinator) {
            self.miniPlayerCoordinator = miniPlayerCoordinator
        }
    }
}

@MainActor private final class InAppMiniPlayerKeyboardObserver: ObservableObject {
    @Published private(set) var height: CGFloat = 0
    private var cancellables = Set<AnyCancellable>()

    init() {
        NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] notification in
                self?.updateHeight(from: notification)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.height = 0
            }
            .store(in: &cancellables)
    }

    private func updateHeight(from notification: Notification) {
        guard let userInfo = notification.userInfo,
            let endFrame = userInfo[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
        else { return }
        let windowHeight = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?.bounds.height
            ?? UIScreen.main.bounds.height
        let overlap = max(0, windowHeight - endFrame.minY)
        if abs(height - overlap) > 0.5 {
            height = overlap
        }
    }
}
