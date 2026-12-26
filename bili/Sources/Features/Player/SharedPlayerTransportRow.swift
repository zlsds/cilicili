import SwiftUI

extension EnvironmentValues {
    /// Actual mobile embedded player canvas minus its outer edge insets.
    /// Fullscreen and the existing desktop adapter keep their own layout.
    @Entry var playerTransportContentWidth: CGFloat? = nil
}

/// Composition extracted from PlayerNativeControlButtonRow. Keep each native player's
/// command bindings and hit testing, but never fork the control layout by platform.
struct SharedPlayerTransportRow<Leading: View, Trailing: View, Center: View>: View {
    let spacing, height: CGFloat
    var yieldsWidth = false
    var usesContainerWidth = false
    @Environment(\.playerTransportContentWidth) private var transportContentWidth
    var gapAccessory: AnyView? = nil
    var gapAccessoryMinimumWidth: CGFloat = 0
    var onGapWidthChanged: ((CGFloat) -> Void)? = nil
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let trailing: () -> Trailing
    @ViewBuilder let center: () -> Center

    private var row: some View {
        ZStack {
            HStack(spacing: spacing) {
                leading()
                Spacer(minLength: 0).layoutPriority(yieldsWidth ? -2 : 0)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
                        onGapWidthChanged?($0)
                    }
                    .overlay {
                        if let gapAccessory {
                            GeometryReader { proxy in
                                if proxy.size.width >= gapAccessoryMinimumWidth {
                                    gapAccessory.frame(width: proxy.size.width, height: proxy.size.height)
                                }
                            }
                        }
                    }
                trailing()
            }.frame(width: usesContainerWidth ? transportContentWidth : nil)
            center()
        }.frame(maxWidth: .infinity).frame(height: height)
    }
    var body: some View {
        if usesContainerWidth, let transportContentWidth {
            // The actual parent canvas width is supplied before glass performs
            // its own measurement. Fix the HStack itself to that width so its
            // existing measured Spacer separates the two real action groups.
            row.frame(width: transportContentWidth, height: height)
        } else if usesContainerWidth {
            // Desktop retains its existing adapter behavior.
            GeometryReader { proxy in
                row.frame(width: max(0, proxy.size.width), height: height)
            }.frame(height: height)
        } else {
            row
        }
    }
}

/// Replaces the bottom-right fullscreen button, e.g. the portrait player's rotate button for landscape videos.
struct PlayerFullscreenToggleOverride {
    let systemName, accessibilityLabel, accessibilityIdentifier: String
    let action: () -> Void
}


struct SharedVideoTransportControls<Leading: View, Trailing: View, Center: View>: View {
    let metrics: PlayerNativeControlMetrics
    let spacing: CGFloat
    var yieldsWidth = false
    var gapAccessory: AnyView? = nil
    var gapAccessoryMinimumWidth: CGFloat = 0
    var onGapWidthChanged: ((CGFloat) -> Void)? = nil
    let isPlaying, showsPlay, allowsPlay, isFullscreen, showsFullscreen: Bool
    var fullscreenOverride: PlayerFullscreenToggleOverride? = nil
    let togglePlay, toggleFullscreen: () -> Void
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let trailing: () -> Trailing
    @ViewBuilder let center: () -> Center
    var body: some View {
        SharedPlayerTransportRow(spacing: spacing, height: metrics.controlHeight, yieldsWidth: yieldsWidth,
            usesContainerWidth: metrics.alignsWideEmbeddedTransportToContainer, gapAccessory: gapAccessory, gapAccessoryMinimumWidth: gapAccessoryMinimumWidth,
            onGapWidthChanged: onGapWidthChanged) {
            if showsPlay {
                PlayerNativeGlassIconButton(systemName: isPlaying ? "pause.fill" : "play.fill",
                    accessibilityLabel: isPlaying ? "暂停" : "播放", accessibilityIdentifier: "ui.player.playback.toggle",
                    usesSymbolReplaceTransition: true, metrics: metrics, action: togglePlay).disabled(!allowsPlay)
            }
            leading()
        } trailing: {
            trailing()
            if showsFullscreen {
                PlayerNativeGlassIconButton(systemName: fullscreenOverride?.systemName ?? (isFullscreen
                        ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"),
                    accessibilityLabel: fullscreenOverride?.accessibilityLabel ?? (isFullscreen ? "退出全屏" : "全屏"),
                    accessibilityIdentifier: fullscreenOverride?.accessibilityIdentifier ?? "ui.player.fullscreen.toggle",
                    metrics: metrics, action: fullscreenOverride?.action ?? toggleFullscreen)
            }
        } center: { center() }
    }
}

struct SharedPlayerEdgeTimeLabel: View {
    let text: String
    let current, emphasized: Bool
    let metrics: PlayerNativeControlMetrics
    var body: some View {
        Text(text).font(metrics.timeFont.weight(emphasized ? .semibold : .medium))
            .foregroundStyle(Color.white.opacity(emphasized ? 1.0 : 0.88))
            .shadow(color: .black.opacity(0.45), radius: 2, y: 1).lineLimit(1).fixedSize(horizontal: true,
                vertical: false)
            .allowsHitTesting(false).accessibilityLabel(current ? "当前时间 \(text)" : "总时长 \(text)")
    }
}
