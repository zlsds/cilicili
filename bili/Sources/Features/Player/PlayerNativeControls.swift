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
    /// Compact VOD's fixed controls are play, danmaku, optional portrait
    /// entry, fullscreen and the native quality pill. Reserve four 44pt
    /// touch targets plus the existing quality width and spacing so the
    /// optional chapter chip can yield to the established geometry.
    static func minimumCompactPhoneTransportWidth(controlHeight: CGFloat, qualityWidth: CGFloat,
        spacing: CGFloat) -> CGFloat {
        guard controlHeight.isFinite, qualityWidth.isFinite, spacing.isFinite,
            controlHeight > 0, qualityWidth > 0, spacing >= 0 else { return .infinity }
        return 4 * max(44, controlHeight) + max(44, qualityWidth) + 2 * spacing
    }

    static func alignsEmbeddedTransportToContainer(containerWidth: CGFloat, mode: PlayerControlBarLayoutMode,
        isPad: Bool, isFullscreen: Bool, isAudioOnly: Bool, isPortraitFeed: Bool, isLive: Bool,
        compactPhoneAvailableWidth: CGFloat? = nil, compactPhoneMinimumWidth: CGFloat? = nil) -> Bool {
        guard containerWidth.isFinite, containerWidth > 0, !isFullscreen, !isAudioOnly, !isPortraitFeed, !isLive
        else { return false }
        if mode == .wideEmbedded { return true }
        guard mode == .compactInline else { return false }
        if isPad { return containerWidth >= padEmbeddedEdgeAlignmentMinWidth }
        guard let available = compactPhoneAvailableWidth, let minimum = compactPhoneMinimumWidth,
            available.isFinite, minimum.isFinite, minimum > 0 else { return false }
        return available >= minimum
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
