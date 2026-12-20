import SwiftUI

nonisolated struct PlayerLevelIndicatorState: Equatable, Sendable {
    let target: PlayerSurfaceVerticalAdjustmentTarget
    let value: Float

    init(target: PlayerSurfaceVerticalAdjustmentTarget, value: Float) {
        self.target = target
        self.value = value.isFinite ? min(max(value, 0), 1) : 0
    }
}

/// Scrolling tick ruler rendered with `Canvas`: ticks every 5% and taller ticks every 25%,
/// sliding beneath a fixed center marker with edge fade and zero per-frame view allocations.
struct PlayerDial: View {
    let value: Double

    static let tickCount = 20
    static let tickSpacing: CGFloat = 8
    static let minorTickHeight: CGFloat = 5
    static let majorTickHeight: CGFloat = 8
    static let tickWidth: CGFloat = 1.5
    static let markerWidth: CGFloat = 2.5

    var body: some View {
        let clamped = value.isFinite ? min(max(value, 0), 1) : 0
        Canvas { ctx, size in
            let mid = size.width / 2
            guard mid > 0 else { return }
            let scaledValue = CGFloat(clamped * Double(Self.tickCount))
            for index in 0...Self.tickCount {
                let x = mid + (CGFloat(index) - scaledValue) * Self.tickSpacing
                guard x >= -Self.tickWidth, x <= size.width + Self.tickWidth else { continue }
                let fade = 1 - min(1, abs(x - mid) / mid)
                let height = index % 5 == 0 ? Self.majorTickHeight : Self.minorTickHeight
                let rect = CGRect(
                    x: x - Self.tickWidth / 2,
                    y: (size.height - height) / 2,
                    width: Self.tickWidth,
                    height: height
                )
                ctx.fill(
                    Path(roundedRect: rect, cornerRadius: Self.tickWidth / 2),
                    with: .color(.white.opacity(0.25 + 0.55 * fade))
                )
            }
            let markerRect = CGRect(
                x: mid - Self.markerWidth / 2,
                y: 0,
                width: Self.markerWidth,
                height: size.height
            )
            ctx.fill(
                Path(roundedRect: markerRect, cornerRadius: Self.markerWidth / 2),
                with: .color(.yellow)
            )
        }
        .accessibilityHidden(true)
    }
}

/// Sleek scrolling-ruler capsule HUD for brightness and volume adjustments.
struct PlayerDialHUD: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let target: PlayerSurfaceVerticalAdjustmentTarget
    let value: Float

    private var clampedValue: Double {
        let raw = Double(value)
        return raw.isFinite ? min(max(raw, 0), 1) : 0
    }

    private var percent: Int {
        Int((clampedValue * 100).rounded())
    }

    var body: some View {
        let percentText = "\(percent)%"
        VStack(spacing: 6) {
            HStack(spacing: 7) {
                glyph
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 20, height: 16, alignment: .center)
                    .accessibilityHidden(true)
                Text(percentText)
                    .font(.system(size: 14, weight: .semibold).monospacedDigit())
                    .contentTransition(reduceMotion ? .identity : .numericText())
            }
            PlayerDial(value: clampedValue)
                .frame(width: 104, height: 12)
        }
        .biliLiquidGlassForeground(shadowOpacity: 0.24)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(minWidth: 136)
        .biliPlayerLegibleClearGlass(interactive: false, in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(target.accessibilityLabel)
        .accessibilityValue(percentText)
        .accessibilityAddTraits(.updatesFrequently)
    }

    @ViewBuilder private var glyph: some View {
        switch target {
        case .brightness:
            Image(systemName: "sun.max.fill")
        case .volume:
            if clampedValue <= 0.01 {
                Image(systemName: "speaker.slash.fill")
            } else {
                Image(systemName: "speaker.wave.3.fill", variableValue: clampedValue)
            }
        }
    }
}
