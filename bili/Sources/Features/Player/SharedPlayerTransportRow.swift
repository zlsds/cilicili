import SwiftUI

/// The actual action groups are independently measured and placed at the
/// container edges. An optional chapter chip yields width before the fixed
/// right group; the middle region remains available for the existing undo pill.
nonisolated struct PlayerEmbeddedTransportPlacement: Equatable {
    let leadingWidth, trailingWidth, gapLeading, gapWidth, trailingLeading: CGFloat
    static func resolve(width: CGFloat, leadingIdeal: CGFloat, trailingIdeal: CGFloat,
        minimumLeading: CGFloat, spacing: CGFloat) -> Self {
        let width = max(0, width)
        // The play target can be drawn at 32pt but still owns a 44pt hit region.
        let leadingIdeal = leadingIdeal > 0 ? max(leadingIdeal, minimumLeading) : 0
        let trailingIdeal = max(0, trailingIdeal)
        let gapMinimum = leadingIdeal > 0 && trailingIdeal > 0 ? min(max(0, spacing), width) : 0
        let available = max(0, width - gapMinimum)
        let minimumLeading = min(max(0, minimumLeading), leadingIdeal, available)
        let trailing = min(trailingIdeal, max(0, available - minimumLeading))
        let leading = min(leadingIdeal, max(0, available - trailing))
        let free = max(0, width - leading - trailing)
        let gapPadding = min(max(0, spacing), free / 2)
        return .init(leadingWidth: leading, trailingWidth: trailing,
            gapLeading: leading + gapPadding, gapWidth: max(0, free - 2 * gapPadding),
            trailingLeading: width - trailing)
    }
}

private struct PlayerEmbeddedTransportEdgeLayout: Layout {
    let width, height, spacing: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: width, height: height)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let intrinsic = ProposedViewSize(width: nil, height: height)
        let leadingIdeal = subviews[0].sizeThatFits(intrinsic).width
        let trailingIdeal = subviews[2].sizeThatFits(intrinsic).width
        let placement = PlayerEmbeddedTransportPlacement.resolve(width: bounds.width,
            leadingIdeal: leadingIdeal, trailingIdeal: trailingIdeal,
            minimumLeading: max(44, height), spacing: spacing)
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
            proposal: ProposedViewSize(width: placement.leadingWidth, height: height))
        subviews[1].place(at: CGPoint(x: bounds.minX + placement.gapLeading, y: bounds.midY), anchor: .leading,
            proposal: ProposedViewSize(width: placement.gapWidth, height: height))
        subviews[2].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing,
            proposal: ProposedViewSize(width: placement.trailingWidth, height: height))
    }
}

/// Composition extracted from PlayerNativeControlButtonRow. Keep each native player's
/// command bindings and hit testing, but never fork the control layout by platform.
struct SharedPlayerTransportRow<Leading: View, Trailing: View, Center: View>: View {
    let spacing, height: CGFloat
    var yieldsWidth = false
    var usesContainerWidth = false
    var explicitContainerWidth: CGFloat? = nil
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
            }
            center()
        }.frame(maxWidth: .infinity).frame(height: height)
    }
    private var trailingGroup: some View {
        HStack(spacing: spacing) { trailing() }
    }

    private var embeddedTrailing: some View {
        let touchHeight = max(44, height)
        let hitHalo = (touchHeight - height) / 2
        return ViewThatFits(in: .horizontal) {
            // The custom edge Layout first measures this natural-width candidate.
            trailingGroup.fixedSize(horizontal: true, vertical: false)
                .frame(height: touchHeight)
            // If the allocated right-hand slot is narrower, retain every action
            // in a native accessible scrolling viewport rather than overlapping
            // the independent play target. Start at the trailing fullscreen action.
            ScrollView(.horizontal) {
                trailingGroup.fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, hitHalo)
                    .frame(height: touchHeight)
            }
            .defaultScrollAnchor(.trailing)
            .frame(height: touchHeight)
            .clipped()
            .contentShape(Rectangle())
        }
        .frame(height: touchHeight)
        .padding(.vertical, -hitHalo)
    }

    var body: some View {
        if usesContainerWidth {
            if let explicitContainerWidth {
                ZStack {
                    PlayerEmbeddedTransportEdgeLayout(width: explicitContainerWidth, height: height, spacing: spacing) {
                        HStack(spacing: spacing) { leading() }
                            // Report the allocated proposal even when the native glass
                            // accessory has a larger intrinsic width. Its own scroll
                            // viewport clips overflow; the fixed right controls keep
                            // their measured width and independent interaction region.
                            .frame(minWidth: yieldsWidth ? 0 : nil,
                                maxWidth: yieldsWidth ? .infinity : nil, alignment: .leading)
                        Color.clear
                            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { onGapWidthChanged?($0) }
                            .overlay {
                                if let gapAccessory {
                                    GeometryReader { proxy in
                                        if proxy.size.width >= gapAccessoryMinimumWidth {
                                            gapAccessory.frame(width: proxy.size.width, height: proxy.size.height)
                                        }
                                    }
                                }
                            }
                        embeddedTrailing
                    }
                    center()
                }.frame(width: explicitContainerWidth, height: height)
            } else {
                // The host's next valid canvas layout supplies the width.
                // Never display an intrinsically centered row during reactivation.
                Color.clear.frame(height: height).allowsHitTesting(false).accessibilityHidden(true)
            }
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
    @Environment(\.playerShelfHidesOtherTransportActions) private var shelfHidesOtherActions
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
            usesContainerWidth: metrics.alignsEmbeddedTransportToContainer,
            explicitContainerWidth: metrics.embeddedTransportContentWidth,
            gapAccessory: gapAccessory, gapAccessoryMinimumWidth: gapAccessoryMinimumWidth,
            onGapWidthChanged: onGapWidthChanged) {
            if showsPlay {
                PlayerNativeGlassIconButton(systemName: isPlaying ? "pause.fill" : "play.fill",
                    accessibilityLabel: isPlaying ? "暂停" : "播放", accessibilityIdentifier: "ui.player.playback.toggle",
                    usesSymbolReplaceTransition: true, metrics: metrics, action: togglePlay).disabled(!allowsPlay)
                    .opacity(shelfHidesOtherActions ? 0 : 1).allowsHitTesting(!shelfHidesOtherActions).accessibilityHidden(shelfHidesOtherActions)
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
                    .opacity(shelfHidesOtherActions ? 0 : 1).allowsHitTesting(!shelfHidesOtherActions).accessibilityHidden(shelfHidesOtherActions)
            }
        } center: { center().opacity(shelfHidesOtherActions ? 0 : 1).allowsHitTesting(!shelfHidesOtherActions).accessibilityHidden(shelfHidesOtherActions) }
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
