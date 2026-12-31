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
    // Ordinary embedded video and wide landscape fullscreen use the same
    // explicit edge-row layout. Historical field names remain stable for the
    // existing desktop adapter and regression fixtures.
    var alignsEmbeddedTransportToContainer = false
    /// Explicit player canvas width after the host's outer insets.
    var embeddedTransportContentWidth: CGFloat? = nil
    var maxTransportChromeWidth: CGFloat? {
        alignsEmbeddedTransportToContainer ? nil : maxChromeWidth
    }
    nonisolated static func shouldAlignWideLandscapeFullscreen(containerWidth: CGFloat,
        isLandscapeFullscreen: Bool, isRegularWidth: Bool, isPad: Bool,
        isPortraitFullscreen: Bool = false) -> Bool {
        guard (isLandscapeFullscreen || isPortraitFullscreen), isRegularWidth || isPad else { return false }
        // A transient invalid/zero canvas keeps the explicit-width path; the
        // shared row waits for real geometry rather than flashing centered.
        return !containerWidth.isFinite || containerWidth <= 0 || containerWidth >= 560
    }
    /// A missing/zero canvas measurement must not fall back to a centered row.
    /// Compact phone fullscreen, portrait feed, listen mode and live (unless explicitly opted in) retain
    /// their existing chrome; wide regular landscape restores the 1087 design.
    nonisolated mutating func configureEmbeddedTransport(containerWidth: CGFloat, leadingPad: CGFloat,
        trailingPad: CGFloat, isPresentedFullscreen: Bool, isAudioOnly: Bool = false,
        isPortraitFeed: Bool = false, isLive: Bool = false, alignsWideLandscapeFullscreen: Bool = false,
        alignsEmbeddedLiveTransport: Bool = false) {
        alignsEmbeddedTransportToContainer = (!isPresentedFullscreen || alignsWideLandscapeFullscreen)
            && !isAudioOnly && !isPortraitFeed && (!isLive || (alignsEmbeddedLiveTransport && !isPresentedFullscreen))
        embeddedTransportContentWidth = nil
        guard alignsEmbeddedTransportToContainer, containerWidth.isFinite,
            leadingPad.isFinite, trailingPad.isFinite, leadingPad >= 0, trailingPad >= 0,
            containerWidth > leadingPad + trailingPad else { return }
        embeddedTransportContentWidth = containerWidth - leadingPad - trailingPad
    }
    static let portrait = PlayerNativeControlMetrics(
        controlHeight: 34, progressControlHeight: 26, sliderVisualScale: 0.90, iconSize: 15,
        timeFont: .caption.monospacedDigit(), stackSpacing: 6, groupSpacing: 12, controlSpacing: 10, timeLabelWidth: 108,
        qualityButtonMaxWidth: 112, qualityHorizontalPadding: 9)
    static let livePortrait = PlayerNativeControlMetrics(
        controlHeight: 36, progressControlHeight: 26, sliderVisualScale: 0.90, iconSize: 15,
        timeFont: .caption.monospacedDigit(), stackSpacing: 7, groupSpacing: 12, controlSpacing: 8, timeLabelWidth: 104,
        qualityButtonMaxWidth: 112, qualityHorizontalPadding: 9)
    static let landscape = PlayerNativeControlMetrics(
        controlHeight: 44, progressControlHeight: 28, sliderVisualScale: 0.96, iconSize: 17,
        timeFont: .caption.monospacedDigit(), stackSpacing: 8, groupSpacing: 14, controlSpacing: 10, timeLabelWidth: 96,
        qualityButtonMaxWidth: 112, qualityHorizontalPadding: 11, horizontalEdgeInset: 28)
    private static let mediumFullscreenFallback = PlayerNativeControlMetrics(
        controlHeight: 38, progressControlHeight: 28, sliderVisualScale: 0.94, iconSize: 16,
        timeFont: .caption.monospacedDigit(), stackSpacing: 8, groupSpacing: 14, controlSpacing: 8, timeLabelWidth: 112,
        qualityButtonMaxWidth: 104, qualityHorizontalPadding: 10)
    #if os(macOS)
    static let desktop = PlayerNativeControlMetrics(
        controlHeight: 36, progressControlHeight: 28, sliderVisualScale: 0.96, iconSize: 15,
        timeFont: .caption.monospacedDigit(), stackSpacing: 8, groupSpacing: 10, controlSpacing: 6,
        timeLabelWidth: 96, qualityButtonMaxWidth: 112, qualityHorizontalPadding: 9, horizontalEdgeInset: 20)
    nonisolated static func adaptiveDesktop(for containerSize: CGSize, isFullscreen: Bool) -> Self {
        let inset: CGFloat = containerSize.width >= 960 ? 32 : containerSize.width >= 840 ? 28 : 20
        var metrics = adaptiveCore(for: containerSize, verticalCompact: false, adaptiveInset: inset,
            isFullscreen: isFullscreen, isLandscapeFullscreen: isFullscreen && containerSize.width >= containerSize.height,
            isLive: false)
        // Subtract the exact outer BrowserWindow transport inset.
        let transportInset = min(metrics.horizontalEdgeInset, 20)
        metrics.configureEmbeddedTransport(containerWidth: containerSize.width,
            leadingPad: transportInset, trailingPad: transportInset, isPresentedFullscreen: isFullscreen)
        return metrics
    }
    #else
    nonisolated static func adaptive(for containerSize: CGSize, horizontalSizeClass: UserInterfaceSizeClass? = nil,
        verticalSizeClass: UserInterfaceSizeClass? = nil, isFullscreen: Bool = false,
        isLandscapeFullscreen: Bool = false, isLive: Bool = false) -> PlayerNativeControlMetrics {
        let height = containerSize.height > 0 ? containerSize.height : 900
        let inset = containerSize.width > 0 ? AdaptiveLayoutPolicy.horizontalInset(
            for: containerSize.width, horizontalSizeClass: horizontalSizeClass, containerHeight: height,
            adaptiveEnabled: true) : 20
        return adaptiveCore(for: containerSize, verticalCompact: verticalSizeClass == .compact,
            adaptiveInset: inset, isFullscreen: isFullscreen, isLandscapeFullscreen: isLandscapeFullscreen, isLive: isLive)
    }
    #endif
    private nonisolated static func adaptiveCore(for containerSize: CGSize, verticalCompact: Bool,
        adaptiveInset: CGFloat, isFullscreen: Bool, isLandscapeFullscreen: Bool, isLive: Bool) -> Self {
        let width = containerSize.width
        guard width > 0 else {
            if isLandscapeFullscreen || verticalCompact { return .landscape }
            if isLive { return .livePortrait }
            return isFullscreen ? .mediumFullscreenFallback : .portrait
        }
        if (width >= 1120 && (isFullscreen || isLandscapeFullscreen)) || (!isFullscreen && width >= 960) {
            return PlayerNativeControlMetrics(
                controlHeight: PlayerFullscreenChromeMetricsPolicy.unifiedControlHeight,
                progressControlHeight: 30, sliderVisualScale: 1.0,
                iconSize: isLandscapeFullscreen && !isLive ? PlayerFullscreenChromeMetricsPolicy.unifiedIconSize : 18,
                timeFont: .footnote.monospacedDigit(), stackSpacing: 10, groupSpacing: 12, controlSpacing: 8,
                timeLabelWidth: 104, qualityButtonMaxWidth: 96, qualityHorizontalPadding: 10,
                horizontalEdgeInset: max(adaptiveInset, 32))
        }
        if isLandscapeFullscreen || verticalCompact {
            let usesUnifiedFullscreen = isLandscapeFullscreen && !isLive
            return PlayerNativeControlMetrics(
                controlHeight: usesUnifiedFullscreen ? PlayerFullscreenChromeMetricsPolicy.unifiedControlHeight : 40,
                progressControlHeight: 28, sliderVisualScale: 0.96,
                iconSize: PlayerFullscreenChromeMetricsPolicy.unifiedIconSize,
                timeFont: .caption.monospacedDigit(), stackSpacing: 8, groupSpacing: 10, controlSpacing: 8,
                timeLabelWidth: 96, qualityButtonMaxWidth: 96, qualityHorizontalPadding: 9,
                horizontalEdgeInset: width >= 840 ? 28 : max(adaptiveInset, 20))
        }
        if isFullscreen || width >= 560 {
            return PlayerNativeControlMetrics(
                controlHeight: 38, progressControlHeight: 28, sliderVisualScale: 0.94, iconSize: 16,
                timeFont: .caption.monospacedDigit(), stackSpacing: 8, groupSpacing: 14, controlSpacing: 8,
                timeLabelWidth: 112, qualityButtonMaxWidth: 104, qualityHorizontalPadding: 10,
                horizontalEdgeInset: adaptiveInset)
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
            horizontalEdgeInset: horizontalEdgeInset, maxChromeWidth: maxChromeWidth,
            alignsEmbeddedTransportToContainer: alignsEmbeddedTransportToContainer,
            embeddedTransportContentWidth: embeddedTransportContentWidth)
    }
}

struct PlayerNativeGlassIconButton: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let systemName, accessibilityLabel: String
    var assetImageName: String? = nil
    var accessibilityIdentifier: String? = nil
    var usesSymbolReplaceTransition = false
#if os(macOS)
    // Non-video feed/comment refresh controls retain their established
    // regular glass instead of inheriting the player-overlay recipe.
    var usesRegularGlassOnMac = false
#endif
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
        let styled = glassStyle(btn).accessibilityLabel(accessibilityLabel)
        if let accessibilityIdentifier { styled.accessibilityIdentifier(accessibilityIdentifier) } else { styled }
    }

    @ViewBuilder private func glassStyle<Content: View>(_ content: Content) -> some View {
#if os(macOS)
        if usesRegularGlassOnMac {
            content.modifier(SharedMacPlayerRegularGlassCircle(metrics: metrics))
        } else {
            content.biliPlayerCompactGlassCircle(metrics: metrics)
        }
#else
        content.biliPlayerCompactGlassCircle(metrics: metrics)
#endif
    }
}

// The pre-migration Mac regular-glass circle; intentionally only selected by
// non-video actions whose context is not the clear player overlay.
#if os(macOS)
private struct SharedMacPlayerRegularGlassCircle: ViewModifier {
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


extension View {
    @ViewBuilder func biliPlayerCompactGlassCircle(metrics: PlayerNativeControlMetrics, isEnabled: Bool = true)
        -> some View {
        buttonStyle(.plain).contentShape(Circle())
            .biliPlayerClearGlass(interactive: true, in: Circle(), isEnabled: isEnabled)
            .biliPlayerExpandedHitTarget(metrics: metrics)
    }
    @ViewBuilder func biliPlayerCompactGlassCapsule(metrics: PlayerNativeControlMetrics, isEnabled: Bool = true)
        -> some View {
        buttonStyle(.plain).contentShape(Capsule())
            .biliPlayerClearGlass(interactive: true, in: Capsule(), isEnabled: isEnabled)
            .biliPlayerExpandedHitTarget(metrics: metrics)
    }
    @ViewBuilder func biliPlayerClearGlass<S: Shape>(interactive: Bool, in shape: S, isEnabled: Bool = true)
        -> some View {
        if isEnabled { modifier(BiliPlayerClearGlassModifier(interactive: interactive, shape: shape, addsDimmingBacking: false)) } else { self }
    }
    @ViewBuilder func biliPlayerLegibleClearGlass<S: Shape>(interactive: Bool, in shape: S, isEnabled: Bool = true)
        -> some View {
        if isEnabled { modifier(BiliPlayerClearGlassModifier(interactive: interactive, shape: shape, addsDimmingBacking: true)) } else { self }
    }
    func biliPlayerExpandedHitTarget(horizontal: CGFloat = 4, vertical: CGFloat = 8) -> some View {
        padding(.horizontal, horizontal).padding(.vertical, vertical).contentShape(Rectangle())
            .padding(.horizontal, -horizontal).padding(.vertical, -vertical)
    }
    @ViewBuilder func biliPlayerExpandedHitTarget(metrics: PlayerNativeControlMetrics) -> some View {
        let verticalInset = max((44 - metrics.controlHeight) / 2, 0)
        let horizontalInset = min(verticalInset, max(metrics.controlSpacing / 2, 0))
        if verticalInset == 0 && horizontalInset == 0 {
            self
        } else {
            biliPlayerExpandedHitTarget(horizontal: horizontalInset, vertical: verticalInset)
        }
    }
    func biliPlayerShadowedOverlayText(shadowOpacity: Double = 0.45) -> some View {
        foregroundStyle(.white.opacity(0.98))
            .shadow(color: .black.opacity(shadowOpacity), radius: 3, y: 1)
    }
}

nonisolated enum PlayerClearGlassLegibilityPolicy {
    /// Apple HIG `liquid-glass.md › Which variant`: 35% dark dimming layer behind clear glass over bright media.
    static let dimmingBackingOpacity: Double = 0.35
    static let reducedTransparencyBackingOpacity: Double = 0.82
    static let reducedTransparencyBorderOpacity: Double = 0.36
}

private struct BiliPlayerClearGlassModifier<GlassShape: Shape>: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
#if os(iOS)
    @Environment(\.liquidGlassStylePreference) private var liquidGlassStylePreference
#endif
    private var prefersOpaqueGlass: Bool {
#if os(iOS)
        liquidGlassStylePreference == .opaqueHighContrast
#else
        false
#endif
    }
    let interactive: Bool
    let shape: GlassShape
    var addsDimmingBacking = false
    @ViewBuilder func body(content: Content) -> some View {
        if prefersOpaqueGlass || reduceTransparency || colorSchemeContrast == .increased {
            content.background(
                Color.black.opacity(PlayerClearGlassLegibilityPolicy.reducedTransparencyBackingOpacity), in: shape
            ).overlay {
                shape.stroke(
                    Color.white.opacity(PlayerClearGlassLegibilityPolicy.reducedTransparencyBorderOpacity),
                    lineWidth: 0.75)
            }
        } else if #available(macOS 26, iOS 26, *) {
            if addsDimmingBacking {
                content
                    .background(Color.black.opacity(PlayerClearGlassLegibilityPolicy.dimmingBackingOpacity), in: shape)
                    .glassEffect(.clear.interactive(interactive), in: shape)
            } else {
                content.glassEffect(.clear.interactive(interactive), in: shape)
            }
        } else {
            content.background(.regularMaterial, in: shape)
                .overlay { shape.stroke(.white.opacity(0.24), lineWidth: 0.75) }
        }
    }
}

nonisolated enum PlayerFullscreenChromeMetricsPolicy {
    static let unifiedControlHeight: CGFloat = 44
    static let unifiedIconSize: CGFloat = 17
    static func topBarControlHeight(metrics: PlayerNativeControlMetrics, isFullscreen: Bool) -> CGFloat {
        isFullscreen ? metrics.controlHeight : max(metrics.controlHeight - 4, 32)
    }
    static func topBarIconSize(
        diameter: CGFloat, metrics: PlayerNativeControlMetrics, usesIndependentGlass: Bool
    ) -> CGFloat {
        if usesIndependentGlass { return metrics.iconSize }
        return min(max((diameter * 0.41).rounded(.toNearestOrEven), 13), max(metrics.iconSize, 14))
    }
}

/// The iPad wide/immersive top row. Platform callers supply real navigation and
/// available actions; unsupported controls are not rendered.
struct PlayerNativeTopBar<Leading: View, Trailing: View>: View {
    let title: String
    let metrics: PlayerNativeControlMetrics
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let trailing: () -> Trailing
    var body: some View {
        HStack(spacing: 10) {
            leading()
            if !title.isEmpty {
                Text(title).font(.subheadline.weight(.semibold))
                    .biliPlayerShadowedOverlayText(shadowOpacity: 0.45)
                    .lineLimit(1).truncationMode(.tail).allowsHitTesting(false)
            }
            Spacer(minLength: 8)
            trailing()
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .biliLiquidGlassForeground(shadowOpacity: 0.20)
    }
}

struct PlayerNativeNavigationGlyph: View {
    let symbol: String
    let diameter: CGFloat
    let iconSize: CGFloat
    var horizontalOffset: CGFloat = 0
    var body: some View {
        Image(systemName: symbol).font(.system(size: iconSize, weight: .semibold))
            .foregroundStyle(.white).offset(x: horizontalOffset)
            .frame(width: diameter, height: diameter).fixedSize().contentShape(Circle())
    }
}

nonisolated enum PlayerNativeSelectorPresentation {
    static func fontSize(iconSize: CGFloat) -> CGFloat { max(iconSize - 2, 12) }
    static func speedTitle(rate: Double) -> String {
        rate == 1 ? "倍速" : "\(rate.formatted(.number.precision(.fractionLength(0...2))))x"
    }
}

/// Shared original iPad selector surface. UIKit menus on mobile and native
/// desktop popovers remain platform actions; the pill's geometry/glass is one.
struct PlayerNativeSelectorPill<Content: View>: View {
    let metrics: PlayerNativeControlMetrics
    var standalone = true
    @ViewBuilder let content: () -> Content
    var body: some View {
        let button = content().fixedSize(horizontal: true, vertical: false).frame(height: metrics.controlHeight)
        if standalone {
            button.biliPlayerClearGlass(interactive: true, in: Capsule()).biliPlayerExpandedHitTarget(metrics: metrics)
        } else { button }
    }
}
