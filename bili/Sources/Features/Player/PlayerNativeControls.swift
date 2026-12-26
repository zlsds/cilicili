import Foundation
import SwiftUI

nonisolated enum DanmakuControlIconPolicy {
    static func visibilityAssetName(isEnabled: Bool) -> String {
        isEnabled ? "DanmakuOn" : "DanmakuOff"
    }
    static let sendSystemImageName = "plus.bubble"
    static func visibilityAccessibilityLabel(isEnabled: Bool) -> String {
        isEnabled ? "关闭弹幕" : "开启弹幕"
    }
    static func visibilityAccessibilityValue(isEnabled: Bool) -> String {
        isEnabled ? "已开启" : "已关闭"
    }
    static let visibilityAccessibilityHint = "轻点切换弹幕显示状态"
    static let sendAccessibilityLabel = "发弹幕"
    static let sendAccessibilityHint = "轻点打开发送弹幕输入框"
}

/// Optical dimensions, not button dimensions. The square custom asset is fitted
/// into a smaller drawn box than the two wide SF Symbols at the same font size.
nonisolated enum PlayerPlaybackGlyphSizing {
    static func danmakuToggleSide(base: CGFloat) -> CGFloat { (base * 1.23).rounded() }
    static func danmakuSendPointSize(base: CGFloat) -> CGFloat { (base * 0.86).rounded() }
    static func subtitlePointSize(base: CGFloat) -> CGFloat { (base * 0.82).rounded() }
    static func isDanmakuVisibilityAsset(_ name: String) -> Bool {
        name == DanmakuControlIconPolicy.visibilityAssetName(isEnabled: true)
            || name == DanmakuControlIconPolicy.visibilityAssetName(isEnabled: false)
    }
}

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

struct PlayerNativeControlMetrics: Equatable {
    let controlHeight, progressControlHeight, sliderVisualScale, iconSize: CGFloat
    let timeFont: Font
    let stackSpacing, groupSpacing, controlSpacing, timeLabelWidth, qualityButtonMaxWidth: CGFloat
    let qualityHorizontalPadding: CGFloat
    var horizontalEdgeInset: CGFloat = 20
    var maxChromeWidth: CGFloat? = nil
    static let portrait = PlayerNativeControlMetrics(
        controlHeight: 34, progressControlHeight: 26, sliderVisualScale: 0.90, iconSize: 15,
        timeFont: .caption.monospacedDigit(), stackSpacing: 6, groupSpacing: 12, controlSpacing: 10, timeLabelWidth: 108,
        qualityButtonMaxWidth: 112, qualityHorizontalPadding: 9)
    static let livePortrait = PlayerNativeControlMetrics(
        controlHeight: 36, progressControlHeight: 26, sliderVisualScale: 0.90, iconSize: 15,
        timeFont: .caption.monospacedDigit(), stackSpacing: 7, groupSpacing: 12, controlSpacing: 8, timeLabelWidth: 104,
        qualityButtonMaxWidth: 112, qualityHorizontalPadding: 9)
    static let landscape = PlayerNativeControlMetrics(
        controlHeight: 40, progressControlHeight: 28, sliderVisualScale: 0.96, iconSize: 17,
        timeFont: .caption.monospacedDigit(), stackSpacing: 8, groupSpacing: 14, controlSpacing: 10, timeLabelWidth: 96,
        qualityButtonMaxWidth: 112, qualityHorizontalPadding: 11, horizontalEdgeInset: 28, maxChromeWidth: 960)
    private static let mediumFullscreenFallback = PlayerNativeControlMetrics(
        controlHeight: 38, progressControlHeight: 28, sliderVisualScale: 0.94, iconSize: 16,
        timeFont: .caption.monospacedDigit(), stackSpacing: 8, groupSpacing: 14, controlSpacing: 8, timeLabelWidth: 112,
        qualityButtonMaxWidth: 104, qualityHorizontalPadding: 10)
    nonisolated static func adaptive(for containerSize: CGSize, horizontalSizeClass: UserInterfaceSizeClass? = nil,
        verticalSizeClass: UserInterfaceSizeClass? = nil, isFullscreen: Bool = false,
        isLandscapeFullscreen: Bool = false, isLive: Bool = false) -> PlayerNativeControlMetrics {
        let width = containerSize.width
        guard width > 0 else {
            if isLandscapeFullscreen || verticalSizeClass == .compact { return .landscape }
            if isLive { return .livePortrait }
            return isFullscreen ? .mediumFullscreenFallback : .portrait
        }
        let height = containerSize.height > 0 ? containerSize.height : 900
        let adaptiveInset = AdaptiveLayoutPolicy.horizontalInset(
            for: width, horizontalSizeClass: horizontalSizeClass, containerHeight: height, adaptiveEnabled: true)
        if (width >= 1120 && (isFullscreen || isLandscapeFullscreen)) || (!isFullscreen && width >= 960) {
            return PlayerNativeControlMetrics(
                controlHeight: isLandscapeFullscreen && !isLive ? 36 : 44,
                progressControlHeight: 30, sliderVisualScale: 1.0,
                iconSize: isLandscapeFullscreen && !isLive ? 16 : 18,
                timeFont: .footnote.monospacedDigit(), stackSpacing: 10, groupSpacing: 12, controlSpacing: 8,
                timeLabelWidth: 104, qualityButtonMaxWidth: 96, qualityHorizontalPadding: 10,
                horizontalEdgeInset: max(adaptiveInset, 32), maxChromeWidth: 960)
        }
        if isLandscapeFullscreen || verticalSizeClass == .compact {
            return PlayerNativeControlMetrics(
                controlHeight: isLandscapeFullscreen && !isLive ? 36 : 40, progressControlHeight: 28,
                sliderVisualScale: 0.96, iconSize: isLandscapeFullscreen && !isLive ? 15 : 17,
                timeFont: .caption.monospacedDigit(), stackSpacing: 8, groupSpacing: 10, controlSpacing: 8,
                timeLabelWidth: 96, qualityButtonMaxWidth: 96, qualityHorizontalPadding: 9,
                horizontalEdgeInset: width >= 840 ? 28 : max(adaptiveInset, 20), maxChromeWidth: 960)
        }
        if isFullscreen || width >= 560 {
            return PlayerNativeControlMetrics(
                controlHeight: 38, progressControlHeight: 28, sliderVisualScale: 0.94, iconSize: 16,
                timeFont: .caption.monospacedDigit(), stackSpacing: 8, groupSpacing: 14, controlSpacing: 8,
                timeLabelWidth: 112, qualityButtonMaxWidth: 104, qualityHorizontalPadding: 10,
                horizontalEdgeInset: adaptiveInset, maxChromeWidth: width >= 720 ? 880 : nil)
        }
        if width >= 414 {
            return PlayerNativeControlMetrics(
                controlHeight: isLive ? 36 : 34, progressControlHeight: 26, sliderVisualScale: 0.90, iconSize: 15,
                timeFont: .caption.monospacedDigit(), stackSpacing: 6, groupSpacing: 12, controlSpacing: 10,
                timeLabelWidth: 108, qualityButtonMaxWidth: 112, qualityHorizontalPadding: 9)
        }
        return PlayerNativeControlMetrics(
            controlHeight: isLive ? 34 : 32, progressControlHeight: 24, sliderVisualScale: 0.86, iconSize: 14,
            timeFont: .caption2.monospacedDigit(), stackSpacing: 6, groupSpacing: 10, controlSpacing: 12,
            timeLabelWidth: 104, qualityButtonMaxWidth: 68, qualityHorizontalPadding: 8, horizontalEdgeInset: 16)
    }
    func sized(controlHeight: CGFloat, iconSize: CGFloat) -> PlayerNativeControlMetrics {
        PlayerNativeControlMetrics(controlHeight: controlHeight, progressControlHeight: progressControlHeight,
            sliderVisualScale: sliderVisualScale, iconSize: iconSize, timeFont: timeFont, stackSpacing: stackSpacing,
            groupSpacing: groupSpacing, controlSpacing: controlSpacing, timeLabelWidth: timeLabelWidth,
            qualityButtonMaxWidth: qualityButtonMaxWidth, qualityHorizontalPadding: qualityHorizontalPadding,
            horizontalEdgeInset: horizontalEdgeInset, maxChromeWidth: maxChromeWidth)
    }
}

private struct PlayerNativeControlMetricsKey: EnvironmentKey { static let defaultValue =
    PlayerNativeControlMetrics.portrait }
private struct PlayerBottomEdgeButtonRowInsetsKey: EnvironmentKey {
    static let defaultValue = EdgeInsets(top: 0, leading: 16, bottom: 8, trailing: 16)
}
private struct PlayerScrubProgressOnlyActiveKey: EnvironmentKey { static let defaultValue = false }
private struct PlayerShowsControlButtonRowKey: EnvironmentKey { static let defaultValue = true }

extension EnvironmentValues {
    var playerNativeControlMetrics: PlayerNativeControlMetrics {
        get { self[PlayerNativeControlMetricsKey.self] }
        set { self[PlayerNativeControlMetricsKey.self] = newValue }
    }
    var playerBottomEdgeButtonRowInsets: EdgeInsets {
        get { self[PlayerBottomEdgeButtonRowInsetsKey.self] }
        set { self[PlayerBottomEdgeButtonRowInsetsKey.self] = newValue }
    }
    var playerScrubProgressOnlyActive: Bool {
        get { self[PlayerScrubProgressOnlyActiveKey.self] }
        set { self[PlayerScrubProgressOnlyActiveKey.self] = newValue }
    }
    var playerShowsControlButtonRow: Bool {
        get { self[PlayerShowsControlButtonRowKey.self] }
        set { self[PlayerShowsControlButtonRowKey.self] = newValue }
    }
}

struct PlayerNativePlaybackControlsActions {
    let onScrubStart: (Double) -> Void
    let onScrubChanged: (Double) -> Void
    let onScrubEnded: (Double) -> Void
    let onScrubCancelled: () -> Void
    var onFineScrubScaleChanged: ((Double) -> Void)? = nil
    let onTogglePlayback: () -> Void
    let onToggleDanmaku: () -> Void
    let onToggleFullscreen: () -> Void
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
                visibilityActions.markInteraction()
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
            })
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
        PlayerNativePlaybackControls(clock: context.viewModel.playbackClock,
            metrics: usesEnvironmentControlMetrics ? environmentControlMetrics : renderState.controlMetrics,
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

struct PlayerNativeGlassIconButton: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let systemName, accessibilityLabel: String
    var assetImageName: String? = nil
    var accessibilityIdentifier: String? = nil
    var usesSymbolReplaceTransition = false
    let metrics: PlayerNativeControlMetrics
    let action: () -> Void
    @ViewBuilder var body: some View {
        let icon = (assetImageName.map { Image($0) } ?? Image(systemName: systemName))
            .font(.system(size: metrics.iconSize, weight: .semibold))
            .frame(width: metrics.controlHeight, height: metrics.controlHeight)
        let hitInset = -max(0, (44 - metrics.controlHeight) / 2)
        let btn = Button(action: action) {
            if let assetImageName, PlayerPlaybackGlyphSizing.isDanmakuVisibilityAsset(assetImageName) {
                let side = PlayerPlaybackGlyphSizing.danmakuToggleSide(base: metrics.iconSize)
                Image(assetImageName).resizable().scaledToFit()
                    .font(.system(size: metrics.iconSize, weight: .semibold))
                    .frame(width: side, height: side)
                    .frame(width: metrics.controlHeight, height: metrics.controlHeight)
            } else if usesSymbolReplaceTransition && !reduceMotion {
                icon.contentTransition(.symbolEffect(.replace))
            } else {
                icon
            }
        }.contentShape(Circle().inset(by: hitInset))
            .biliPlayerCompactGlassCircle(metrics: metrics).accessibilityLabel(accessibilityLabel)
        if let accessibilityIdentifier { btn.accessibilityIdentifier(accessibilityIdentifier) } else { btn }
    }
}

struct PlayerNativeTimeLabel: View {
    @ObservedObject var clock: PlayerPlaybackClock
    let metrics: PlayerNativeControlMetrics
    private var currentText: String { BiliFormatters.duration(Int(clock.displayCurrentTime.rounded())) }
    private var fullTimeText: String {
        guard let duration = clock.duration, duration > 0 else { return "\(currentText) / --:--" }
        return "\(currentText) / \(BiliFormatters.duration(Int(duration.rounded())))"
    }
    var body: some View {
        ViewThatFits(in: .horizontal) {
            Text(fullTimeText)
            Text(currentText)
        }.font(metrics.timeFont).biliLiquidGlassForeground(shadowOpacity: 0.20).lineLimit(1).minimumScaleFactor(0.82)
            .accessibilityLabel("播放时间 \(fullTimeText)")
    }
}

struct PlayerNativeEdgeTimestampLabel: View {
    enum Kind {
        case current
        case duration
    }
    @ObservedObject var clock: PlayerPlaybackClock
    let metrics: PlayerNativeControlMetrics
    let kind: Kind
    let isEmphasized: Bool
    private var displayText: String {
        switch kind {
        case .current: return BiliFormatters.duration(Int(clock.displayCurrentTime.rounded()))
        case .duration: guard let duration = clock.duration, duration > 0 else { return "--:--" }
            return BiliFormatters.duration(Int(duration.rounded()))
        }
    }
    var body: some View {
        Text(displayText).font(metrics.timeFont.weight(isEmphasized ? .semibold : .medium))
            .foregroundStyle(Color.white.opacity(isEmphasized ? 1.0 : 0.88))
            .shadow(color: .black.opacity(0.45), radius: 2, y: 1).lineLimit(1).fixedSize(horizontal: true,
                vertical: false)
            .allowsHitTesting(false).accessibilityLabel(kind == .current ? "当前时间 \(displayText)" : "总时长 \(displayText)")
    }
}

/// Replaces the bottom-right fullscreen button, e.g. the portrait player's rotate button for landscape videos.
struct PlayerFullscreenToggleOverride {
    let systemName, accessibilityLabel, accessibilityIdentifier: String
    let action: () -> Void
}

extension EnvironmentValues {
    @Entry var playerFullscreenToggleOverride: PlayerFullscreenToggleOverride? = nil
    @Entry var playerPortraitFeedEntry: PlayerPortraitFeedEntry? = nil
    /// Shown above the progress bar with the other controls, e.g. the portrait player's uploader row.
    @Entry var playerControlsTopAccessory: AnyView? = nil
    /// Leading accessory in the native playback button row.
    @Entry var playerControlsLeadingAccessory: AnyView? = nil
    /// Only the optional chapter chip yields width before the existing controls.
    @Entry var playerControlsLeadingAccessoryYieldsWidth = false
    /// Narrow-window chapter fallback, beside the existing progress track rather than in a new row.
    @Entry var playerControlsProgressLeadingAccessory: AnyView? = nil
    @Entry var playerControlsBottomAccessory: AnyView? = nil
    /// Hides the trailing fullscreen/collapse button when collapse already lives in the top-leading bar.
    @Entry var playerHidesFullscreenToggle = false
    /// Hides the entire playback button row (e.g. portrait swipe-feed mode where actions live in top/bottom toolbars).
    @Entry var playerHidesControlButtonRow = false
    /// Uses a refined 3.5 pt idle hairline track (expanding to 8 pt while scrubbing) in portrait feed playback.
    @Entry var playerProgressCompactTrack = false
}

/// The detail player's 竖屏 button next to fullscreen (Issue #78).
struct PlayerPortraitFeedEntry {
    let action: () -> Void
}

/// Same size as the other round buttons, so the row keeps its width on every iPhone. The symbol is the
/// official client's: four corner brackets around a portrait rectangle.
struct PlayerPortraitFeedEntryButton: View {
    let metrics: PlayerNativeControlMetrics
    let action: () -> Void
    var body: some View {
        Button {
            Haptics.light()
            action()
        } label: {
            PlayerPortraitFeedEntrySymbol(
                width: (metrics.iconSize * 0.92).rounded(), height: (metrics.iconSize * 1.2).rounded()
            ).frame(width: metrics.controlHeight, height: metrics.controlHeight)
                .biliLiquidGlassForeground(shadowOpacity: 0.20)
        }.biliPlayerCompactGlassCircle(metrics: metrics)
            .accessibilityLabel("竖屏播放").accessibilityHint("全屏竖着播放，上下滑动切换视频")
            .accessibilityIdentifier("ui.player.portraitFeed.enter")
    }
}

struct PlayerPortraitFeedEntrySymbol: View {
    let width, height: CGFloat
    var body: some View {
        let arm = min(width, height) * 0.4
        Path { path in
            path.move(to: CGPoint(x: 0, y: arm))
            path.addLine(to: .zero)
            path.addLine(to: CGPoint(x: arm, y: 0))
            path.move(to: CGPoint(x: width - arm, y: 0))
            path.addLine(to: CGPoint(x: width, y: 0))
            path.addLine(to: CGPoint(x: width, y: arm))
            path.move(to: CGPoint(x: width, y: height - arm))
            path.addLine(to: CGPoint(x: width, y: height))
            path.addLine(to: CGPoint(x: width - arm, y: height))
            path.move(to: CGPoint(x: arm, y: height))
            path.addLine(to: CGPoint(x: 0, y: height))
            path.addLine(to: CGPoint(x: 0, y: height - arm))
        }.stroke(style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
            .frame(width: width, height: height).accessibilityHidden(true)
    }
}

nonisolated enum PlayerPortraitFeedEntryLayoutPolicy {
    /// With the extra button the row tightens its gaps, so it fits a 375 pt wide iPhone with the quality and
    /// subtitle controls showing.
    static let maximumRowSpacing: CGFloat = 8
    static func rowSpacing(controlSpacing: CGFloat, showsEntry: Bool) -> CGFloat {
        showsEntry ? min(controlSpacing, maximumRowSpacing) : controlSpacing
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

struct PlayerNativeControlButtonRow: View {
    @Environment(\.playerControlsLeadingAccessory) private var envControlsLeadingAccessory
    @Environment(\.playerControlsLeadingAccessoryYieldsWidth) private var leadingAccessoryYieldsWidth
    @Environment(\.playerFullscreenToggleOverride) private var fullscreenToggleOverride
    @Environment(\.playerPortraitFeedEntry) private var portraitFeedEntry
    @Environment(\.playerHidesFullscreenToggle) private var hidesFullscreenToggle
    let clock: PlayerPlaybackClock
    let metrics: PlayerNativeControlMetrics
    let layout: BiliPlayerControlLayout
    let isPlaying, isDanmakuEnabled, showsDanmakuButton, canToggleFullscreen, isFullscreenActive: Bool
    var controlsLeadingAccessory: AnyView? = nil
    let controlsAccessory, controlsCenterAccessory: AnyView?
    var hidesTimeLabel = false
    let actions: PlayerNativePlaybackControlsActions
    private var showsPortraitFeedEntry: Bool {
        canToggleFullscreen && !isFullscreenActive && portraitFeedEntry != nil
    }
    var body: some View {
        ZStack {
            HStack(
                spacing: PlayerPortraitFeedEntryLayoutPolicy.rowSpacing(
                    controlSpacing: metrics.controlSpacing, showsEntry: showsPortraitFeedEntry)
            ) {
                if layout.showsPlaybackToggle {
                    PlayerNativeGlassIconButton(systemName: isPlaying ? "pause.fill" : "play.fill",
                        accessibilityLabel: isPlaying ? "暂停" : "播放",
                        accessibilityIdentifier: "ui.player.playback.toggle",
                        usesSymbolReplaceTransition: true,
                        metrics: metrics,
                        action: actions.onTogglePlayback)
                }
                if let leading = controlsLeadingAccessory ?? envControlsLeadingAccessory {
                    let hitVerticalOverflow = max((44 - metrics.controlHeight) / 2, 0)
                    leading
                        .frame(height: max(metrics.controlHeight, 44))
                        .padding(.vertical, -hitVerticalOverflow)
                        .layoutPriority(leadingAccessoryYieldsWidth ? -1 : 0)
                }
                if layout.showsTimeLabel && !hidesTimeLabel {
                    PlayerNativeTimeLabel(clock: clock, metrics: metrics)
                        .frame(width: metrics.timeLabelWidth, height: metrics.controlHeight)
                }
                if layout.isLive, let controlsAccessory { controlsAccessory.frame(height: metrics.controlHeight) }
                Spacer(minLength: 0).layoutPriority(leadingAccessoryYieldsWidth ? -2 : 0)
                if !layout.isLive, let controlsAccessory { controlsAccessory.frame(height: metrics.controlHeight) }
                if showsDanmakuButton {
                    PlayerNativeGlassIconButton(
                        systemName: "gear",
                        accessibilityLabel: layout.isLive ? "直播播放设置" : "弹幕设置",
                        assetImageName: layout.isLive ? nil : DanmakuControlIconPolicy.visibilityAssetName(isEnabled: isDanmakuEnabled),
                        accessibilityIdentifier: "ui.player.danmaku.toggle", metrics: metrics,
                        action: actions.onToggleDanmaku)
                }
                if showsPortraitFeedEntry, let portraitFeedEntry {
                    PlayerPortraitFeedEntryButton(metrics: metrics, action: portraitFeedEntry.action)
                }
                let effectiveCanToggleFullscreen = canToggleFullscreen && !hidesFullscreenToggle
                if effectiveCanToggleFullscreen, let fullscreenToggleOverride {
                    PlayerNativeGlassIconButton(
                        systemName: fullscreenToggleOverride.systemName,
                        accessibilityLabel: fullscreenToggleOverride.accessibilityLabel,
                        accessibilityIdentifier: fullscreenToggleOverride.accessibilityIdentifier, metrics: metrics,
                        action: fullscreenToggleOverride.action)
                } else if effectiveCanToggleFullscreen {
                    PlayerNativeGlassIconButton(systemName: isFullscreenActive
                            ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                        accessibilityLabel: isFullscreenActive ? "退出全屏" : "全屏",
                        accessibilityIdentifier: "ui.player.fullscreen.toggle", metrics: metrics,
                        action: actions.onToggleFullscreen)
                }
            }
            if let controlsCenterAccessory { controlsCenterAccessory.frame(height: metrics.controlHeight) }
        }.frame(maxWidth: .infinity).frame(height: metrics.controlHeight)
    }
}

struct PlayerNativePlaybackControls: View {
    @Environment(\.playerControlsTopAccessory) private var topAccessory
    @Environment(\.playerControlsProgressLeadingAccessory) private var progressLeadingAccessory
    @Environment(\.playerControlsBottomAccessory) private var bottomAccessory
    @Environment(\.playerBottomEdgeButtonRowInsets) private var bottomEdgeButtonRowInsets
    @Environment(\.playerScrubProgressOnlyActive) private var isScrubProgressOnlyActive
    @Environment(\.playerShowsControlButtonRow) private var showsControlButtonRowEnvironment
    @Environment(\.playerHidesControlButtonRow) private var hidesControlButtonRow
    let clock: PlayerPlaybackClock
    let metrics: PlayerNativeControlMetrics
    let layout: BiliPlayerControlLayout
    let canSeek, isPlaying, isDanmakuEnabled, showsDanmakuButton, canToggleFullscreen, isFullscreenActive: Bool
    var controlsLeadingAccessory: AnyView? = nil
    let controlsAccessory, controlsCenterAccessory: AnyView?
    let progressStyle: PlayerNativeProgressStyle
    let actions: PlayerNativePlaybackControlsActions
    private var showsControlButtonRow: Bool { showsControlButtonRowEnvironment && !isScrubProgressOnlyActive }
    private var progressSection: some View {
        let height = progressStyle.usesEdgeToEdgeBottomAlignment
            ? PlayerNativeProgressSlider.bottomEdgeLayoutHeight : metrics.progressControlHeight
        return PlayerNativeProgressSlider(
            clock: clock, canSeek: canSeek, sliderVisualScale: metrics.sliderVisualScale, style: progressStyle,
            onScrubStart: actions.onScrubStart, onScrubChanged: actions.onScrubChanged,
            onScrubEnded: actions.onScrubEnded, onScrubCancelled: actions.onScrubCancelled,
            onFineScrubScaleChanged: actions.onFineScrubScaleChanged
        ).frame(maxWidth: .infinity).frame(height: height)
            .anchorPreference(key: PlayerProgressBoundsPreferenceKey.self, value: .bounds) { $0 }
            .accessibilityIdentifier("ui.player.progress").id(ObjectIdentifier(clock))
    }
    private func buttonRow(hidesTimeLabel: Bool) -> some View {
        PlayerNativeControlButtonRow(
            clock: clock, metrics: metrics, layout: layout, isPlaying: isPlaying, isDanmakuEnabled: isDanmakuEnabled,
            showsDanmakuButton: showsDanmakuButton, canToggleFullscreen: canToggleFullscreen,
            isFullscreenActive: isFullscreenActive, controlsLeadingAccessory: controlsLeadingAccessory,
            controlsAccessory: controlsAccessory, controlsCenterAccessory: controlsCenterAccessory,
            hidesTimeLabel: hidesTimeLabel, actions: actions)
    }
    var body: some View {
        let placeholderRow = Color.clear.frame(maxWidth: .infinity).frame(height: metrics.controlHeight)
            .allowsHitTesting(false)
        Group {
            if progressStyle.usesEdgeToEdgeBottomAlignment {
                VStack(spacing: 8) {
                    if let topAccessory, !isScrubProgressOnlyActive {
                        topAccessory.frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 8)
                    }
                    if layout.showsProgress {
                        HStack(spacing: 10) {
                            if let progressLeadingAccessory {
                                progressLeadingAccessory.layoutPriority(-1)
                                    .opacity(isScrubProgressOnlyActive ? 0 : 1)
                                    .allowsHitTesting(!isScrubProgressOnlyActive)
                                    .accessibilityHidden(isScrubProgressOnlyActive)
                            }
                            PlayerNativeEdgeTimestampLabel(
                                clock: clock, metrics: metrics, kind: .current, isEmphasized: isScrubProgressOnlyActive)
                            progressSection
                            PlayerNativeEdgeTimestampLabel(
                                clock: clock, metrics: metrics, kind: .duration,
                                    isEmphasized: isScrubProgressOnlyActive)
                        }.frame(maxWidth: .infinity)
                    }
                    if !hidesControlButtonRow {
                        if showsControlButtonRow {
                            let container = GlassEffectContainer(spacing: metrics.groupSpacing) {
                                buttonRow(hidesTimeLabel: layout.showsProgress)
                            }
                            if !layout.showsProgress {
                                container.anchorPreference(key: PlayerProgressBoundsPreferenceKey.self,
                                    value: .bounds) { $0 }
                            } else { container }
                        } else { placeholderRow }
                    }
                    if let bottomAccessory {
                        bottomAccessory.frame(maxWidth: .infinity).padding(.top, 10)
                            .opacity(isScrubProgressOnlyActive ? 0 : 1)
                            .allowsHitTesting(!isScrubProgressOnlyActive)
                            .accessibilityHidden(isScrubProgressOnlyActive)
                    }
                }.frame(maxWidth: metrics.maxChromeWidth ?? .infinity).frame(maxWidth: .infinity, alignment: .center)
                    .padding(.leading, bottomEdgeButtonRowInsets.leading)
                    .padding(.trailing, bottomEdgeButtonRowInsets.trailing)
                    .padding(.bottom, bottomEdgeButtonRowInsets.bottom).frame(maxWidth: .infinity)
            } else {
                GlassEffectContainer(spacing: metrics.groupSpacing) {
                    VStack(spacing: metrics.stackSpacing) {
                        if let topAccessory, !isScrubProgressOnlyActive {
                            topAccessory.frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if layout.showsProgress { progressSection }
                        if !hidesControlButtonRow {
                            if showsControlButtonRow { buttonRow(hidesTimeLabel: false) } else { placeholderRow }
                        }
                        if let bottomAccessory {
                            bottomAccessory.frame(maxWidth: .infinity).padding(.top, 6)
                                .opacity(isScrubProgressOnlyActive ? 0 : 1)
                                .allowsHitTesting(!isScrubProgressOnlyActive)
                                .accessibilityHidden(isScrubProgressOnlyActive)
                        }
                    }.frame(maxWidth: metrics.maxChromeWidth ?? .infinity).frame(maxWidth: .infinity,
                        alignment: .center)
                }
            }
        }.frame(maxWidth: .infinity).biliLiquidGlassForeground(shadowOpacity: 0.20).controlSize(.mini)
    }
}

enum PlayerNativeProgressScrubCalculator {
    static let halfSpeedLiftThreshold: CGFloat = 32
    static let quarterSpeedLiftThreshold: CGFloat = 64
    static func progress(locationX: CGFloat, width: CGFloat) -> Double {
        width > 0 ? min(max(Double(locationX / width), 0), 1) : 0
    }
    static func fineScrubScale(verticalLift: CGFloat) -> Double {
        if verticalLift >= quarterSpeedLiftThreshold { return 0.25 }
        return verticalLift >= halfSpeedLiftThreshold ? 0.5 : 1.0
    }
    static func adjustedProgress(
        anchorProgress: Double, anchorX: CGFloat, currentX: CGFloat, width: CGFloat, scale: Double) -> Double {
        guard width > 0 else { return 0 }
        return min(max(anchorProgress + Double((currentX - anchorX) / width) * scale, 0), 1)
    }
}

private struct PlayerNativeProgressScrubbingState {
    var editingProgress = 0.0
    var isEditing = false
    var hasReportedScrubStart = false
    private var lastReportedChangeProgress: Double?
    mutating func beginScrub(at progress: Double, canSeek: Bool, onScrubStart: (Double) -> Void) {
        guard canSeek else { return }
        let clamped = min(max(progress, 0), 1)
        isEditing = true
        editingProgress = clamped
        guard !hasReportedScrubStart else { return }
        hasReportedScrubStart = true
        lastReportedChangeProgress = nil
        onScrubStart(clamped)
    }
    mutating func finishScrub(at progress: Double, canSeek: Bool, onScrubEnded: (Double) -> Void) {
        guard canSeek else { return }
        let clamped = min(max(progress, 0), 1)
        editingProgress = clamped
        reset()
        onScrubEnded(clamped)
    }
    mutating func shouldReportChange(at progress: Double, minimumDelta: Double) -> Bool {
        let clamped = min(max(progress, 0), 1)
        if let last = lastReportedChangeProgress, abs(clamped - last) < minimumDelta { return false }
        lastReportedChangeProgress = clamped
        return true
    }
    mutating func reset() {
        hasReportedScrubStart = false
        isEditing = false
        lastReportedChangeProgress = nil
    }
}

extension EnvironmentValues {
    @Entry var playerProtectsLandscapeBottomProgress = false
}

/** A protected progress control previews only after a deliberate horizontal drag.
    The explicit visible controls retain release-only taps. The screen-edge hairline
    requires a confirmed horizontal drag; release alone can never start one. */
nonisolated enum PlayerProtectedProgressIntent: Equatable {
    case pending, pendingMoved, horizontal, rejected
    mutating func update(_ translation: CGSize) {
        guard self == .pending || self == .pendingMoved else { return }
        let x = abs(translation.width), y = abs(translation.height)
        if x >= 8, x >= 1.5 * y { self = .horizontal }
        else if y >= 6, y >= x { self = .rejected }
        else if hypot(x, y) > 3 || y > 1.5 || y > x + 0.5 { self = .pendingMoved }
    }
    func permitsTap(_ translation: CGSize) -> Bool {
        let x = abs(translation.width), y = abs(translation.height)
        return self == .pending && hypot(x, y) <= 3 && y <= 1.5 && y <= x + 0.5
    }
    mutating func permitsCommitOnRelease(_ translation: CGSize, requiresIntentionalDrag: Bool) -> Bool {
        if requiresIntentionalDrag { return self == .horizontal }
        update(translation)
        return self == .horizontal || permitsTap(translation)
    }
}

struct PlayerNativeProgressGestureCaptureLayer: View {
    private struct FineScrubSession {
        var anchorProgress: Double
        var anchorX, startY: CGFloat
        var scale: Double
    }
    let isEnabled: Bool
    var verticalHitPadding: CGFloat = -8
    var bottomHitPaddingOverride: CGFloat? = nil
    var usesFineScrubbing = false
    var requiresIntentionalDrag = false
    @Environment(\.playerProtectsLandscapeBottomProgress) private var protectsLandscapeProgress
    var onScrubCancelled: (() -> Void)? = nil
    let onScrubChanged: (Double) -> Void
    let onScrubEnded: (Double) -> Void
    var onFineScrubScaleChanged: ((Double) -> Void)? = nil
    @State private var activeFineScrubSession: FineScrubSession?
    @State private var protectedIntent = PlayerProtectedProgressIntent.pending
    @GestureState private var touchActive = false
    private var usesEdgeDragOnly: Bool { protectsLandscapeProgress && requiresIntentionalDrag }
    var body: some View {
        GeometryReader { proxy in
            Color.clear.contentShape(Rectangle()).gesture(
                // A small activation slop gives system edge gestures room to begin.
                // The existing 8 pt horizontal intent threshold is unchanged.
                DragGesture(minimumDistance: usesEdgeDragOnly ? 6 : 0)
                    .updating($touchActive) { _, active, _ in active = true }
                    .onChanged { value in
                        guard isEnabled else { return }
                        if protectsLandscapeProgress {
                            protectedIntent.update(value.translation)
                            guard protectedIntent == .horizontal else { return }
                        }
                        onScrubChanged(resolvedScrubChangedProgress(for: value, width: proxy.size.width))
                    }.onEnded { value in
                        defer { protectedIntent = .pending }
                        if isEnabled {
                            if protectsLandscapeProgress {
                                guard protectedIntent.permitsCommitOnRelease(value.translation,
                                    requiresIntentionalDrag: usesEdgeDragOnly) else {
                                    activeFineScrubSession = nil
                                    onFineScrubScaleChanged?(1.0)
                                    return
                                }
                                // Only the explicit progress control permits a release-only tap.
                                // A pinned edge drag must already have delivered horizontal updates.
                                if activeFineScrubSession == nil {
                                    onScrubChanged(resolvedScrubChangedProgress(for: value, width: proxy.size.width))
                                }
                            }
                            onScrubEnded(resolvedScrubEndedProgress(for: value, width: proxy.size.width))
                        } else {
                            activeFineScrubSession = nil
                            onFineScrubScaleChanged?(1.0)
                        }
                    }
            ).allowsHitTesting(isEnabled)
        }.padding(.top, verticalHitPadding)
            .padding(.bottom, protectsLandscapeProgress ? 0 : (bottomHitPaddingOverride ?? verticalHitPadding))
            .onChange(of: touchActive) { _, active in
                if protectsLandscapeProgress, !active {
                    // A system-cancelled drag does not get onEnded. Defer across that
                    // normal release callback, then roll back only a still-active drag.
                    DispatchQueue.main.async {
                        guard !touchActive, protectedIntent != .pending else { return }
                        if protectedIntent == .horizontal { onScrubCancelled?() }
                        protectedIntent = .pending
                        activeFineScrubSession = nil
                        onFineScrubScaleChanged?(1.0)
                    }
                }
            }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled {
                    protectedIntent = .pending
                    activeFineScrubSession = nil
                    onFineScrubScaleChanged?(1.0)
                }
            }
            .onDisappear {
                protectedIntent = .pending
                activeFineScrubSession = nil
                onFineScrubScaleChanged?(1.0)
            }
    }
    private func resolvedScrubChangedProgress(for value: DragGesture.Value, width: CGFloat) -> Double {
        guard usesFineScrubbing else {
            return PlayerNativeProgressScrubCalculator.progress(locationX: value.location.x, width: width)
        }
        var session = activeFineScrubSession
            ?? FineScrubSession(anchorProgress: PlayerNativeProgressScrubCalculator.progress(
                    locationX: value.startLocation.x, width: width),
                anchorX: value.startLocation.x, startY: value.startLocation.y, scale: 1.0)
        let newScale = PlayerNativeProgressScrubCalculator.fineScrubScale(
            verticalLift: max(0, session.startY - value.location.y))
        let current = PlayerNativeProgressScrubCalculator.adjustedProgress(
            anchorProgress: session.anchorProgress, anchorX: session.anchorX, currentX: value.location.x, width: width,
            scale: session.scale)
        if newScale != session.scale {
            session.anchorProgress = current
            session.anchorX = value.location.x
            session.scale = newScale
            onFineScrubScaleChanged?(newScale)
            Haptics.light()
        }
        activeFineScrubSession = session
        return current
    }
    private func resolvedScrubEndedProgress(for value: DragGesture.Value, width: CGFloat) -> Double {
        defer {
            activeFineScrubSession = nil
            onFineScrubScaleChanged?(1.0)
        }
        guard usesFineScrubbing, let session = activeFineScrubSession else {
            return PlayerNativeProgressScrubCalculator.progress(locationX: value.location.x, width: width)
        }
        return PlayerNativeProgressScrubCalculator.adjustedProgress(
            anchorProgress: session.anchorProgress, anchorX: session.anchorX, currentX: value.location.x, width: width,
            scale: session.scale)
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

nonisolated struct PlayerSlideDetents: Equatable, Sendable {
    enum DetentEvent: Equatable, Sendable {
        case none
        case tick
        case endStop
    }
    static let endStopEpsilon: Double = 0.0005
    static let bucketSize: Double = 0.1
    private(set) var origin: Double
    private var lastBucket: Int
    private var lastSideOfOrigin: Int
    private var isAtLowerBound: Bool
    private var isAtUpperBound: Bool
    init(origin: Double) {
        let clamped = Self.clamp(origin)
        self.origin = clamped
        self.lastBucket = Self.bucket(for: clamped)
        self.lastSideOfOrigin = 0
        self.isAtLowerBound = clamped <= Self.endStopEpsilon
        self.isAtUpperBound = clamped >= 1.0 - Self.endStopEpsilon
    }
    mutating func update(progress: Double) -> DetentEvent {
        let clamped = Self.clamp(progress)
        let atLower = clamped <= Self.endStopEpsilon
        let atUpper = clamped >= 1.0 - Self.endStopEpsilon
        let nextBucket = Self.bucket(for: clamped)
        let nextSide: Int
        if clamped < origin - Self.endStopEpsilon {
            nextSide = -1
        } else if clamped > origin + Self.endStopEpsilon {
            nextSide = 1
        } else {
            nextSide = 0
        }
        let hitLowerStop = atLower && !isAtLowerBound
        let hitUpperStop = atUpper && !isAtUpperBound
        let crossedBucket = nextBucket != lastBucket
        let crossedOrigin = lastSideOfOrigin != 0 && nextSide != lastSideOfOrigin
        isAtLowerBound = atLower
        isAtUpperBound = atUpper
        lastBucket = nextBucket
        if nextSide != 0 || lastSideOfOrigin != 0 {
            lastSideOfOrigin = nextSide
        }
        if hitLowerStop || hitUpperStop {
            return .endStop
        }
        if crossedBucket || crossedOrigin {
            return .tick
        }
        return .none
    }
    private static func clamp(_ value: Double) -> Double {
        value.isFinite ? min(max(value, 0), 1) : 0
    }
    private static func bucket(for clamped: Double) -> Int {
        min(max(Int(((clamped / bucketSize) + 1e-9).rounded(.down)), 0), 9)
    }
}

@MainActor private enum PlayerSlideDetentHaptics {
    private static let selectionGenerator = UISelectionFeedbackGenerator()
    private static let rigidGenerator = UIImpactFeedbackGenerator(style: .rigid)
    static func prepare() {
        selectionGenerator.prepare()
        rigidGenerator.prepare()
    }
    static func play(_ event: PlayerSlideDetents.DetentEvent) {
        switch event {
        case .none: break
        case .tick:
            selectionGenerator.selectionChanged()
            selectionGenerator.prepare()
        case .endStop:
            rigidGenerator.impactOccurred(intensity: 0.8)
            rigidGenerator.prepare()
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
        if scrubbingState.isEditing, !hasDeliveredScrubStart { onScrubStart(scrubbingState.editingProgress) }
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

enum PlayerNativeProgressStyle: Equatable {
    case standard
    case telegram
    case bottomEdgeHairline
    var usesEdgeToEdgeBottomAlignment: Bool { self == .bottomEdgeHairline }
}

nonisolated enum PlayerProgressAccessibilityFormatter {
    static func accessibilityValue(progress: Double, duration: TimeInterval?) -> String {
        let clampedProgress = progress.isFinite ? min(max(progress, 0), 1) : 0
        let percent = Int((clampedProgress * 100).rounded())
        guard let duration, duration.isFinite, duration > 0 else {
            return "\(percent)%"
        }
        let currentSeconds = max(0, Int((clampedProgress * duration).rounded()))
        let totalSeconds = max(1, Int(duration.rounded()))
        return "\(formatTimestamp(currentSeconds)) / \(formatTimestamp(totalSeconds))（\(percent)%）"
    }
    static func formatTimestamp(_ totalSeconds: Int) -> String {
        let clamped = max(0, totalSeconds)
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let seconds = clamped % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
            : String(format: "%02d:%02d", minutes, seconds)
    }
}

nonisolated enum PlayerNativeProgressTrackStylePolicy {
    static let idlePlayedOpacity: Double = 0.56
    static let editingPlayedOpacity: Double = 0.84
    static let highContrastIdlePlayedOpacity: Double = 0.86
    static let highContrastEditingPlayedOpacity: Double = 0.98
    static let compactHairlineUnplayedOpacity: Double = 0.22

    static func usesClearGlassTrack(style: PlayerNativeProgressStyle, usesCompactTrack: Bool, isEditing: Bool) -> Bool {
        switch style {
        case .bottomEdgeHairline: !usesCompactTrack || isEditing
        case .telegram: true
        case .standard: false
        }
    }

    static func unplayedTrackOpacity(style: PlayerNativeProgressStyle, usesCompactTrack: Bool, isEditing: Bool) -> Double {
        if usesClearGlassTrack(style: style, usesCompactTrack: usesCompactTrack, isEditing: isEditing) {
            return 0
        }
        return style == .bottomEdgeHairline ? compactHairlineUnplayedOpacity : 0.28
    }

    static func playedTrackOpacity(isEditing: Bool, highContrast: Bool) -> Double {
        if highContrast {
            return isEditing ? highContrastEditingPlayedOpacity : highContrastIdlePlayedOpacity
        }
        return isEditing ? editingPlayedOpacity : idlePlayedOpacity
    }

    static func drawsManualStroke(style: PlayerNativeProgressStyle, usesCompactTrack: Bool, isEditing: Bool) -> Bool {
        // Pure `.glassEffect(.clear)` renders its own optical specular rim; extra white strokes cloud the glass.
        let _ = (style, usesCompactTrack, isEditing)
        return false
    }
}

private struct PlayerNativeProgressTrackBackdrop: View, Equatable {
    let width: CGFloat
    let height: CGFloat
    let unplayedOpacity: Double
    let usesClearGlass: Bool
    let isEditing: Bool
    let drawsShadow: Bool
    var body: some View {
        Capsule()
            .fill(unplayedOpacity > 0 ? Color.white.opacity(unplayedOpacity) : Color.clear)
            .frame(width: max(0, width), height: height)
            .biliPlayerClearGlass(interactive: isEditing, in: Capsule(), isEnabled: usesClearGlass)
            .environment(\.colorScheme, .dark)
            .shadow(
                color: drawsShadow ? Color.black.opacity(isEditing ? 0.22 : 0.12) : .clear,
                radius: drawsShadow ? (isEditing ? 5 : 2) : 0,
                y: drawsShadow ? (isEditing ? 1.5 : 0.5) : 0)
    }
}

struct PlayerNativeProgressSlider: View {
    static let bottomEdgeIdleTrackHeight: CGFloat = 8.0
    static let bottomEdgeEditingTrackHeight: CGFloat = 13.0
    static let bottomEdgeLayoutHeight: CGFloat = 28.0
    static let bottomEdgeHitHeight: CGFloat = 44.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.playerScrubProgressOnlyActive) private var isExternallyScrubbing
    @Environment(\.playerProgressCompactTrack) private var usesCompactTrack
    @Environment(\.playerChapterStops) private var chapterStops
    @ObservedObject var clock: PlayerPlaybackClock
    let canSeek: Bool
    let sliderVisualScale: CGFloat
    let style: PlayerNativeProgressStyle
    let onScrubStart: (Double) -> Void
    let onScrubChanged: (Double) -> Void
    let onScrubEnded: (Double) -> Void
    let onScrubCancelled: () -> Void
    var onFineScrubScaleChanged: ((Double) -> Void)? = nil
    @State private var scrubbingState = PlayerNativeProgressScrubbingState()
    @State private var hasDeliveredScrubStart = false
    @State private var slideDetents: PlayerSlideDetents?
    private var isVisuallyEditing: Bool { scrubbingState.isEditing || isExternallyScrubbing }
    private var effectiveCanSeek: Bool { canSeek && (clock.duration ?? 0) > 0 }
    nonisolated static func clampedProgress(_ progress: Double) -> Double {
        guard progress.isFinite else { return 0 }
        return min(max(progress, 0), 1)
    }
    private var displayProgress: Double {
        Self.clampedProgress(scrubbingState.isEditing ? scrubbingState.editingProgress : clock.displayProgress)
    }
    private var trackHeight: CGFloat {
        if usesCompactTrack, style == .bottomEdgeHairline {
            return isVisuallyEditing ? 8.0 : 3.5
        }
        return Self.resolvedTrackHeight(for: style, isEditing: isVisuallyEditing, sliderVisualScale: sliderVisualScale)
    }
    private var thumbDiameter: CGFloat { 16 * min(max(sliderVisualScale / 0.82, 1), 1.15) }
    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                progressTrack(width: proxy.size.width)
                    .overlay { PlayerChapterMarks(stops: chapterStops) }
                if style == .standard {
                    Circle().fill(.white.opacity(0.96)).frame(width: thumbDiameter, height: thumbDiameter)
                        .overlay { Circle().stroke(.white, lineWidth: 0.75) }
                        .shadow(color: .black.opacity(0.34), radius: 4, y: 1.5)
                        .offset(x: Self.thumbLeadingOffset(
                                progress: displayProgress, width: proxy.size.width, thumbDiameter: thumbDiameter)
                        ).opacity(isVisuallyEditing ? 1 : 0.001).allowsHitTesting(false)
                }
                PlayerNativeProgressGestureCaptureLayer(isEnabled: effectiveCanSeek,
                    verticalHitPadding: style.usesEdgeToEdgeBottomAlignment
                        ? -max(Self.bottomEdgeHitHeight - Self.bottomEdgeLayoutHeight - 2, 0) : -8,
                    bottomHitPaddingOverride: style.usesEdgeToEdgeBottomAlignment ? -2 : nil,
                    usesFineScrubbing: true,
                    onScrubCancelled: {
                        let wasEditing = scrubbingState.isEditing
                        hasDeliveredScrubStart = false
                        slideDetents = nil
                        scrubbingState.reset()
                        if wasEditing { onScrubCancelled() }
                    },
                    onScrubChanged: { updateScrub(at: $0) }, onScrubEnded: { finishScrub(at: $0) },
                    onFineScrubScaleChanged: onFineScrubScaleChanged)
            }.frame(width: proxy.size.width, height: proxy.size.height)
        }.disabled(!effectiveCanSeek).onChange(of: effectiveCanSeek) { _, canSeek in
                if !canSeek {
                    hasDeliveredScrubStart = false
                    slideDetents = nil
                    if scrubbingState.isEditing { onScrubCancelled() }
                    scrubbingState.reset()
                }
            }.onDisappear {
                hasDeliveredScrubStart = false
                slideDetents = nil
            }
            .transaction { transaction in if !style.usesEdgeToEdgeBottomAlignment { transaction.animation = nil } }
            .accessibilityLabel("播放进度").accessibilityValue(
                PlayerProgressAccessibilityFormatter.accessibilityValue(
                    progress: displayProgress, duration: clock.duration))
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
    @ViewBuilder private func progressTrack(width: CGFloat) -> some View {
        let isEditing = isVisuallyEditing
        let highContrast = reduceTransparency || colorSchemeContrast == .increased
        let usesClearGlass = PlayerNativeProgressTrackStylePolicy.usesClearGlassTrack(
            style: style, usesCompactTrack: usesCompactTrack, isEditing: isEditing)
        let unplayedOpacity = PlayerNativeProgressTrackStylePolicy.unplayedTrackOpacity(
            style: style, usesCompactTrack: usesCompactTrack, isEditing: isEditing)
        let playedOpacity = PlayerNativeProgressTrackStylePolicy.playedTrackOpacity(
            isEditing: isEditing, highContrast: highContrast)
        let resolvedPlayedOpacity = (style == .standard && highContrast) ? 0.96 : playedOpacity
        let height = trackHeight
        let clamped = Self.clampedProgress(displayProgress)
        ZStack(alignment: .leading) {
            PlayerNativeProgressTrackBackdrop(
                width: width, height: height, unplayedOpacity: unplayedOpacity,
                usesClearGlass: usesClearGlass, isEditing: isEditing,
                drawsShadow: style == .bottomEdgeHairline
            )
            .equatable()
            Capsule()
                .fill(Color.white.opacity(resolvedPlayedOpacity))
                .frame(width: max(0, width * CGFloat(clamped)), height: height)
                .opacity(clamped > 0 ? 1 : 0)
                .animation(nil, value: clamped)
        }
        .frame(width: max(0, width), height: height, alignment: .leading)
        .animation(style == .bottomEdgeHairline && !reduceMotion ? .snappy(duration: 0.18) : nil, value: isEditing)
        .allowsHitTesting(false)
    }
    static func resolvedTrackHeight(for style: PlayerNativeProgressStyle, isEditing: Bool, sliderVisualScale: CGFloat
    ) -> CGFloat {
        switch style {
        case .bottomEdgeHairline: isEditing ? bottomEdgeEditingTrackHeight : bottomEdgeIdleTrackHeight
        case .telegram: isEditing ? 10 : 8
        case .standard: max(2, 2.5 * sliderVisualScale)
        }
    }
    static func thumbLeadingOffset(progress: Double, width: CGFloat, thumbDiameter: CGFloat) -> CGFloat {
        guard width > 0, thumbDiameter > 0 else { return 0 }
        let proposed = width * CGFloat(min(max(progress, 0), 1)) - thumbDiameter / 2
        return min(max(proposed, 0), max(width - thumbDiameter, 0))
    }
    private func updateScrub(at progress: Double) {
        var didBegin = false
        scrubbingState.beginScrub(at: progress, canSeek: effectiveCanSeek, onScrubStart: { startProgress in
                didBegin = true
                slideDetents = PlayerSlideDetents(origin: startProgress)
                PlayerSlideDetentHaptics.prepare()
                Haptics.light()
                onScrubStart(startProgress)
                hasDeliveredScrubStart = true
            })
        if !didBegin, hasDeliveredScrubStart, scrubbingState.shouldReportChange(at: progress, minimumDelta: 0.001) {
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
        if scrubbingState.isEditing, !hasDeliveredScrubStart { onScrubStart(scrubbingState.editingProgress) }
        hasDeliveredScrubStart = false
        slideDetents = nil
        scrubbingState.finishScrub(at: progress, canSeek: effectiveCanSeek, onScrubEnded: onScrubEnded)
        if shouldHaptic { Haptics.light() }
    }
}
