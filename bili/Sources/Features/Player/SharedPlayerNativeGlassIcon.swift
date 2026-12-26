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
    #if os(macOS)
    static let desktop = PlayerNativeControlMetrics(
        controlHeight: 36, progressControlHeight: 28, sliderVisualScale: 0.96, iconSize: 15,
        timeFont: .caption.monospacedDigit(), stackSpacing: 8, groupSpacing: 10, controlSpacing: 6,
        timeLabelWidth: 96, qualityButtonMaxWidth: 112, qualityHorizontalPadding: 9, horizontalEdgeInset: 20, maxChromeWidth: 960)
    #else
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
    #endif
    func sized(controlHeight: CGFloat, iconSize: CGFloat) -> PlayerNativeControlMetrics {
        PlayerNativeControlMetrics(controlHeight: controlHeight, progressControlHeight: progressControlHeight,
            sliderVisualScale: sliderVisualScale, iconSize: iconSize, timeFont: timeFont, stackSpacing: stackSpacing,
            groupSpacing: groupSpacing, controlSpacing: controlSpacing, timeLabelWidth: timeLabelWidth,
            qualityButtonMaxWidth: qualityButtonMaxWidth, qualityHorizontalPadding: qualityHorizontalPadding,
            horizontalEdgeInset: horizontalEdgeInset, maxChromeWidth: maxChromeWidth)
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


#if os(macOS)
private extension View {
    func biliPlayerCompactGlassCircle(metrics: PlayerNativeControlMetrics) -> some View {
        modifier(SharedMacPlayerGlassCircle(metrics: metrics))
    }
}
private struct SharedMacPlayerGlassCircle: ViewModifier {
    let metrics: PlayerNativeControlMetrics
    @Environment(\.accessibilityReduceTransparency) private var reducedTransparency
    func body(content: Content) -> some View {
        content.buttonStyle(.plain)
            .background {
                if #available(macOS 26, *), !reducedTransparency {
                    Circle().fill(.clear).glassEffect(.regular.interactive(), in: Circle())
                } else {
                    Circle().fill(.regularMaterial).overlay(Circle().strokeBorder(.secondary.opacity(0.35)))
                }
            }
            .frame(width: metrics.controlHeight, height: metrics.controlHeight)
    }
}
#endif
