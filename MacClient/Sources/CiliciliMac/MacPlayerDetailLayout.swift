import SwiftUI
import Combine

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
    let back: CGRect
    let player: CGRect
    let overview: CGRect
    let comments: CGRect
    let split: Bool

    static let spacing: CGFloat = 16
    static let backRowHeight = MacPlayerChromeMetrics.rowHeight + 8

    func separatorFrame(displayScale: CGFloat) -> CGRect {
        guard split, !comments.isEmpty else { return .zero }
        let width = 1 / max(displayScale, 1)
        return CGRect(x: comments.minX - Self.spacing / 2 - width / 2,
            y: comments.minY, width: width, height: comments.height)
    }

    static func resolve(size: CGSize, fullscreen: Bool, tab: MacPlayerDetailTab) -> Self {
        let width = max(size.width, 0), height = max(size.height, 0)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        if fullscreen { return Self(back: .zero, player: bounds, overview: .zero, comments: .zero, split: false) }

        let split = width >= 700 && height >= 460 && width > height
        let right = split ? min(max((width * 0.34).rounded(), 320), 420) : 0
        let left = max(width - (split ? right + spacing : 0), 0)
        // One 16:9 stage, with the native controls overlaid on the picture.
        // The detail area stays available even at minimum window height.
        let stageTop = min(backRowHeight, height)
        let back = CGRect(x: 0, y: 0, width: MacPlayerChromeMetrics.rowHeight,
            height: min(MacPlayerChromeMetrics.rowHeight, stageTop))
        let playerHeight = min(left * 9 / 16,
            max(height - stageTop - min(160, height * 0.33) - spacing, 0))
        let player = CGRect(x: 0, y: stageTop, width: left, height: playerHeight)
        let below = CGRect(x: 0, y: player.maxY + spacing, width: left,
            height: max(height - player.maxY - spacing, 0))
        if split {
            return Self(back: back, player: player, overview: below,
                comments: CGRect(x: left + spacing, y: stageTop, width: right, height: height - stageTop), split: true)
        }
        return Self(back: back, player: player, overview: tab == .overview ? below : .zero,
            comments: tab == .comments ? below : .zero, split: false)
    }
}

enum MacPlayerChromeMetrics {
    // Desktop pointer density, matching the iPad symbol weight without
    // enclosing an already large 36-point label in another bordered button.
    static let rowHeight: CGFloat = 36
    static let iconSize: CGFloat = 15
    static let iconLabelSize: CGFloat = 18
    static let spacing: CGFloat = 6
    static let cornerRadius: CGFloat = 12
    static let overlayMaxWidth: CGFloat = 860
}

@MainActor final class MacPlayerChromeVisibility: ObservableObject {
    @Published private(set) var isVisible = true
    private var pinned = false
    private var deadline = ContinuousClock.now
    private var timer: Task<Void, Never>?

    func activity() {
        deadline = ContinuousClock.now.advanced(by: .milliseconds(2600))
        if !isVisible { isVisible = true }
        schedule()
    }

    func setPinned(_ value: Bool) {
        guard value != pinned else { return }
        pinned = value
        if pinned {
            timer?.cancel(); timer = nil
            if !isVisible { isVisible = true }
        } else {
            activity()
        }
    }

    func reset() {
        timer?.cancel(); timer = nil
        pinned = false
        if !isVisible { isVisible = true }
    }

    private func schedule() {
        guard !pinned, timer == nil else { return }
        // Pointer motion only updates a non-published deadline; one pending
        // sleeper rather than a new task or SwiftUI update for every event.
        timer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let remaining = self.map({ ContinuousClock.now.duration(to: $0.deadline) }) else { return }
                if remaining > .zero {
                    do { try await Task.sleep(for: remaining) } catch { return }
                    continue
                }
                guard let self, !self.pinned, !Task.isCancelled else { return }
                self.timer = nil
                self.isVisible = false
                return
            }
        }
    }

    deinit { timer?.cancel() }
}

struct MacPlayerDetailLayout<Player: View, Overview: View, Comments: View>: View {
    let fullscreen: Bool
    let tab: MacPlayerDetailTab
    let onBack: () -> Void
    @ViewBuilder let player: (Bool) -> Player
    @ViewBuilder let overview: (Bool) -> Overview
    @ViewBuilder let comments: (Bool) -> Comments
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        GeometryReader { proxy in
            let geometry = MacPlayerDetailGeometry.resolve(size: proxy.size, fullscreen: fullscreen, tab: tab)
            ZStack(alignment: .topLeading) {
                if !geometry.back.isEmpty {
                    MacPlayerGlassIcon(symbol: "chevron.backward", title: "返回", respectsReducedTransparency: true, action: onBack)
                        .accessibilityIdentifier("ui.mac.player.detail.back")
                        .position(x: geometry.back.midX, y: geometry.back.midY)
                        .zIndex(3)
                }
                player(fullscreen)
                    .frame(width: geometry.player.width, height: geometry.player.height)
                    .position(x: geometry.player.midX, y: geometry.player.midY)
                    .zIndex(2)
                pane(overview(geometry.split), in: geometry.overview)
                pane(comments(geometry.split), in: geometry.comments)
                if geometry.split {
                    let separator = geometry.separatorFrame(displayScale: displayScale)
                    // Divider outside HStack renders horizontally. Draw the
                    // actual physical-pixel vertical separator in this ZStack.
                    Rectangle().fill(Color(nsColor: .separatorColor))
                        .frame(width: separator.width, height: separator.height)
                        .position(x: separator.midX, y: separator.midY)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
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

struct MacPlayerNativeGlassControl: ViewModifier {
    var circle = true
    var usesCircularFallback = false
    var reduceTransparency = false

    @ViewBuilder func body(content: Content) -> some View {
        if #available(macOS 26, *), !reduceTransparency {
            if circle {
                content.controlSize(.regular).buttonStyle(.glass).buttonBorderShape(.circle)
            } else {
                content.controlSize(.regular).buttonStyle(.glass).buttonBorderShape(.capsule)
            }
        } else {
            if circle && usesCircularFallback {
                content.controlSize(.regular).buttonStyle(.bordered).buttonBorderShape(.circle)
            } else {
                content.controlSize(.regular).buttonStyle(.bordered).buttonBorderShape(.capsule)
            }
        }
    }
}

struct MacPlayerGlassIcon: View {
    let symbol, title: String
    var respectsReducedTransparency = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: MacPlayerChromeMetrics.iconSize, weight: .medium))
                .frame(width: MacPlayerChromeMetrics.iconLabelSize, height: MacPlayerChromeMetrics.iconLabelSize)
        }
        .modifier(MacPlayerNativeGlassControl(usesCircularFallback: respectsReducedTransparency,
            reduceTransparency: respectsReducedTransparency && reduceTransparency))
        .frame(width: MacPlayerChromeMetrics.rowHeight, height: MacPlayerChromeMetrics.rowHeight)
        .accessibilityLabel(title)
        .help(title)
    }
}

struct MacRefreshButton: View {
    var title = "刷新"
    let isRefreshing: Bool
    let action: () -> Void

    var body: some View {
        MacPlayerGlassIcon(symbol: "arrow.clockwise", title: title, respectsReducedTransparency: true, action: action)
            .disabled(isRefreshing)
    }
}
