import SwiftUI
import Combine
import AppKit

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
        let stageTop: CGFloat = 0 // Native toolbar owns back/title/author.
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
    static let rowHeight: CGFloat = PlayerNativeControlMetrics.desktop.controlHeight
    static let iconSize: CGFloat = PlayerNativeControlMetrics.desktop.iconSize
    static let iconLabelSize: CGFloat = 18
    static let spacing: CGFloat = PlayerNativeControlMetrics.desktop.controlSpacing
    static let cornerRadius: CGFloat = 12
    static let overlayMaxWidth: CGFloat = 860
}

@MainActor final class MacPlayerChromeVisibility: ObservableObject {
    @Published private(set) var isVisible = true
    private var pinned = false
    private var seekUndoHeld = false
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

    func setSeekUndoHold(_ value: Bool) {
        guard value != seekUndoHeld else { return }
        seekUndoHeld = value
        if value { timer?.cancel(); timer = nil; if !isVisible { isVisible = true } }
        else { activity() }
    }
    func reset() {
        timer?.cancel(); timer = nil
        pinned = false; seekUndoHeld = false
        if !isVisible { isVisible = true }
    }

    private func schedule() {
        guard !pinned, !seekUndoHeld, timer == nil else { return }
        // Pointer motion only updates a non-published deadline; one pending
        // sleeper rather than a new task or SwiftUI update for every event.
        timer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let remaining = self.map({ ContinuousClock.now.duration(to: $0.deadline) }) else { return }
                if remaining > .zero {
                    do { try await Task.sleep(for: remaining) } catch { return }
                    continue
                }
                guard let self, !self.pinned, !self.seekUndoHeld, !Task.isCancelled else { return }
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
    var navigationActivationID: UUID? = nil
    var allowsBackSwipe = false
    var onBackSwipe: () -> Void = {}
    @ViewBuilder let player: (Bool) -> Player
    @ViewBuilder let overview: (Bool) -> Overview
    @ViewBuilder let comments: (Bool) -> Comments
    @Environment(\.displayScale) private var displayScale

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
                    let separator = geometry.separatorFrame(displayScale: displayScale)
                    // Divider outside HStack renders horizontally. Draw the
                    // actual physical-pixel vertical separator in this ZStack.
                    Rectangle().fill(Color(nsColor: .separatorColor))
                        .frame(width: separator.width, height: separator.height)
                        .position(x: separator.midX, y: separator.midY)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }.clipped().background {
                MacDetailBackSwipeSurface(activationID: navigationActivationID,
                    allowsBack: allowsBackSwipe && !fullscreen, playerFrame: geometry.player,
                    onBack: onBackSwipe)
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .allowsHitTesting(false)
            }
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

/// Explicitly mark the mature P/collection rails even when their current
/// items happen to fit and AppKit reports no horizontal scrollable extent.
struct MacBackSwipeExcludedRegion: NSViewRepresentable {
    private static let markers = NSHashTable<NSView>.weakObjects()
    final class MarkerView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    func makeNSView(context: Context) -> MarkerView {
        let view = MarkerView(frame: .zero)
        Self.markers.add(view)
        return view
    }
    func updateNSView(_ view: MarkerView, context: Context) {}
    static func dismantleNSView(_ view: MarkerView, coordinator: ()) { markers.remove(view) }
    static func contains(window: NSWindow, windowPoint: CGPoint) -> Bool {
        markers.allObjects.contains { view in
            guard view.window === window, !view.isHiddenOrHasHiddenAncestor, view.alphaValue > 0.01 else { return false }
            return view.visibleRect.contains(view.convert(windowPoint, from: nil))
        }
    }
}

/// Window-local monitor delegates only a confirmed, outside-player horizontal
/// back gesture to AppKit's fluid swipe tracker. It never fabricates forward
/// history, intercepts vertical scrolling, or steals a horizontal media scroller.
private struct MacDetailBackSwipeSurface: NSViewRepresentable {
    let activationID: UUID?
    let allowsBack: Bool
    let playerFrame: CGRect
    let onBack: () -> Void

    func makeNSView(context: Context) -> MonitorView { MonitorView(frame: .zero) }
    func updateNSView(_ view: MonitorView, context: Context) {
        view.configure(activationID: activationID, allowsBack: allowsBack, playerFrame: playerFrame, onBack: onBack)
    }
    static func dismantleNSView(_ view: MonitorView, coordinator: ()) { view.stopMonitoring() }

    @MainActor final class MonitorView: NSView {
        private var monitor: Any?
        private var gate = MacDetailBackSwipeGate()
        private var ticket: UUID?
        private var activationID: UUID?
        private var allowsBack = false
        private var playerFrame = CGRect.zero
        private var onBack: () -> Void = {}

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                // AppKit delivers local monitors on the main thread. Return
                // only a Sendable decision across the isolation assertion.
                let consumed = MainActor.assumeIsolated { self?.handle(event) ?? false }
                return consumed ? nil : event
            }
        }
        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil; ticket = nil; gate.reset()
        }
        func configure(activationID: UUID?, allowsBack: Bool, playerFrame: CGRect, onBack: @escaping () -> Void) {
            if self.activationID != activationID || self.allowsBack != allowsBack || self.playerFrame != playerFrame {
                ticket = nil; gate.reset()
            }
            self.activationID = activationID; self.allowsBack = allowsBack
            self.playerFrame = playerFrame; self.onBack = onBack
        }
        private var isAvailable: Bool {
            allowsBack && activationID != nil && window?.isKeyWindow == true && window?.attachedSheet == nil
                && NSEvent.isSwipeTrackingFromScrollEventsEnabled && !isHiddenOrHasHiddenAncestor
        }
        private func eligibleAtStart(_ event: NSEvent) -> Bool {
            guard isAvailable, let window, event.window === window,
                event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return false }
            if let editor = window.firstResponder as? NSTextView, editor.isEditable || editor.isFieldEditor { return false }
            let local = convert(event.locationInWindow, from: nil)
            guard bounds.contains(local) else { return false }
            let topLeftPoint = CGPoint(x: local.x - bounds.minX,
                y: isFlipped ? local.y - bounds.minY : bounds.maxY - local.y)
            guard !playerFrame.contains(topLeftPoint),
                !MacBackSwipeExcludedRegion.contains(window: window, windowPoint: event.locationInWindow)
            else { return false }
            guard let content = window.contentView else { return false }
            let point = content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
            var hit = content.hitTest(point)
            while let view = hit {
                if view is NSControl || view is NSTextView { return false }
                if let scroll = view as? NSScrollView {
                    let horizontalContent = (scroll.documentView?.bounds.width ?? 0) > scroll.contentView.bounds.width + 1
                    if scroll.allowsMagnification || scroll.hasHorizontalScroller || horizontalContent
                        || scroll.horizontalScrollElasticity == .allowed { return false }
                }
                hit = view.superview
            }
            return true
        }
        private func handle(_ event: NSEvent) -> Bool {
            guard event.window === window, isAvailable else {
                ticket = nil; gate.reset(); return false
            }
            let sample = MacPlayerScrollSample(event)
            if ticket != nil {
                // Native tracking owns this sequence until its final callback.
                // Let AppKit receive later events instead of swallowing its
                // asynchronous tracker input in our window-local monitor.
                // A fresh finger-down invalidates the earlier animation ticket.
                guard sample.precise, sample.phase == .began, sample.momentum == .none else { return false }
                ticket = nil; gate.reset()
            }
            guard gate.receive(sample, eligibleAtStart: sample.phase == .began && eligibleAtStart(event))
                == .startNativeBack else { return false }
            let attempt = UUID(); ticket = attempt
            let activation = activationID
            let natural = sample.invertedFromDevice
            var cancelled = false
            event.trackSwipeEvent(options: [.lockDirection, .clampGestureAmount],
                dampenAmountThresholdMin: natural ? 0 : -1, max: natural ? 1 : 0) {
                [weak self] amount, phase, complete, stop in
                MainActor.assumeIsolated {
                    guard let self, self.ticket == attempt, self.activationID == activation, self.isAvailable else {
                        stop.pointee = true; return
                    }
                    if phase.contains(.cancelled) { cancelled = true }
                    guard complete else { return }
                    self.ticket = nil; self.gate.reset()
                    if MacDetailBackSwipeGate.completesBack(
                        gestureAmount: amount, invertedFromDevice: natural, cancelled: cancelled) {
                        self.onBack()
                    }
                }
            }
            return true
        }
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
        PlayerNativeGlassIconButton(systemName: symbol, accessibilityLabel: title,
            metrics: .desktop, action: action).help(title)
    }
}

struct MacRefreshButton: View {
    var title = "刷新"
    let isRefreshing: Bool
    let action: () -> Void

    var body: some View {
        PlayerNativeGlassIconButton(systemName:"arrow.clockwise",accessibilityLabel:title,
            usesRegularGlassOnMac:true,metrics:.desktop,action:action)
            .help(title).disabled(isRefreshing)
    }
}
