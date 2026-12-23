import SwiftUI

nonisolated struct PlayerLevelIndicatorState: Equatable, Sendable {
    let target: PlayerSurfaceVerticalAdjustmentTarget
    let value: Float

    init(target: PlayerSurfaceVerticalAdjustmentTarget, value: Float) {
        self.target = target
        self.value = value.isFinite ? min(max(value, 0), 1) : 0
    }
}

nonisolated enum PlayerDialHUDLayoutPolicy {
    static func horizontalTrackLength(for width: CGFloat) -> CGFloat {
        // 102 pt for padding, glyph, spacing and percentage; reserve 8 pt on each edge.
        guard width.isFinite, width > 0 else { return 0 }
        return min(112, max(0, width - 118))
    }
}

private struct PlayerLevelFillTrack: View {
    let value: Double

    var body: some View {
        let clamped = value.isFinite ? min(max(value, 0), 1) : 0
        let showsFill = Int((clamped * 100).rounded()) > 0
        Canvas { ctx, size in
            guard size.width > 0, size.height > 0 else { return }
            let trackRect = CGRect(origin: .zero, size: size)
            let cornerRadius = min(size.width, size.height) / 2
            let trackPath = Path(roundedRect: trackRect, cornerRadius: cornerRadius)
            ctx.fill(trackPath, with: .color(.white.opacity(0.24)))

            guard showsFill else { return }
            ctx.clip(to: trackPath)
            let fillWidth = max(size.width * CGFloat(clamped), cornerRadius * 2)
            let fillRect = CGRect(x: 0, y: 0, width: min(fillWidth, size.width), height: size.height)
            ctx.fill(
                Path(roundedRect: fillRect, cornerRadius: cornerRadius),
                with: .color(.white.opacity(0.95))
            )
        }
        .accessibilityHidden(true)
    }
}

struct PlayerDialHUD: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let target: PlayerSurfaceVerticalAdjustmentTarget
    let value: Float
    let trackLength: CGFloat

    private var clampedValue: Double {
        let raw = Double(value)
        return raw.isFinite ? min(max(raw, 0), 1) : 0
    }

    private var percent: Int {
        Int((clampedValue * 100).rounded())
    }

    var body: some View {
        let percentText = "\(percent)%"
        horizontalBody(percentText: percentText)
            .biliLiquidGlassForeground(shadowOpacity: 0.24)
            .biliPlayerLegibleClearGlass(interactive: false, in: Capsule())
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(target.accessibilityLabel)
            .accessibilityValue(percentText)
            .accessibilityAddTraits(.updatesFrequently)
    }

    private func horizontalBody(percentText: String) -> some View {
        HStack(spacing: 10) {
            glyph
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 18, height: 16, alignment: .center)
                .accessibilityHidden(true)
            PlayerLevelFillTrack(value: clampedValue)
                .frame(width: trackLength, height: 6)
            Text(percentText)
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                .lineLimit(1)
                .frame(minWidth: 36, alignment: .trailing)
                .contentTransition(reduceMotion ? .identity : .numericText())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    @ViewBuilder private var glyph: some View {
        switch target {
        case .brightness:
            Image(systemName: "sun.max.fill")
        case .volume:
            if percent == 0 {
                Image(systemName: "speaker.slash.fill")
            } else {
                Image(systemName: "speaker.wave.3.fill", variableValue: clampedValue)
            }
        }
    }
}

struct PlayerDialHUDOverlay: View {
    let target: PlayerSurfaceVerticalAdjustmentTarget
    let value: Float

    var body: some View {
        GeometryReader { proxy in
            PlayerDialHUD(
                target: target,
                value: value,
                trackLength: PlayerDialHUDLayoutPolicy.horizontalTrackLength(for: proxy.size.width)
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
        .allowsHitTesting(false)
    }
}
