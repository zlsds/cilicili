import SwiftUI
import UIKit

nonisolated enum PlayerPlaybackRateStepper {
    static let supportedRates: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
    static let minRate: Double = 0.5
    static let maxRate: Double = 2.0

    static func stepUp(from currentRate: Double) -> Double {
        supportedRates.first(where: { $0 > currentRate + 0.0001 }) ?? maxRate
    }

    static func stepDown(from currentRate: Double) -> Double {
        supportedRates.last(where: { $0 < currentRate - 0.0001 }) ?? minRate
    }

    static func step(from currentRate: Double, direction: Int) -> Double {
        if direction > 0 { return stepUp(from: currentRate) }
        if direction < 0 { return stepDown(from: currentRate) }
        return min(max(currentRate, minRate), maxRate)
    }
}

@MainActor
struct PlayerKeyboardShortcutActions {
    let togglePlayPause: @MainActor () -> Void
    let seekBy: @MainActor (TimeInterval) -> Void
    let adjustVolumeBy: @MainActor (Float) -> Void
    let toggleFullscreen: @MainActor () -> Void
    let toggleDanmaku: @MainActor () -> Void
    let toggleMute: @MainActor () -> Void
    let stepPlaybackRate: @MainActor (Int) -> Void

    init(
        togglePlayPause: @escaping @MainActor () -> Void = {},
        seekBy: @escaping @MainActor (TimeInterval) -> Void = { _ in },
        adjustVolumeBy: @escaping @MainActor (Float) -> Void = { _ in },
        toggleFullscreen: @escaping @MainActor () -> Void = {},
        toggleDanmaku: @escaping @MainActor () -> Void = {},
        toggleMute: @escaping @MainActor () -> Void = {},
        stepPlaybackRate: @escaping @MainActor (Int) -> Void = { _ in }
    ) {
        self.togglePlayPause = togglePlayPause
        self.seekBy = seekBy
        self.adjustVolumeBy = adjustVolumeBy
        self.toggleFullscreen = toggleFullscreen
        self.toggleDanmaku = toggleDanmaku
        self.toggleMute = toggleMute
        self.stepPlaybackRate = stepPlaybackRate
    }
}

@MainActor
private enum FirstResponderBox {
    weak static var current: UIResponder?
}

extension UIResponder {
    @objc fileprivate func cilicili_reportFirstResponder(_ sender: Any?) {
        FirstResponderBox.current = self
    }
}

@MainActor
enum PlayerKeyboardFocusGuard {
    static var isTextInputFocused: Bool {
        guard let responder = currentFirstResponder() else { return false }
        return isTextInputResponder(responder)
    }

    static func currentFirstResponder() -> UIResponder? {
        FirstResponderBox.current = nil
        UIApplication.shared.sendAction(
            #selector(UIResponder.cilicili_reportFirstResponder(_:)),
            to: nil, from: nil, for: nil)
        let responder = FirstResponderBox.current
        FirstResponderBox.current = nil
        return responder
    }

    private static func isTextInputResponder(_ responder: UIResponder) -> Bool {
        if responder is UITextField || responder is UITextView || responder is UISearchBar || responder is UITextInput {
            return true
        }
        if let view = responder as? UIView {
            var ancestor = view.superview
            while let current = ancestor {
                if current is UISearchBar { return true }
                ancestor = current.superview
            }
        }
        return false
    }
}

struct PlayerKeyboardShortcutsModifier: ViewModifier {
    let isEnabled: Bool
    let actions: PlayerKeyboardShortcutActions

    func body(content: Content) -> some View {
        content
            .background {
                shortcutButtons
                    .opacity(0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }

    @ViewBuilder
    private var shortcutButtons: some View {
        Group {
            shortcutButton(.space) { actions.togglePlayPause() }
            shortcutButton(.leftArrow) { actions.seekBy(-5) }
            shortcutButton(.rightArrow) { actions.seekBy(5) }
            shortcutButton(.leftArrow, modifiers: .shift) { actions.seekBy(-15) }
            shortcutButton(.rightArrow, modifiers: .shift) { actions.seekBy(15) }
            shortcutButton(.upArrow) { actions.adjustVolumeBy(0.1) }
            shortcutButton(.downArrow) { actions.adjustVolumeBy(-0.1) }
            shortcutButton("f") { actions.toggleFullscreen() }
            shortcutButton("d") { actions.toggleDanmaku() }
            shortcutButton("m") { actions.toggleMute() }
            shortcutButton("[") { actions.stepPlaybackRate(-1) }
            shortcutButton("]") { actions.stepPlaybackRate(1) }
        }
        .disabled(!isEnabled)
    }

    private func shortcutButton(
        _ key: KeyEquivalent,
        modifiers: EventModifiers = [],
        action: @escaping @MainActor () -> Void
    ) -> some View {
        Button {
            guard isEnabled, !PlayerKeyboardFocusGuard.isTextInputFocused else { return }
            action()
        } label: {
            EmptyView()
        }
        .keyboardShortcut(key, modifiers: modifiers)
    }
}

extension View {
    func playerKeyboardShortcuts(
        isEnabled: Bool = true,
        actions: PlayerKeyboardShortcutActions
    ) -> some View {
        modifier(PlayerKeyboardShortcutsModifier(isEnabled: isEnabled, actions: actions))
    }
}
