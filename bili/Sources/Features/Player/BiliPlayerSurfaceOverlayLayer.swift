import Foundation
import SwiftUI
import UIKit

struct BiliPlayerSurfaceChromeState {
    let presentation: BiliPlayerPresentation
    let surfaceOverlay: AnyView?
    var rotationSnapshot: PlaybackTransitionSnapshot? = nil
    let seekSnapshot, appBackgroundRecoverySnapshot: PlaybackTransitionSnapshot?
    var rotationFallbackCoverURL: URL? = nil
    var rotationSnapshotOpacity: Double = 0
    let seekSnapshotOpacity, appBackgroundRecoverySnapshotOpacity: Double
    var constrainsRotationSnapshotToVideoAspect: Bool = false
    let showsPlayerLoadingChrome, isBuffering, isPlaying: Bool
    let hasPresentedPlayback, showsInlineLoadingProgress, isUserSeeking, showsActivePlaybackControls: Bool
    let playbackControlsOpacity: Double
    let playbackControlsAllowsHitTesting: Bool
    let topLeadingControlsAccessory, topCenterControlsAccessory, topTrailingControlsAccessory: AnyView?
    let isFullscreenActive: Bool
    let controlsBottomLift, controlsHorizontalInset: CGFloat
    let contentInsets: EdgeInsets
    let errorMessage: String?
    var recentSponsorBlockSkipNotice: SponsorBlockSkipNotice? = nil
    var onUndoSponsorBlockSkip: (() -> Void)? = nil
    var seekUndoController: PlayerSeekUndoController? = nil
    var seekUndoScope: PlayerSeekUndoScope? = nil
    var onRetryPlayback: (() -> Void)? = nil
    var activeLevelIndicator: PlayerLevelIndicatorState? = nil
    var showsFirstFrameTimingHUD: Bool = false
    var firstFrameBadgeText: String? = nil
    var firstFrameBadgeDotColor: Color? = nil
    var firstFrameCopyDetailsText: String? = nil
    var onTapFirstFrameBadge: (() -> Void)? = nil
    fileprivate var showsSeekSnapshot: Bool { seekSnapshot != nil && (isUserSeeking || seekSnapshotOpacity > 0) }
    fileprivate var seekSnapshotDisplayOpacity: Double { isUserSeeking ? 1 : seekSnapshotOpacity }
    fileprivate var showsRotationSnapshot: Bool { rotationSnapshotOpacity > 0 && rotationSnapshot != nil }
    fileprivate var showsAppBackgroundRecoverySnapshot: Bool {
        appBackgroundRecoverySnapshotOpacity > 0 && appBackgroundRecoverySnapshot != nil
    }
}

nonisolated struct PlayerControlsOverlayPresentation: Equatable {
    let isProgressOnlyScrubbing, showsAuxiliaryChrome: Bool
    let auxiliaryChromeOpacity: Double
    let auxiliaryChromeAllowsHitTesting, showsPlaybackControlsContainer, showsControlButtonRow: Bool
    let playbackControlsContainerOpacity: Double
    let playbackControlsContainerAllowsHitTesting: Bool
    static func resolve(
        showsActivePlaybackControls: Bool, playbackControlsOpacity: Double, playbackControlsAllowsHitTesting: Bool,
        activeScrubSource: PlayerScrubInteractionSource?, allowsProgressOnlyOverlay: Bool) -> Self {
        let isProgressOnlyScrubbing = allowsProgressOnlyOverlay
            && activeScrubSource != nil
            && activeScrubSource != .pinnedProgress
        let showsAuxiliaryChrome = showsActivePlaybackControls && !isProgressOnlyScrubbing
        return Self(isProgressOnlyScrubbing: isProgressOnlyScrubbing, showsAuxiliaryChrome: showsAuxiliaryChrome,
            auxiliaryChromeOpacity: isProgressOnlyScrubbing ? 0 : playbackControlsOpacity,
            auxiliaryChromeAllowsHitTesting: !isProgressOnlyScrubbing && playbackControlsAllowsHitTesting,
            showsPlaybackControlsContainer: showsActivePlaybackControls || isProgressOnlyScrubbing,
            showsControlButtonRow: showsAuxiliaryChrome,
            playbackControlsContainerOpacity: isProgressOnlyScrubbing ? 1 : playbackControlsOpacity,
            playbackControlsContainerAllowsHitTesting: activeScrubSource.map { $0 == .nativeProgress }
                ?? playbackControlsAllowsHitTesting)
    }
}

enum PlayerFullscreenBottomEdgeGeometry {
    static let defaultMinimumTrackWidth: CGFloat = 120

    static func straightEdgeHorizontalInset(
        bottomLeftRadius: CGFloat,
        bottomRightRadius: CGFloat,
        containerWidth: CGFloat,
        minimumTrackWidth: CGFloat = defaultMinimumTrackWidth
    ) -> CGFloat {
        let rawInset = max(bottomLeftRadius, bottomRightRadius)
        guard rawInset.isFinite, rawInset > 0 else { return 0 }
        guard containerWidth.isFinite, containerWidth > 0 else { return rawInset }
        let maxAllowedInset = max(0, (containerWidth - minimumTrackWidth) / 2)
        return min(rawInset, maxAllowedInset)
    }
}

private struct PlayerFullscreenBottomCornerInsetReader: UIViewRepresentable {
    let isEnabled: Bool
    let onInsetChange: (CGFloat) -> Void

    func makeUIView(context: Context) -> ConcentricCornerProbeView {
        let view = ConcentricCornerProbeView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.onInsetChange = onInsetChange
        view.isProbeEnabled = isEnabled
        return view
    }

    func updateUIView(_ uiView: ConcentricCornerProbeView, context: Context) {
        uiView.onInsetChange = onInsetChange
        guard uiView.isProbeEnabled != isEnabled else { return }
        uiView.isProbeEnabled = isEnabled
        uiView.reportEffectiveInsetIfNeeded()
    }

    final class ConcentricCornerProbeView: UIView {
        var onInsetChange: ((CGFloat) -> Void)?
        var isProbeEnabled = false
        private var lastReportedInset: CGFloat = -1

        override init(frame: CGRect) {
            super.init(frame: frame)
            cornerConfiguration = .corners(radius: .containerConcentric())
        }

        required init?(coder: NSCoder) { fatalError() }

        override func layoutSubviews() {
            super.layoutSubviews()
            reportEffectiveInsetIfNeeded()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            reportEffectiveInsetIfNeeded()
        }

        func reportEffectiveInsetIfNeeded() {
            let inset: CGFloat
            if isProbeEnabled {
                let bl = effectiveRadius(corner: .bottomLeft)
                let br = effectiveRadius(corner: .bottomRight)
                inset = PlayerFullscreenBottomEdgeGeometry.straightEdgeHorizontalInset(
                    bottomLeftRadius: bl, bottomRightRadius: br, containerWidth: bounds.width)
            } else {
                inset = 0
            }
            guard abs(inset - lastReportedInset) > 0.25 else { return }
            lastReportedInset = inset
            let callback = onInsetChange
            DispatchQueue.main.async { callback?(inset) }
        }
    }
}

/// One owner for both tracks of the fullscreen shelf animation. Opening and
/// closing move the shelf and the control row in the same transaction.
nonisolated struct FullscreenShelfMotionState: Equatable {
    enum Phase: Equatable {
        case controls, opening, shelf, switching, closing
        var duration: Double? {
            switch self {
            case .opening, .closing: 0.24
            case .switching: 0.22
            case .controls, .shelf: nil
            }
        }
    }
    private(set) var phase: Phase = .controls
    private(set) var requestedSection: VideoDetailFullscreenShelfSection?
    private(set) var displayedSection: VideoDetailFullscreenShelfSection?
    // Keep existing keyed panels mounted until the same horizontal motion
    // finishes. This also allows rapid reverse/retarget without a blank panel.
    private(set) var outgoingSections: Set<VideoDetailFullscreenShelfSection> = []
    private(set) var transitionFromSection: VideoDetailFullscreenShelfSection?
    var controlsVisible: Bool { phase == .controls || phase == .closing }
    var controlsInteractive: Bool { phase == .controls }
    var controlsLifted: Bool { !controlsVisible }
    var tabsInteractive: Bool { phase == .controls || phase == .shelf || phase == .switching }
    var shelfVisible: Bool { phase == .opening || phase == .shelf || phase == .switching }
    var shelfInteractive: Bool { phase == .shelf }
    var isActive: Bool { phase != .controls }
    var cardSections: [VideoDetailFullscreenShelfSection] {
        VideoDetailFullscreenShelfSection.allCases.filter { $0 == displayedSection || outgoingSections.contains($0) }
    }
    var insertionDirection: Int { Self.direction(from: transitionFromSection, to: displayedSection) }
    func offsetDirection(for section: VideoDetailFullscreenShelfSection) -> Int {
        Self.direction(from: displayedSection, to: section)
    }
    private static func direction(from: VideoDetailFullscreenShelfSection?, to: VideoDetailFullscreenShelfSection?) -> Int {
        guard let from, let to, let lhs = VideoDetailFullscreenShelfSection.allCases.firstIndex(of: from),
              let rhs = VideoDetailFullscreenShelfSection.allCases.firstIndex(of: to) else { return 0 }
        return rhs == lhs ? 0 : (rhs > lhs ? 1 : -1)
    }

    mutating func request(_ section: VideoDetailFullscreenShelfSection?, immediately: Bool = false) {
        requestedSection = section
        if immediately {
            phase = section == nil ? .controls : .shelf
            displayedSection = section
            outgoingSections.removeAll(); transitionFromSection = nil
            return
        }
        if let section {
            switch phase {
            case .controls, .closing:
                displayedSection = section
                outgoingSections.removeAll(); transitionFromSection = nil
                phase = .opening
            case .opening:
                displayedSection = section
            case .shelf, .switching:
                guard displayedSection != section else { return }
                if let previous = displayedSection {
                    outgoingSections.insert(previous)
                    transitionFromSection = previous
                }
                outgoingSections.remove(section)
                displayedSection = section
                phase = .switching
            }
        } else {
            switch phase {
            case .opening, .shelf, .switching: phase = .closing
            case .controls, .closing: break
            }
        }
    }

    mutating func complete(_ expected: Phase) {
        guard phase == expected else { return }
        switch phase {
        case .opening, .switching:
            outgoingSections.removeAll(); transitionFromSection = nil
            phase = .shelf
        case .closing:
            displayedSection = nil
            outgoingSections.removeAll(); transitionFromSection = nil
            phase = .controls
        case .controls, .shelf: break
        }
    }
}

struct BiliPlayerControlsOverlayLayer: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.playerNativeControlMetrics) private var controlMetrics
    @State private var fullscreenBottomStraightEdgeInset: CGFloat = 0
    @AppStorage(LibraryStore.playerControlEdgeScrimEnabledKey) private var isEdgeScrimEnabled = true
    @ObservedObject private var scrubState: PlayerScrubChromeState
    let state: BiliPlayerSurfaceChromeState
    let playbackControls: AnyView
    let fullscreenSupplementalShelf: AnyView?
    let fullscreenShelfMotion: FullscreenShelfMotionState
    let fullscreenShelfLift: CGFloat
    let idleBottomProgressBar: AnyView?
    let showsIdleBottomProgressBar: Bool
    let usesFullscreenSafeArea, usesEdgeToEdgeBottomProgress, allowsProgressOnlyOverlay: Bool
    let fullscreenSafeAreaOverride: EdgeInsets?
    let visibilityModel: PlayerPlaybackControlsVisibilityModel?
    let keepsChromeMounted: Bool
    private static let idleScrubState = PlayerScrubChromeState()
    init(state: BiliPlayerSurfaceChromeState, playbackControls: AnyView, usesFullscreenSafeArea: Bool = false,
        usesEdgeToEdgeBottomProgress: Bool = false, scrubState: PlayerScrubChromeState? = nil,
        allowsProgressOnlyOverlay: Bool = true, fullscreenSafeAreaOverride: EdgeInsets? = nil,
        idleBottomProgressBar: AnyView? = nil, showsIdleBottomProgressBar: Bool = false,
        fullscreenSupplementalShelf: AnyView? = nil, fullscreenShelfMotion: FullscreenShelfMotionState = .init(),
        fullscreenShelfLift: CGFloat = 0, visibilityModel: PlayerPlaybackControlsVisibilityModel? = nil,
        keepsChromeMounted: Bool? = nil) {
        self.state = state
        self.playbackControls = playbackControls
        self.fullscreenSupplementalShelf = fullscreenSupplementalShelf
        self.fullscreenShelfMotion = fullscreenShelfMotion
        self.fullscreenShelfLift = fullscreenShelfLift
        self.idleBottomProgressBar = idleBottomProgressBar
        self.showsIdleBottomProgressBar = showsIdleBottomProgressBar
        self.usesFullscreenSafeArea = usesFullscreenSafeArea
        self.usesEdgeToEdgeBottomProgress = usesEdgeToEdgeBottomProgress
        self._scrubState = ObservedObject(wrappedValue: scrubState ?? Self.idleScrubState)
        self.allowsProgressOnlyOverlay = allowsProgressOnlyOverlay
        self.fullscreenSafeAreaOverride = fullscreenSafeAreaOverride
        self.visibilityModel = visibilityModel
        self.keepsChromeMounted = keepsChromeMounted ?? allowsProgressOnlyOverlay
    }
    var body: some View {
        if let visibilityModel {
            PlayerControlsVisibilityObserverLayer(
                visibility: visibilityModel,
                render: { isVisible, opacity, allowsHitTesting in
                    overlayBody(
                        showsActivePlaybackControls: allowsProgressOnlyOverlay && isVisible,
                        playbackControlsOpacity: opacity,
                        playbackControlsAllowsHitTesting: allowsHitTesting)
                })
        } else {
            overlayBody(
                showsActivePlaybackControls: state.showsActivePlaybackControls,
                playbackControlsOpacity: state.playbackControlsOpacity,
                playbackControlsAllowsHitTesting: state.playbackControlsAllowsHitTesting)
        }
    }
    @ViewBuilder private func overlayBody(
        showsActivePlaybackControls: Bool,
        playbackControlsOpacity: Double,
        playbackControlsAllowsHitTesting: Bool
    ) -> some View {
        let safeInsets = fullscreenSafeAreaOverride ?? currentFullscreenSafeAreaInsets(
            isFullscreenActive: state.isFullscreenActive || usesFullscreenSafeArea)
        let topInset = max(safeInsets.top, state.contentInsets.top)
        let leadingInset = max(safeInsets.leading, state.contentInsets.leading)
        let bottomInset = max(safeInsets.bottom, state.contentInsets.bottom)
        let window = UIApplication.shared.playbackDetailForegroundKeyWindow
        let isLandscapeFullscreen = usesFullscreenChromeSpacing
            && PlayerLandscapeBottomGesturePolicy.isLandscape(window)
        let protectsLandscapeProgress = PlayerLandscapeBottomGesturePolicy.reservation(
            bottomInset: max(safeInsets.bottom, window?.safeAreaInsets.bottom ?? 0),
            isLandscapeFullscreen: isLandscapeFullscreen) > 0
        let trailingInset = max(safeInsets.trailing, state.contentInsets.trailing)
        let baseHPad = controlMetrics.horizontalEdgeInset + state.controlsHorizontalInset
        let leadingPad = baseHPad + leadingInset
        let trailingPad = baseHPad + trailingInset
        let presentation = PlayerControlsOverlayPresentation.resolve(
            showsActivePlaybackControls: showsActivePlaybackControls,
            playbackControlsOpacity: playbackControlsOpacity,
            playbackControlsAllowsHitTesting: playbackControlsAllowsHitTesting,
            activeScrubSource: scrubState.activeSource, allowsProgressOnlyOverlay: allowsProgressOnlyOverlay)
        let hasTopChrome = state.topLeadingControlsAccessory != nil || state.topCenterControlsAccessory != nil
            || state.topTrailingControlsAccessory != nil
        let topPad: CGFloat = usesFullscreenChromeSpacing ? 14 : 10
        let shelfTransition: AnyTransition = reduceMotion ? .identity : .move(edge: .bottom).combined(with: .opacity)
        let shelfControlsOffset: CGFloat = fullscreenShelfMotion.controlsLifted ? -fullscreenShelfLift : 0
        let showsIdleBar = !fullscreenShelfMotion.isActive && showsIdleBottomProgressBar
            && !presentation.showsPlaybackControlsContainer
        let mountAuxiliaryChrome = keepsChromeMounted || presentation.showsAuxiliaryChrome
        let mountPlaybackControls = keepsChromeMounted || presentation.showsPlaybackControlsContainer
        ZStack(alignment: .bottom) {
            // Keep heavy top/bottom UIKit & Liquid Glass chrome mounted across show/hide taps
            // to avoid rebuilding UIButtons, UIMenus, and CABackdropLayers on the animation frame.
            Group {
                if mountAuxiliaryChrome && (isEdgeScrimEnabled || fullscreenShelfMotion.controlsLifted) {
                    PlayerControlEdgeScrimLayer(
                        contentInsets: state.contentInsets,
                        showsTopScrim: hasTopChrome && isEdgeScrimEnabled,
                        showsNormalBottomScrim: isEdgeScrimEnabled,
                        isShelfExpanded: fullscreenShelfMotion.controlsLifted)
                        .zIndex(1)
                }
                if mountAuxiliaryChrome, let topLeading = state.topLeadingControlsAccessory {
                    topLeading.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(.top, topPad + topInset).padding(.leading, leadingPad)
                        .zIndex(8)
                }
                if mountAuxiliaryChrome, let topCenter = state.topCenterControlsAccessory {
                    topCenter.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .padding(.top, topPad + topInset).padding(.leading, leadingPad)
                        .padding(.trailing, trailingPad)
                        .zIndex(8)
                }
                if mountAuxiliaryChrome, let topTrailing = state.topTrailingControlsAccessory {
                    topTrailing.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .padding(.top, topPad + topInset).padding(.trailing, trailingPad)
                        .zIndex(8)
                }
            }.opacity(presentation.auxiliaryChromeOpacity)
                .allowsHitTesting(presentation.auxiliaryChromeAllowsHitTesting)
                .accessibilityHidden(!presentation.auxiliaryChromeAllowsHitTesting)
            if mountPlaybackControls {
                Group {
                    if usesEdgeToEdgeBottomProgress {
                        let clearance: CGFloat = bottomInset > 0 ? 2 : (usesFullscreenChromeSpacing ? 10 : 6)
                        playbackControls.environment(\.playerBottomEdgeButtonRowInsets,
                            EdgeInsets(top: 0, leading: leadingPad, bottom: clearance, trailing: trailingPad)
                        ).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                            .padding(.bottom, state.controlsBottomLift + bottomInset)
                    } else {
                        let bottomPad: CGFloat = bottomInset > 0 ? 4 : (usesFullscreenChromeSpacing ? 10 : 8)
                        playbackControls.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                            .padding(.leading, leadingPad).padding(.trailing, trailingPad)
                            .padding(.bottom, bottomPad + state.controlsBottomLift + bottomInset)
                    }
                }.environment(\.playerProtectsLandscapeBottomProgress, protectsLandscapeProgress)
                    .environment(\.playerScrubProgressOnlyActive, presentation.isProgressOnlyScrubbing)
                    .environment(\.playerShowsControlButtonRow, presentation.showsControlButtonRow)
                    .environment(\.playerShelfHidesOtherTransportActions, fullscreenShelfMotion.controlsLifted)
                    .environment(\.playerShelfDisablesProgress, !fullscreenShelfMotion.controlsInteractive)
                    .environment(\.playerShelfFadesProgress,
                        fullscreenShelfLift > 0 ? fullscreenShelfMotion.controlsLifted : nil)
                    .environment(\.playerReportsProgressBounds, presentation.showsPlaybackControlsContainer)
                    .opacity(presentation.playbackControlsContainerOpacity)
                    .offset(y: shelfControlsOffset)
                    .allowsHitTesting(presentation.playbackControlsContainerAllowsHitTesting
                        && fullscreenShelfMotion.tabsInteractive)
                    .accessibilityHidden(!presentation.playbackControlsContainerAllowsHitTesting
                        || !fullscreenShelfMotion.tabsInteractive)
                    .zIndex(7)
            }
            if presentation.showsAuxiliaryChrome, fullscreenShelfMotion.shelfVisible, let fullscreenSupplementalShelf {
                fullscreenSupplementalShelf
                    .frame(maxWidth: controlMetrics.maxChromeWidth ?? .infinity, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(.leading, leadingPad).padding(.trailing, trailingPad)
                    .padding(.bottom, bottomInset + 10)
                    // The panel's own height, including its safe bottom inset,
                    // moves from the bottom; not the entire player viewport.
                    .transition(shelfTransition)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .opacity(presentation.auxiliaryChromeOpacity)
                    .allowsHitTesting(presentation.auxiliaryChromeAllowsHitTesting
                        && fullscreenShelfMotion.shelfInteractive)
                    .accessibilityHidden(!presentation.auxiliaryChromeAllowsHitTesting
                        || !fullscreenShelfMotion.shelfInteractive)
                    .zIndex(7)
            }
            ZStack(alignment: .bottom) {
                if let idleBottomProgressBar, (keepsChromeMounted && showsIdleBottomProgressBar) || showsIdleBar {
                    idleBottomProgressBar
                        .frame(maxWidth: .infinity, alignment: .bottom)
                        .padding(.horizontal, usesFullscreenChromeSpacing ? fullscreenBottomStraightEdgeInset : 0)
                        // Keep the hairline flush with the video edge. Protect touch intent,
                        // rather than moving a visual progress indicator into the picture.
                        .padding(.bottom, 0)
                        .environment(\.playerProtectsLandscapeBottomProgress, isLandscapeFullscreen)
                        .opacity(showsIdleBar ? 1 : 0)
                        .allowsHitTesting(showsIdleBar)
                        .accessibilityHidden(!showsIdleBar)
                }
            }
            .background {
                PlayerFullscreenBottomCornerInsetReader(isEnabled: usesFullscreenChromeSpacing) { inset in
                    if abs(fullscreenBottomStraightEdgeInset - inset) > 0.25 {
                        fullscreenBottomStraightEdgeInset = inset
                    }
                }
                .allowsHitTesting(false)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: showsIdleBar)
            .zIndex(7.5)
        }.frame(maxWidth: .infinity, maxHeight: .infinity).transaction { transaction in
            if reduceMotion { transaction.animation = nil }
        }
    }
    private var usesFullscreenChromeSpacing: Bool {
        state.presentation == .fullScreen || state.isFullscreenActive || usesFullscreenSafeArea
    }
    private func currentFullscreenSafeAreaInsets(isFullscreenActive: Bool) -> EdgeInsets {
        guard isFullscreenActive, let insets = UIApplication.shared.playbackDetailForegroundKeyWindow?.safeAreaInsets
        else { return EdgeInsets() }
        return EdgeInsets(top: max(insets.top, 0), leading: max(insets.left, 0), bottom: max(insets.bottom, 0),
            trailing: max(insets.right, 0))
    }
}

private struct PlayerControlsVisibilityObserverLayer<Content: View>: View {
    @ObservedObject var visibility: PlayerPlaybackControlsVisibilityModel
    @ViewBuilder let render: (Bool, Double, Bool) -> Content
    var body: some View {
        render(visibility.isVisible, visibility.opacity, visibility.acceptsHitTesting)
    }
}

private struct PlayerControlEdgeScrimLayer: View {
    let contentInsets: EdgeInsets
    var showsTopScrim = true
    var showsNormalBottomScrim = true
    var isShelfExpanded = false
    var body: some View {
        GeometryReader { proxy in
            let visibleWidth = max(1, proxy.size.width - contentInsets.leading - contentInsets.trailing)
            let visibleHeight = max(1, proxy.size.height - contentInsets.top - contentInsets.bottom)
            ZStack {
                VStack(spacing: 0) {
                    if showsTopScrim {
                        LinearGradient(stops: [.init(color: .black.opacity(0.64), location: 0),
                                .init(color: .black.opacity(0.36), location: 0.45),
                                .init(color: .black.opacity(0.10), location: 0.78), .init(color: .clear, location: 1),
                            ], startPoint: .top, endPoint: .bottom
                        ).frame(width: visibleWidth, height: min(max(visibleHeight * 0.24, 80), 132))
                            .frame(maxWidth: .infinity, alignment: .top)
                    }
                    Spacer(minLength: 0)
                    if showsNormalBottomScrim {
                        LinearGradient(stops: [
                                .init(color: .clear, location: 0), .init(color: .black.opacity(0.18), location: 0.52),
                                .init(color: .black.opacity(0.44), location: 1), ], startPoint: .top, endPoint: .bottom
                        ).frame(width: visibleWidth, height: min(max(visibleHeight * 0.28, 72), 148))
                            .frame(maxWidth: .infinity, alignment: .bottom)
                            .opacity(isShelfExpanded ? 0 : 1)
                    }
                }
                if isShelfExpanded {
                    LinearGradient(stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .black.opacity(0.32), location: 0.28),
                        .init(color: .black.opacity(0.68), location: 0.62),
                        .init(color: .black.opacity(0.86), location: 1),
                    ], startPoint: .top, endPoint: .bottom)
                    .frame(width: visibleWidth, height: min(max(visibleHeight * 0.72, 240), 420))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                }
            }.padding(contentInsets)
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

private func currentPlayerNetworkUnavailable() -> Bool {
    #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-test-player-offline") { return true }
    #endif
    return NetworkPathSnapshot.shared.networkUnavailable == true
}

struct BiliPlayerSurfaceOverlayLayer: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var networkUnavailable = false
    let state: BiliPlayerSurfaceChromeState
    let speedBoostModel: PlayerSpeedBoostModel
    let seekPreviewModel: PlayerSeekPreviewModel
    var onUnlockSpeedBoost: (() -> Void)? = nil
    var chapterTimeline: VideoChapterTimeline? = nil
    var fullscreenBottomInset: CGFloat = 0
    var showsFirstFrameTimingHUD: Bool = false
    var firstFrameBadgeText: String? = nil
    var firstFrameBadgeDotColor: Color? = nil
    var firstFrameCopyDetailsText: String? = nil
    var onTapFirstFrameBadge: (() -> Void)? = nil
    private static let overlayScaleTransition = AnyTransition.opacity.combined(with: .scale(scale: 0.96))
    var body: some View {
        let topAccessoryPadding = max(0, state.contentInsets.top) + (state.presentation == .embedded ? 10 : 16)
        let overlayTransition: AnyTransition =
            reduceMotion ? .opacity : Self.overlayScaleTransition
        let sponsorBottomClearance = PlayerActionNoticeStyle.sponsorBottomClearance(
            contentBottomInset: state.contentInsets.bottom,
            fullscreenBottomInset: fullscreenBottomInset,
            controlsBottomLift: state.controlsBottomLift,
            showsActivePlaybackControls: state.showsActivePlaybackControls)
        ZStack {
            Group {
                if let surfaceOverlay = state.surfaceOverlay {
                    surfaceOverlay.frame(maxWidth: .infinity, maxHeight: .infinity).zIndex(1)
                }
                if state.showsPlayerLoadingChrome {
                    DelayedLoadingContent {
                        HStack(spacing: 8) {
                            ProgressView().progressViewStyle(.circular).controlSize(.small).tint(.white)
                                .accessibilityHidden(true)
                            Text(state.isBuffering ? "缓冲中" : "加载中").font(.caption2.weight(.semibold))
                        }.biliLiquidGlassForeground(shadowOpacity: 0.24).padding(.horizontal, 14).padding(.vertical, 9)
                            .biliPlayerLegibleClearGlass(interactive: false, in: Capsule())
                    }.padding(state.presentation == .embedded ? 12 : 16).zIndex(2)
                }
                playbackSnapshotImages
                if state.showsRotationSnapshot {
                    PlayerRotationTransitionSnapshotView(snapshot: state.rotationSnapshot,
                        constrainsToVideoAspect: state.constrainsRotationSnapshotToVideoAspect
                    ).background(Color.black).opacity(state.rotationSnapshotOpacity).zIndex(7)
                }
                if state.showsInlineLoadingProgress, !state.isUserSeeking, !networkUnavailable {
                    PlayerInlineLoadingIndicator(message: "正在缓冲").padding(.top, topAccessoryPadding)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .transition(overlayTransition).zIndex(6)
                }
                PlayerSeekPreviewOverlayHost(
                    seekPreviewModel: seekPreviewModel,
                    isFullscreen: state.isFullscreenActive || state.presentation == .fullScreen,
                    bottomInset: max(0, state.contentInsets.bottom),
                    controlsBottomLift: state.controlsBottomLift,
                    chapterTimeline: chapterTimeline,
                    transition: overlayTransition
                ).zIndex(6)
                if let levelIndicator = state.activeLevelIndicator {
                    PlayerDialHUDOverlay(
                        target: levelIndicator.target,
                        value: levelIndicator.value
                    )
                        .transition(.opacity)
                        .zIndex(8.1)
                }
            }.allowsHitTesting(false)
            if let errorMessage = state.errorMessage {
                PlayerSurfaceErrorOverlayCard(
                    errorMessage: errorMessage,
                    isEmbedded: state.presentation == .embedded,
                    onRetryPlayback: state.onRetryPlayback
                ).zIndex(8.5)
            }
            if let notice = state.recentSponsorBlockSkipNotice, state.errorMessage == nil {
                if let seekUndo = state.seekUndoController {
                    PlayerSponsorBlockSkipNoticeSeekUndoAwareHost(
                        seekUndo: seekUndo,
                        seekUndoScope: state.seekUndoScope,
                        showsActivePlaybackControls: state.showsActivePlaybackControls,
                        notice: notice,
                        leadingPadding: max(14, state.contentInsets.leading + 16),
                        baseBottomPadding: sponsorBottomClearance,
                        onUndo: state.onUndoSponsorBlockSkip
                    )
                    .transition(overlayTransition)
                    .zIndex(8.2)
                } else {
                    PlayerSponsorBlockSkipNoticeOverlay(
                        notice: notice,
                        leadingPadding: max(14, state.contentInsets.leading + 16),
                        bottomPadding: sponsorBottomClearance,
                        onUndo: state.onUndoSponsorBlockSkip
                    )
                    .transition(overlayTransition)
                    .zIndex(8.2)
                }
            }
            PlayerSpeedBoostOverlayHost(
                speedBoostModel: speedBoostModel, topAccessoryPadding: topAccessoryPadding,
                transition: overlayTransition, onUnlockSpeedBoost: onUnlockSpeedBoost
            ).zIndex(8)
            let effectiveShowsFirstFrameHUD = showsFirstFrameTimingHUD || state.showsFirstFrameTimingHUD
            let effectiveFirstFrameBadgeText = firstFrameBadgeText ?? state.firstFrameBadgeText
            if effectiveShowsFirstFrameHUD,
               let badgeText = effectiveFirstFrameBadgeText,
               !badgeText.isEmpty,
               state.errorMessage == nil
            {
                PlayerFirstFrameTimingBadgePill(
                    text: badgeText,
                    dotColor: firstFrameBadgeDotColor ?? state.firstFrameBadgeDotColor ?? .green,
                    copyDetailsText: firstFrameCopyDetailsText ?? state.firstFrameCopyDetailsText ?? badgeText,
                    onTap: onTapFirstFrameBadge ?? state.onTapFirstFrameBadge
                )
                .padding(.top, topAccessoryPadding)
                .padding(.trailing, max(12, state.contentInsets.trailing + 12))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .zIndex(7.8)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .onAppear {
                networkUnavailable = currentPlayerNetworkUnavailable()
                if let errorMessage = state.errorMessage, !errorMessage.isEmpty {
                    AccessibilityNotification.Announcement("播放出错，\(errorMessage)").post()
                }
            }
            .onChange(of: state.errorMessage) { _, errorMessage in
                if let errorMessage, !errorMessage.isEmpty {
                    AccessibilityNotification.Announcement("播放出错，\(errorMessage)").post()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .biliPlaybackConnectivityDidChange)) { _ in
                networkUnavailable = currentPlayerNetworkUnavailable()
            }.transaction { transaction in if reduceMotion { transaction.animation = nil } }
    }

    @ViewBuilder private var playbackSnapshotImages: some View {
        if state.showsSeekSnapshot {
            PlayerRotationTransitionSnapshotView(snapshot: state.seekSnapshot, constrainsToVideoAspect: false)
                .background(Color.black).opacity(state.seekSnapshotDisplayOpacity).zIndex(5)
        }
        if state.showsAppBackgroundRecoverySnapshot {
            PlayerRotationTransitionSnapshotView(snapshot: state.appBackgroundRecoverySnapshot,
                constrainsToVideoAspect: state.constrainsRotationSnapshotToVideoAspect
            ).background(Color.black).opacity(state.appBackgroundRecoverySnapshotOpacity).zIndex(6)
        }
    }
}

private struct PlayerSurfaceErrorOverlayCard: View {
    @Environment(\.appThemeTintFillColor) private var appTintFillColor
    let errorMessage: String
    let isEmbedded: Bool
    let onRetryPlayback: (() -> Void)?
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.yellow)
                .accessibilityHidden(true)
            Text(errorMessage)
                .font(.footnote.weight(.medium))
                .multilineTextAlignment(.center)
                .lineLimit(3)
            if let onRetryPlayback {
                Button(action: onRetryPlayback) {
                    Label("重试播放", systemImage: "arrow.clockwise")
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 16)
                        .frame(minHeight: 38)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(appTintFillColor)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                .accessibilityIdentifier("ui.player.error.retry")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .foregroundStyle(.white)
        .biliPlayerLegibleClearGlass(interactive: false, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ui.player.error")
        .padding(isEmbedded ? 10 : 16)
    }
}

/// Lightweight read-only top-right first-frame timing pill (`● 首帧 512ms · mirrorcos`).
/// Zero timers or periodic redraws once first frame lands; tap opens network diagnostics,
/// long-press copies the 6-stage startup breakdown.
private struct PlayerFirstFrameTimingBadgePill: View {
    let text: String
    let dotColor: Color
    let copyDetailsText: String
    let onTap: (() -> Void)?

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text(text)
                .font(.caption2.weight(.medium).monospacedDigit())
                .foregroundStyle(.white)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .frame(minHeight: 22)
        .background(
            Capsule(style: .continuous)
                .fill(Color.black.opacity(0.56))
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5)
                )
        )
        .contentShape(Capsule(style: .continuous))
        .onTapGesture {
            onTap?()
        }
        .onLongPressGesture(minimumDuration: 0.45) {
            UIPasteboard.general.string = copyDetailsText
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(text)
        .accessibilityAddTraits(onTap != nil ? .isButton : [])
        .accessibilityIdentifier("ui.player.firstFrameTimingHUD")
    }
}

private struct PlayerSponsorBlockSkipNoticeSeekUndoAwareHost: View {
    @ObservedObject var seekUndo: PlayerSeekUndoController
    let seekUndoScope: PlayerSeekUndoScope?
    let showsActivePlaybackControls: Bool
    let notice: SponsorBlockSkipNotice
    let leadingPadding: CGFloat
    let baseBottomPadding: CGFloat
    let onUndo: (() -> Void)?
    private var liftsForSeekUndo: Bool {
        guard showsActivePlaybackControls, let entry = seekUndo.state.entry else { return false }
        return seekUndoScope == nil || entry.scope == seekUndoScope
    }
    var body: some View {
        let extraClearance: CGFloat = liftsForSeekUndo
            ? PlayerActionNoticeStyle.touchMinHeight + PlayerActionNoticeStyle.noticeStackSpacing : 0
        PlayerSponsorBlockSkipNoticeOverlay(
            notice: notice,
            leadingPadding: leadingPadding,
            bottomPadding: baseBottomPadding + extraClearance,
            onUndo: onUndo)
    }
}

private struct PlayerSponsorBlockSkipNoticeOverlay: View {
    let notice: SponsorBlockSkipNotice
    let leadingPadding: CGFloat
    let bottomPadding: CGFloat
    let onUndo: (() -> Void)?
    var body: some View {
        PlayerActionNoticeCapsule(
            systemImage: "forward.end.fill",
            message: notice.displayText,
            actionTitle: onUndo != nil ? notice.undoActionTitle : nil,
            actionAccessibilityLabel: "撤回跳过\(notice.categoryTitle)",
            actionAccessibilityIdentifier: "ui.player.sponsorBlock.undo",
            onAction: onUndo.map { action in
                { PlayerPlaybackControlsVisibilityModel.afterTouch(action) }
            })
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ui.player.sponsorBlock.notice")
        .padding(.leading, leadingPadding)
        .padding(.bottom, bottomPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
    }
}

private struct PlayerSpeedBoostOverlayHost: View {
    @ObservedObject var speedBoostModel: PlayerSpeedBoostModel
    let topAccessoryPadding: CGFloat
    let transition: AnyTransition
    let onUnlockSpeedBoost: (() -> Void)?
    var body: some View {
        if speedBoostModel.isIndicatorVisible {
            PlayerSpeedBoostIndicator(phase: speedBoostModel.phase, displayedRate: speedBoostModel.displayedRate,
                displayedRateTitle: speedBoostModel.displayedRateTitle,
                isLockTargetHighlighted: speedBoostModel.isLockTargetHighlighted, onUnlock: onUnlockSpeedBoost
            ).allowsHitTesting(speedBoostModel.phase == .locked && onUnlockSpeedBoost != nil)
                .padding(.top, topAccessoryPadding).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .transition(transition)
        }
    }
}

private struct PlayerSeekPreviewOverlayHost: View {
    @ObservedObject var seekPreviewModel: PlayerSeekPreviewModel
    let isFullscreen: Bool
    let bottomInset: CGFloat
    let controlsBottomLift: CGFloat
    let chapterTimeline: VideoChapterTimeline?
    let transition: AnyTransition

    static func inlineBottomClearance(
        containerSize: CGSize,
        activeScrubSource: PlayerScrubInteractionSource?,
        bottomInset: CGFloat,
        controlsBottomLift: CGFloat
    ) -> CGFloat {
        let baseBottom = max(0, bottomInset) + controlsBottomLift
        if activeScrubSource == .pinnedProgress {
            // Clear the flush-bottom idle hairline bar (22pt hit height / 21pt dragging halo) by 12pt.
            return baseBottom + PlayerBottomEdgeIdleProgressBar.hitHeight + 12
        }
        // In progress-only scrubbing, the transport button row stays mounted at opacity 0
        // (1184) to avoid rebuilding Liquid Glass layers. Clear the full bottom-edge stack:
        // edge inset + button row height + stack spacing + 28pt progress row + 4pt breathing room
        // (= 11.5pt clear gap above the 13pt expanded scrubber track).
        let edgeInset: CGFloat = bottomInset > 0 ? 2 : 6
        let controlHeight = PlayerNativeControlMetrics.adaptive(
            for: containerSize, isFullscreen: false, isLandscapeFullscreen: false, isLive: false
        ).controlHeight
        let stackSpacing: CGFloat = 8
        let progressSectionHeight = PlayerNativeProgressSlider.bottomEdgeLayoutHeight
        let gapAboveProgressSection: CGFloat = 4
        return baseBottom + edgeInset + controlHeight + stackSpacing + progressSectionHeight + gapAboveProgressSection
    }

    var body: some View {
        if let presentation = seekPreviewModel.presentation {
            let chapterTitle = PlayerSeekPreviewLayoutGeometry.activeChapterTitle(
                at: presentation.currentTime, timeline: chapterTimeline)
            if isFullscreen {
                PlayerSeekPreviewOverlay(
                    presentation: presentation,
                    isCompactNonFullscreen: false,
                    chapterTitle: chapterTitle)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                .transition(transition)
            } else if presentation.isCancelPending {
                PlayerSeekPreviewOverlay(
                    presentation: presentation,
                    isCompactNonFullscreen: true,
                    chapterTitle: nil)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                .transition(transition)
            } else {
                GeometryReader { proxy in
                    let bottomClearance = Self.inlineBottomClearance(
                        containerSize: proxy.size,
                        activeScrubSource: seekPreviewModel.scrubState.activeSource,
                        bottomInset: bottomInset,
                        controlsBottomLift: controlsBottomLift)
                    let placement = PlayerSeekPreviewLayoutGeometry.resolve(
                        containerWidth: proxy.size.width,
                        progress: presentation.progress,
                        isFullscreen: false,
                        aspectRatio: presentation.imageAspectRatio,
                        bottomClearance: bottomClearance)
                    let leadingInset = max(0, placement.centerX - placement.cardWidth / 2)
                    // Clamp vertically so short inline players or tall chapter+hint cards never clip off the top.
                    VStack(spacing: 0) {
                        Spacer(minLength: 0).layoutPriority(-2)
                        PlayerSeekPreviewOverlay(
                            presentation: presentation,
                            isCompactNonFullscreen: true,
                            chapterTitle: chapterTitle)
                            .fixedSize(horizontal: false, vertical: true)
                            .layoutPriority(1)
                        Color.clear
                            .frame(minHeight: 0, idealHeight: placement.bottomOffset, maxHeight: placement.bottomOffset)
                            .layoutPriority(0)
                    }
                    .padding(.top, 6)
                    .padding(.leading, leadingInset)
                    .frame(width: proxy.size.width, height: proxy.size.height, alignment: .bottomLeading)
                }
                .transition(transition)
            }
        }
    }
}

nonisolated enum PlayerOfflineNotice {
    static func message(isBuffering: Bool) -> String { isBuffering ? "网络已断开，等待网络恢复" : "网络已断开" }
}

private struct PlayerOfflineNoticeOverlay: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let isBuffering: Bool
    let bottomPadding: CGFloat
    @State private var networkUnavailable = false
    var body: some View {
        ZStack {
            if networkUnavailable {
                Label(PlayerOfflineNotice.message(isBuffering: isBuffering), systemImage: "wifi.slash")
                    .font(.caption.weight(.medium)).foregroundStyle(.white).padding(.horizontal, 11)
                    .padding(.vertical, 6.5).biliPlayerLegibleClearGlass(interactive: false, in: Capsule())
                    .accessibilityElement(children: .combine).accessibilityIdentifier("player.network.disconnected")
                    .padding(.horizontal, 12).padding(.bottom, bottomPadding)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .transition(.opacity)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).allowsHitTesting(false)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: networkUnavailable)
            .onAppear { updateConnectivityState() }
            .onReceive(NotificationCenter.default.publisher(for: .biliPlaybackConnectivityDidChange)) { _ in
                updateConnectivityState()
            }
    }
    private func updateConnectivityState() {
        let unavailable = currentPlayerNetworkUnavailable()
        let becameUnavailable = unavailable && !networkUnavailable
        networkUnavailable = unavailable
        if becameUnavailable {
            AccessibilityNotification.Announcement(PlayerOfflineNotice.message(isBuffering: isBuffering)).post()
        }
    }
}

private struct PlayerOfflineNoticeHostModifier: ViewModifier {
    let isBuffering: Bool
    let isPresented: Bool
    let bottomInset: CGFloat
    @State private var networkUnavailable = false

    func body(content: Content) -> some View {
        content
            .onAppear { updateConnectivityState() }
            .onReceive(NotificationCenter.default.publisher(for: .biliPlaybackConnectivityDidChange)) { _ in
                updateConnectivityState()
            }
            .overlayPreferenceValue(PlayerProgressBoundsPreferenceKey.self) { progressBounds in
                if isPresented && networkUnavailable {
                    GeometryReader { proxy in
                        let bottomPadding = progressBounds.map { max(8, proxy.size.height - proxy[$0].minY + 8) }
                            ?? (bottomInset + PlayerBottomEdgeIdleProgressBar.idleTrackHeight + 10)
                        PlayerOfflineNoticeOverlay(isBuffering: isBuffering, bottomPadding: bottomPadding)
                    }.allowsHitTesting(false)
                }
            }
    }

    private func updateConnectivityState() {
        networkUnavailable = currentPlayerNetworkUnavailable()
    }
}

extension View {
    func playerOfflineNotice(isBuffering: Bool, isPresented: Bool = true, bottomInset: CGFloat = 0) -> some View {
        modifier(PlayerOfflineNoticeHostModifier(
            isBuffering: isBuffering,
            isPresented: isPresented,
            bottomInset: bottomInset
        ))
    }
}

struct PlayerLoadingPlaceholder: View {
    let progress: Double
    let message: String
    let isFinishing: Bool
    var secondaryMessage: String? = nil
    var showsChromeSkeleton = false
    var showsProgress = true
    private var accessibilityMessage: String {
        if isFinishing { return "即将开始播放" }
        return secondaryMessage.map { "\(message)，\($0)" } ?? message
    }
    var body: some View {
        ZStack {
            Color.black
            if showsProgress {
                DelayedLoadingContent {
                    ProgressView().progressViewStyle(.circular).controlSize(.regular).tint(.white)
                        .accessibilityLabel(accessibilityMessage)
                }
            }
            if showsChromeSkeleton { PlayerLoadingChromeSkeleton() }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct PlayerLoadingChromeSkeleton: View {
    private let metrics = PlayerNativeControlMetrics.portrait
    var body: some View {
        let circle = Circle().fill(Color.white.opacity(0.16))
            .frame(width: metrics.controlHeight, height: metrics.controlHeight)
        ZStack {
            circle.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(.top, 10)
                .padding(.leading, 20)
            VStack(spacing: metrics.stackSpacing) {
                Capsule().fill(Color.white.opacity(0.20)).frame(height: 3)
                    .frame(height: metrics.progressControlHeight, alignment: .center)
                HStack(spacing: metrics.controlSpacing) {
                    circle
                    Capsule().fill(Color.white.opacity(0.14))
                        .frame(width: metrics.timeLabelWidth, height: metrics.controlHeight)
                    Spacer(minLength: 0)
                    Capsule().fill(Color.white.opacity(0.14))
                        .frame(width: metrics.qualityButtonMaxWidth, height: metrics.controlHeight)
                    circle
                    circle
                }.frame(height: metrics.controlHeight)
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom).padding(.horizontal, 20)
                .padding(.bottom, 8)
        }.opacity(0.36).allowsHitTesting(false).accessibilityHidden(true)
    }
}
