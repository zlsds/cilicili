import Foundation
import SwiftUI

nonisolated enum PlayerHardwareKeyboardCommand: String, CaseIterable, Equatable, Sendable {
    case togglePlayPause
    case seekBackward
    case seekForward
    case toggleFullscreen
    case toggleMute
    case toggleDanmaku
    var seekDeltaSeconds: Double? {
        switch self {
        case .seekBackward: -5
        case .seekForward: 5
        default: nil
        }
    }
}

nonisolated enum PlayerHardwareKeyboardPolicy {
    static let defaultSeekStepSeconds: Double = 5
    static func shouldHandleCommand(isTextInputActive: Bool, hasBlockingModal: Bool) -> Bool {
        !isTextInputActive && !hasBlockingModal
    }
    static func resolvedSeekTarget(currentTime: Double, duration: Double?, deltaSeconds: Double) -> Double {
        let base = currentTime.isFinite ? currentTime : 0
        let raw = base + deltaSeconds
        if let duration, duration.isFinite, duration > 0 {
            return min(max(raw, 0), duration)
        }
        return max(raw, 0)
    }
}

struct BiliPlayerNativeControlsActionBuilder {
    let viewModel: PlayerStateViewModel
    let configuration: BiliPlayerViewConfiguration
    let visibilityActions: BiliPlayerPlaybackControlsVisibilityActions
    let seekPreviewModel: PlayerSeekPreviewModel
    let seekPreviewAPI: BiliAPIClient?
    let seekPreviewContext: PlayerSeekPreviewContext?
    let holdCurrentFrameForSeek: () -> Void
    let prepareUserSeekWarmup: (Double, Bool) -> Void
    let resetPreparedScrubProgress: () -> Void
    var isFullscreenActiveOverride: Bool? = nil
    var actions: PlayerNativePlaybackControlsActions {
        let resolvedDuration = { viewModel.playbackClock.duration ?? viewModel.displayDuration ?? 0 }
        return PlayerNativePlaybackControlsActions(onScrubStart: { progress in
                guard !viewModel.isTerminated else { return }
                seekPreviewModel.beginScrub(
                    api: seekPreviewAPI, context: seekPreviewContext, source: .nativeProgress, progress: progress,
                    duration: resolvedDuration())
                visibilityActions.markInteraction(keepsVisible: true)
                prepareUserSeekWarmup(progress, true)
                viewModel.beginUserScrubInteraction(source: .nativeProgress)
            }, onScrubChanged: { progress in
                guard !viewModel.isTerminated else { return }
                seekPreviewModel.updateScrub(progress: progress, duration: resolvedDuration())
                prepareUserSeekWarmup(progress, false)
                viewModel.updateLiveScrubPreview(toProgress: progress)
            }, onScrubEnded: { progress in
                seekPreviewModel.endScrub()
                guard !viewModel.isTerminated else {
                    resetPreparedScrubProgress()
                    return }
                prepareUserSeekWarmup(progress, true)
                holdCurrentFrameForSeek()
                viewModel.seekAfterSliderCommit(to: progress)
                resetPreparedScrubProgress()
                if let entry = viewModel.playbackClock.seekUndo.state.entry, entry.scope == viewModel.seekUndoScope {
                    visibilityActions.showForSeekUndo()
                } else { visibilityActions.markInteraction() }
            }, onScrubCancelled: {
                seekPreviewModel.endScrub()
                resetPreparedScrubProgress()
                guard !viewModel.isTerminated else { return }
                viewModel.cancelUserScrubInteraction()
                visibilityActions.markInteraction()
            }, onFineScrubScaleChanged: { scale in
                seekPreviewModel.updateFineScrubScale(scale)
            }, onTogglePlayback: {
                guard !viewModel.isTerminated else { return }
                visibilityActions.markInteraction()
                viewModel.togglePlayback()
            }, onToggleDanmaku: {
                guard !viewModel.isTerminated else { return }
                if let onShow = configuration.onShowDanmakuSettings {
                    visibilityActions.markInteraction(keepsVisible: true)
                    onShow()
                } else {
                    visibilityActions.markInteraction()
                    configuration.onToggleDanmaku?()
                }
            }, onToggleFullscreen: {
                guard !viewModel.isTerminated else { return }
                visibilityActions.hideForRotation()
                if isFullscreenActiveOverride ?? configuration.isFullscreenActive {
                    configuration.onExitFullscreen?()
                } else { configuration.onRequestFullscreen?() }
            }, seekUndoScope: { viewModel.seekUndoScope }, onUndoSeek: { progress in
                guard viewModel.seekUndoScope != nil else { return }
                prepareUserSeekWarmup(progress, true)
                holdCurrentFrameForSeek()
                viewModel.seekAfterSliderCommit(to: progress)
                resetPreparedScrubProgress()
                visibilityActions.markInteraction()
            }, onSeekUndoVisibilityChanged: { visibilityActions.setSeekUndoHold($0) })
    }
}

struct BiliPlayerNativeControlsHost: View {
    @Environment(\.playerNativeControlMetrics) private var environmentControlMetrics
    let context: BiliPlayerViewRenderContext
    let renderState: BiliPlayerViewRenderState
    var actions: PlayerNativePlaybackControlsActions?
    var progressStyle: PlayerNativeProgressStyle = .standard
    var isFullscreenActiveOverride: Bool? = nil
    var usesEnvironmentControlMetrics = false
    var controlMetricsOverride: PlayerNativeControlMetrics? = nil
    var body: some View {
        let cfg = context.configuration
        let resolvedActions = actions ?? BiliPlayerNativeControlsActionBuilder(
                viewModel: context.viewModel, configuration: cfg, visibilityActions: renderState.visibilityActions,
                seekPreviewModel: context.seekPreviewModel, seekPreviewAPI: context.seekPreviewAPI,
                seekPreviewContext: context.seekPreviewContext,
                    holdCurrentFrameForSeek: context.holdCurrentFrameForSeek,
                prepareUserSeekWarmup: context.prepareUserSeekWarmup,
                resetPreparedScrubProgress: context.resetPreparedScrubProgress,
                isFullscreenActiveOverride: isFullscreenActiveOverride).actions
        PlayerNativePlaybackControls(clock: context.viewModel.playbackClock, seekUndo: context.viewModel.playbackClock.seekUndo,
            metrics: controlMetricsOverride ?? (usesEnvironmentControlMetrics ? environmentControlMetrics : renderState.controlMetrics),
            layout: cfg.controlLayout, canSeek: context.surfaceState.canSeek, isPlaying: context.surfaceState.isPlaying,
            isDanmakuEnabled: cfg.isDanmakuEnabled,
            showsDanmakuButton: cfg.controlLayout.isLive && cfg.onShowDanmakuSettings != nil,
            canToggleFullscreen: cfg.canToggleFullscreen,
            isFullscreenActive: isFullscreenActiveOverride ?? cfg.isFullscreenActive,
            controlsLeadingAccessory: cfg.controlsLeadingAccessory, controlsAccessory: cfg.controlsAccessory,
            controlsCenterAccessory: cfg.controlsCenterAccessory, progressStyle: progressStyle,
                actions: resolvedActions)
    }
}

nonisolated enum PlayerControlBarLayoutMode: Equatable, Sendable {
    case compactInline
    case wideEmbedded
    case landscapeFullscreen
}

nonisolated struct PlayerControlBarLayoutSpec: Equatable, Sendable {
    let mode: PlayerControlBarLayoutMode
    let showsInlineSpeed: Bool
    let showsDanmakuCompose: Bool
    let showsDanmakuToggle: Bool
    let showsTopLeadingFullscreenClose: Bool
    let showsInlineQualityOnTrailing: Bool
    let showsInlineSubtitleButton: Bool
    let showsTopTrailingMoreButton: Bool
    let showsTopTrailingListenButton: Bool
    let showsTopTrailingMiniPlayerButton: Bool
    let showsTopTrailingCastButton: Bool
    let usesGlassForNonInteractiveStatus: Bool
}

nonisolated enum PlayerControlBarLayoutPolicy {
    /// Width threshold separating compact inline iPhone / iPad Slide Over from wide embedded iPad chrome.
    static let wideEmbeddedMinWidth: CGFloat = 560
    /// Below this width on iPad (Slide Over / narrow split), always fall back to compact inline 1B layout.
    static let slideOverCompactMaxWidth: CGFloat = 500

    /// Density and placement are independent. An iPad split player may be
    /// 480–559 pt wide while its compact actions still fit at opposite edges.
    static let padEmbeddedEdgeAlignmentMinWidth: CGFloat = 480
    static func alignsEmbeddedTransportToContainer(containerWidth: CGFloat, mode: PlayerControlBarLayoutMode,
        isPad: Bool, isFullscreen: Bool, isAudioOnly: Bool, isPortraitFeed: Bool, isLive: Bool) -> Bool {
        guard containerWidth.isFinite, containerWidth > 0, !isFullscreen, !isAudioOnly, !isPortraitFeed, !isLive
        else { return false }
        return mode == .wideEmbedded || (isPad && mode == .compactInline
            && containerWidth >= padEmbeddedEdgeAlignmentMinWidth)
    }

    /// Subtract exactly the same edge insets applied outside the controls.
    /// The measured canvas width is authoritative, never the picture aspect
    /// ratio or a proposal originating inside GlassEffectContainer.
    static func embeddedTransportContentWidth(containerWidth: CGFloat?, leadingPad: CGFloat,
        trailingPad: CGFloat, alignsToContainer: Bool) -> CGFloat? {
        guard alignsToContainer, let containerWidth, containerWidth.isFinite,
              leadingPad.isFinite, trailingPad.isFinite, leadingPad >= 0, trailingPad >= 0,
              containerWidth > leadingPad + trailingPad else { return nil }
        return containerWidth - leadingPad - trailingPad
    }

    static func resolveMode(
        containerWidth: CGFloat,
        isFullscreen: Bool,
        isLandscapeFullscreen: Bool = false,
        isAudioOnly: Bool = false,
        isPortraitFeed: Bool = false
    ) -> PlayerControlBarLayoutMode {
        if isAudioOnly || isPortraitFeed {
            return .compactInline
        }
        if isLandscapeFullscreen || (isFullscreen && containerWidth >= wideEmbeddedMinWidth) {
            return .landscapeFullscreen
        }
        if isFullscreen {
            return .compactInline
        }
        if containerWidth >= wideEmbeddedMinWidth {
            return .wideEmbedded
        }
        return .compactInline
    }

    static func resolve(
        containerWidth: CGFloat,
        isFullscreen: Bool,
        isLandscapeFullscreen: Bool = false,
        isAudioOnly: Bool = false,
        isPortraitFeed: Bool = false,
        isPad: Bool = false,
        canUseListenMode: Bool = false,
        hasMiniPlayerAction: Bool = false
    ) -> PlayerControlBarLayoutSpec {
        let mode = resolveMode(
            containerWidth: containerWidth,
            isFullscreen: isFullscreen,
            isLandscapeFullscreen: isLandscapeFullscreen,
            isAudioOnly: isAudioOnly,
            isPortraitFeed: isPortraitFeed
        )
        let showsInteractiveVideoChrome = !isAudioOnly && !isPortraitFeed
        switch mode {
        case .compactInline:
            return PlayerControlBarLayoutSpec(
                mode: .compactInline,
                showsInlineSpeed: false,
                showsDanmakuCompose: false,
                showsDanmakuToggle: showsInteractiveVideoChrome,
                showsTopLeadingFullscreenClose: false,
                showsInlineQualityOnTrailing: showsInteractiveVideoChrome,
                showsInlineSubtitleButton: false,
                showsTopTrailingMoreButton: showsInteractiveVideoChrome,
                showsTopTrailingListenButton: false,
                showsTopTrailingMiniPlayerButton: showsInteractiveVideoChrome && !isFullscreen && hasMiniPlayerAction,
                showsTopTrailingCastButton: showsInteractiveVideoChrome,
                usesGlassForNonInteractiveStatus: false
            )
        case .wideEmbedded:
            return PlayerControlBarLayoutSpec(
                mode: .wideEmbedded,
                showsInlineSpeed: true,
                showsDanmakuCompose: true,
                showsDanmakuToggle: true,
                showsTopLeadingFullscreenClose: false,
                showsInlineQualityOnTrailing: true,
                showsInlineSubtitleButton: true,
                showsTopTrailingMoreButton: true,
                showsTopTrailingListenButton: isPad && canUseListenMode,
                showsTopTrailingMiniPlayerButton: hasMiniPlayerAction,
                showsTopTrailingCastButton: true,
                usesGlassForNonInteractiveStatus: false
            )
        case .landscapeFullscreen:
            return PlayerControlBarLayoutSpec(
                mode: .landscapeFullscreen,
                showsInlineSpeed: true,
                showsDanmakuCompose: true,
                showsDanmakuToggle: true,
                showsTopLeadingFullscreenClose: !isPad,
                showsInlineQualityOnTrailing: true,
                showsInlineSubtitleButton: true,
                showsTopTrailingMoreButton: true,
                showsTopTrailingListenButton: isPad && canUseListenMode,
                showsTopTrailingMiniPlayerButton: false,
                showsTopTrailingCastButton: true,
                usesGlassForNonInteractiveStatus: false
            )
        }
    }
}

nonisolated enum PlayerBottomProgressBarMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case inlineOnly
    case always
    case fullscreenOnly
    case never
    var id: String { rawValue }
    var title: String {
        switch self {
        case .inlineOnly: "仅非全屏"
        case .always: "始终显示"
        case .fullscreenOnly: "仅全屏"
        case .never: "始终隐藏"
        }
    }
    func showsIdleHairline(
        isFullscreen: Bool,
        isControlsContainerVisible: Bool,
        isLive: Bool,
        isAudioOnly: Bool,
        isScreenLocked: Bool,
        isCollapsedChrome: Bool,
        isLayoutTransitioning: Bool,
        isPictureInPicture: Bool,
        hasDuration: Bool
    ) -> Bool {
        guard !isControlsContainerVisible, !isLive, !isAudioOnly, !isScreenLocked,
            !isCollapsedChrome, !isLayoutTransitioning, !isPictureInPicture, hasDuration
        else { return false }
        return switch self {
        case .always: true
        case .inlineOnly: !isFullscreen
        case .fullscreenOnly: isFullscreen
        case .never: false
        }
    }
}

struct PlayerBottomEdgeIdleProgressBar: View {
    static let hitHeight: CGFloat = 22.0
    static let idleTrackHeight: CGFloat = 2.5
    static let highContrastIdleTrackHeight: CGFloat = 3.0
    static let draggingTrackHeight: CGFloat = 6.0
    static let thumbDiameter: CGFloat = 14.0
    static let haloDiameter: CGFloat = 36.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.appThemeTintColor) private var appTintColor
    @Environment(\.playerChapterStops) private var chapterStops
    @ObservedObject var clock: PlayerPlaybackClock
    let canSeek: Bool
    var isFullscreen = false
    let onScrubStart: (Double) -> Void
    let onScrubChanged: (Double) -> Void
    let onScrubEnded: (Double) -> Void
    let onScrubCancelled: () -> Void
    var onFineScrubScaleChanged: ((Double) -> Void)? = nil
    var onDraggingChanged: ((Bool) -> Void)? = nil
    @State private var scrubbingState = PlayerNativeProgressScrubbingState()
    @State private var isDragging = false
    @State private var hasDeliveredScrubStart = false
    @State private var slideDetents: PlayerSlideDetents?
    private var effectiveCanSeek: Bool { canSeek && (clock.duration ?? 0) > 0 }
    private var highContrast: Bool { reduceTransparency || colorSchemeContrast == .increased }
    private var displayProgress: Double {
        PlayerNativeProgressSlider.clampedProgress(
            scrubbingState.isEditing ? scrubbingState.editingProgress : clock.displayProgress)
    }
    private var trackHeight: CGFloat {
        if isDragging { return Self.draggingTrackHeight }
        return highContrast ? Self.highContrastIdleTrackHeight : Self.idleTrackHeight
    }
    private var trackBottomLift: CGFloat {
        (isFullscreen && isDragging) ? 14 : 0
    }
    var body: some View {
        GeometryReader { proxy in
            let width = max(0, proxy.size.width)
            let clamped = displayProgress
            let duration = clock.duration ?? 0
            let height = trackHeight
            let thumbCenterX = min(
                max(width * CGFloat(clamped), Self.thumbDiameter / 2),
                max(Self.thumbDiameter / 2, width - Self.thumbDiameter / 2))
            let bufferedFill: Color = isFullscreen
                ? Color.white.opacity(highContrast ? 0.62 : 0.48)
                : appTintColor.opacity(0.38)
            let playedFill: Color = isFullscreen
                ? Color.white.opacity(highContrast ? 1.0 : 0.96)
                : appTintColor
            let haloFill: Color = isFullscreen
                ? Color.white.opacity(highContrast ? 0.30 : 0.24)
                : appTintColor.opacity(0.24)
            let thumbFill: Color = isFullscreen ? Color.white : appTintColor
            let thumbStroke: Color = isFullscreen
                ? Color.black.opacity(highContrast ? 0.65 : 0.45)
                : Color.white.opacity(0.92)
            ZStack(alignment: .bottomLeading) {
                ZStack(alignment: .leading) {
                    if isFullscreen {
                        Capsule()
                            .fill(Color.black.opacity(highContrast ? 0.40 : 0.26))
                            .frame(width: width, height: height)
                    }
                    Capsule()
                        .fill(Color.white.opacity(highContrast ? 0.42 : (isFullscreen ? 0.30 : 0.28)))
                        .frame(width: width, height: height)
                    if duration.isFinite, duration > 0 {
                        ForEach(Array(clock.bufferedRanges.enumerated()), id: \.offset) { _, range in
                            let startFraction = min(max(range.start / duration, 0), 1)
                            let endFraction = min(max(range.end / duration, startFraction), 1)
                            let segWidth = max(0, width * CGFloat(endFraction - startFraction))
                            if segWidth > 0.5 {
                                Capsule()
                                    .fill(bufferedFill)
                                    .frame(width: segWidth, height: height)
                                    .offset(x: width * CGFloat(startFraction))
                                    .animation(nil, value: startFraction)
                                    .animation(nil, value: segWidth)
                            }
                        }
                    }
                    Capsule()
                        .fill(playedFill)
                        .frame(width: max(0, width * CGFloat(clamped)), height: height)
                        .opacity(clamped > 0 ? 1 : 0)
                        .shadow(
                            color: isFullscreen ? .black.opacity(highContrast ? 0.62 : 0.42) : .clear,
                            radius: isFullscreen ? 1 : 0,
                            y: 0)
                        .animation(nil, value: clamped)
                }
                .frame(width: width, height: height, alignment: .leading)
                .overlay {
                    PlayerChapterMarks(
                        stops: chapterStops, isHairline: !isDragging, usesMonochromeHighContrast: isFullscreen)
                }
                .overlay(alignment: .leading) {
                    ZStack {
                        Circle()
                            .fill(haloFill)
                            .frame(width: Self.haloDiameter, height: Self.haloDiameter)
                        Circle()
                            .fill(thumbFill)
                            .frame(width: Self.thumbDiameter, height: Self.thumbDiameter)
                            .overlay { Circle().stroke(thumbStroke, lineWidth: isFullscreen ? 1.0 : 1.5) }
                            .shadow(color: .black.opacity(isFullscreen ? 0.38 : 0.28), radius: 3, y: 1)
                    }
                    .frame(width: Self.haloDiameter, height: Self.haloDiameter)
                    .opacity(isDragging ? 1 : 0)
                    .scaleEffect(isDragging ? 1 : 0.65)
                    .position(x: thumbCenterX, y: height / 2)
                }
                .padding(.bottom, trackBottomLift)
                .animation(reduceMotion ? nil : .snappy(duration: 0.16), value: isDragging)
                .allowsHitTesting(false)
                PlayerNativeProgressGestureCaptureLayer(
                    isEnabled: effectiveCanSeek,
                    verticalHitPadding: 0,
                    usesFineScrubbing: true,
                    requiresIntentionalDrag: true,
                    onScrubCancelled: cancelActiveScrub,
                    onScrubChanged: { updateScrub(at: $0) },
                    onScrubEnded: { finishScrub(at: $0) },
                    onFineScrubScaleChanged: onFineScrubScaleChanged)
            }
            .frame(width: width, height: proxy.size.height, alignment: .bottomLeading)
        }
        .frame(height: Self.hitHeight)
        .padding(.horizontal, 0)
        .padding(.bottom, 0)
        .onChange(of: effectiveCanSeek) { _, enabled in
            if !enabled { cancelActiveScrub() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            if isDragging || scrubbingState.isEditing {
                cancelActiveScrub()
            }
        }
        .onDisappear {
            if isDragging || scrubbingState.isEditing {
                cancelActiveScrub()
            } else {
                hasDeliveredScrubStart = false
                slideDetents = nil
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("播放进度")
        .accessibilityValue(
            PlayerProgressAccessibilityFormatter.accessibilityValue(
                progress: displayProgress, duration: clock.duration))
        .accessibilityIdentifier("player.bottomIdleProgressBar")
        .accessibilityAdjustableAction { direction in
            guard effectiveCanSeek, let duration = clock.duration, duration > 0 else { return }
            let step = min(max(10.0 / duration, 0.02), 0.10)
            let delta = direction == .increment ? step : -step
            let target = min(max(displayProgress + delta, 0), 1)
            onScrubStart(displayProgress)
            onScrubChanged(target)
            onScrubEnded(target)
        }
    }
    private func updateScrub(at progress: Double) {
        var didBegin = false
        scrubbingState.beginScrub(at: progress, canSeek: effectiveCanSeek, onScrubStart: { startProgress in
            didBegin = true
            isDragging = true
            onDraggingChanged?(true)
            slideDetents = PlayerSlideDetents(origin: startProgress)
            PlayerSlideDetentHaptics.prepare()
            Haptics.light()
            onScrubStart(startProgress)
            hasDeliveredScrubStart = true
        })
        if !didBegin, hasDeliveredScrubStart, scrubbingState.shouldReportChange(at: progress, minimumDelta: 0.001) {
            scrubbingState.editingProgress = PlayerNativeProgressSlider.clampedProgress(progress)
            if var detents = slideDetents {
                let event = detents.update(progress: progress)
                slideDetents = detents
                if event != .none { PlayerSlideDetentHaptics.play(event) }
            }
            onScrubChanged(progress)
        }
    }
    private func finishScrub(at progress: Double) {
        let shouldHaptic = scrubbingState.isEditing && effectiveCanSeek
        if effectiveCanSeek, !hasDeliveredScrubStart {
            onScrubStart(scrubbingState.isEditing ? scrubbingState.editingProgress : progress)
        }
        hasDeliveredScrubStart = false
        slideDetents = nil
        scrubbingState.finishScrub(at: progress, canSeek: effectiveCanSeek, onScrubEnded: onScrubEnded)
        if isDragging {
            isDragging = false
            onDraggingChanged?(false)
        }
        if shouldHaptic { Haptics.light() }
    }
    private func cancelActiveScrub() {
        let wasEditing = scrubbingState.isEditing
        hasDeliveredScrubStart = false
        slideDetents = nil
        scrubbingState.reset()
        if isDragging {
            isDragging = false
            onDraggingChanged?(false)
        }
        if wasEditing { onScrubCancelled() }
    }
}
