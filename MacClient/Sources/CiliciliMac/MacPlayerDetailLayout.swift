import SwiftUI

/// The shared iPad detail geometry (AdaptiveLayoutPolicy.videoDetailSplitColumnWidths)
/// expressed without UIKit size classes. Mac keeps the same 34% discussion column,
/// 320–420 point bounds and square-corner 16:9 stage before fitting the actual source.
/// One persistent surface is positioned, never reparented, when window size or
/// player fullscreen changes. This file is UI-only; engine and session stay in WindowState.
enum MacPlayerDetailTab: String, CaseIterable {
    case overview = "简介"
    case comments = "评论"
}

struct MacPlayerDetailGeometry: Equatable {
    let player: CGRect
    let overview: CGRect
    let comments: CGRect
    let split: Bool

    static let spacing: CGFloat = 16
    static let toolbarHeight: CGFloat = 102

    static func resolve(size: CGSize, fullscreen: Bool, tab: MacPlayerDetailTab) -> Self {
        let width = max(size.width, 0), height = max(size.height, 0)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        if fullscreen { return Self(player: bounds, overview: .zero, comments: .zero, split: false) }

        let split = width >= 700 && height >= 460 && width > height
        let right = split ? min(max((width * 0.34).rounded(), 320), 420) : 0
        let left = max(width - (split ? right + spacing : 0), 0)
        // A fixed 16:9 stage + transport, capped to keep the information region
        // visible at minimum desktop window height. The source itself stays aspect-fit.
        let playerHeight = min(left * 9 / 16 + toolbarHeight,
            max(height - min(160, height * 0.33) - spacing, 0))
        let player = CGRect(x: 0, y: 0, width: left, height: playerHeight)
        let below = CGRect(x: 0, y: player.maxY + spacing, width: left,
            height: max(height - player.maxY - spacing, 0))
        if split {
            return Self(player: player, overview: below,
                comments: CGRect(x: left + spacing, y: 0, width: right, height: height), split: true)
        }
        return Self(player: player, overview: tab == .overview ? below : .zero,
            comments: tab == .comments ? below : .zero, split: false)
    }
}

enum MacPlayerChromeMetrics {
    // Match the compact landscape iPad row: 36-point visible control,
    // padded to a 44-point target, with the progress bar above it.
    static let controlHeight: CGFloat = 36
    static let hitTarget: CGFloat = 44
    static let iconSize: CGFloat = 15
    static let spacing: CGFloat = 8
    static let cornerRadius: CGFloat = 12
    static let cardHeight: CGFloat = 78
}

struct MacPlayerDetailLayout<Player: View, Overview: View, Comments: View>: View {
    let fullscreen: Bool
    let tab: MacPlayerDetailTab
    @ViewBuilder let player: (Bool) -> Player
    @ViewBuilder let overview: (Bool) -> Overview
    @ViewBuilder let comments: (Bool) -> Comments

    var body: some View {
        GeometryReader { proxy in
            let geometry = MacPlayerDetailGeometry.resolve(size: proxy.size, fullscreen: fullscreen, tab: tab)
            ZStack(alignment: .topLeading) {
                player(fullscreen)
                    .frame(width: geometry.player.width, height: geometry.player.height)
                    .position(x: geometry.player.midX, y: geometry.player.midY)
                    .zIndex(2)
                pane(overview(geometry.split), in: geometry.overview)
                pane(comments(geometry.split), in: geometry.comments)
                if geometry.split {
                    Divider()
                        .frame(height: proxy.size.height)
                        .position(x: geometry.comments.minX - MacPlayerDetailGeometry.spacing / 2,
                            y: proxy.size.height / 2)
                        .allowsHitTesting(false)
                }
            }.clipped()
        }
    }

    private func pane<Content: View>(_ content: Content, in rect: CGRect) -> some View {
        content.frame(width: rect.width, height: rect.height)
            .clipped()
            .position(x: rect.midX, y: rect.midY)
            .opacity(rect.isEmpty ? 0 : 1)
            .allowsHitTesting(!rect.isEmpty)
            .accessibilityHidden(rect.isEmpty)
    }
}

struct MacPlayerGlassIcon: View {
    let symbol, title: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: MacPlayerChromeMetrics.iconSize, weight: .medium))
                .frame(width: MacPlayerChromeMetrics.controlHeight, height: MacPlayerChromeMetrics.controlHeight)
                .contentShape(Circle())
        }
        .modifier(DesktopGlassControls())
        .frame(minWidth: MacPlayerChromeMetrics.hitTarget, minHeight: MacPlayerChromeMetrics.hitTarget)
        .accessibilityLabel(title)
        .help(title)
    }
}
