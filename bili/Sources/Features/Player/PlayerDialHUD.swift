import SwiftUI

nonisolated struct PlayerLevelIndicatorState: Equatable, Sendable {
    let target: PlayerSurfaceVerticalAdjustmentTarget
    let value: Float

    init(target: PlayerSurfaceVerticalAdjustmentTarget, value: Float) {
        self.target = target
        self.value = value.isFinite ? min(max(value, 0), 1) : 0
    }
}

nonisolated enum PlayerDialHUDOrientation: Equatable, Sendable {
    case vertical
    case horizontal
}

nonisolated enum PlayerDialHUDLayoutPolicy {
    static let verticalMinimumHeight: CGFloat = 280
    static let defaultHorizontalTrackLength: CGFloat = 112
    static let defaultVerticalTrackLength: CGFloat = 136

    static func orientation(for containerSize: CGSize) -> PlayerDialHUDOrientation {
        containerSize.height >= verticalMinimumHeight ? .vertical : .horizontal
    }

    static func verticalTrackLength(for containerHeight: CGFloat) -> CGFloat {
        guard containerHeight.isFinite, containerHeight > 0 else { return defaultVerticalTrackLength }
        return min(max((containerHeight * 0.34).rounded(.toNearestOrEven), 112), 168)
    }

    static func horizontalEdgeInset(for containerSize: CGSize, safeAreaInset: CGFloat) -> CGFloat {
        let safeInset = safeAreaInset.isFinite ? max(safeAreaInset, 0) : 0
        return max(safeInset + 16, containerSize.width >= 700 ? 28 : 20)
    }

    static func effectiveHorizontalSafeAreaInset(
        explicitInset: CGFloat?,
        proxyInset: CGFloat,
        windowInset: CGFloat,
        containerWidth: CGFloat,
        windowWidth: CGFloat
    ) -> CGFloat {
        let explicit = (explicitInset?.isFinite == true) ? max(explicitInset ?? 0, 0) : 0
        let proxy = proxyInset.isFinite ? max(proxyInset, 0) : 0
        let base = max(explicit, proxy)
        if base > 0 { return base }
        guard windowInset.isFinite, windowInset > 0,
            containerWidth.isFinite, windowWidth.isFinite,
            windowWidth > 0, containerWidth >= windowWidth - 2
        else { return 0 }
        return windowInset
    }
}

private struct PlayerLevelFillTrack: View {
    let value: Double
    let orientation: PlayerDialHUDOrientation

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
            let fillRect: CGRect
            switch orientation {
            case .horizontal:
                let fillWidth = max(size.width * CGFloat(clamped), cornerRadius * 2)
                fillRect = CGRect(x: 0, y: 0, width: min(fillWidth, size.width), height: size.height)
            case .vertical:
                let fillHeight = max(size.height * CGFloat(clamped), cornerRadius * 2)
                let clampedHeight = min(fillHeight, size.height)
                fillRect = CGRect(
                    x: 0,
                    y: size.height - clampedHeight,
                    width: size.width,
                    height: clampedHeight
                )
            }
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
    var orientation: PlayerDialHUDOrientation = .horizontal
    var trackLength: CGFloat? = nil

    private var clampedValue: Double {
        let raw = Double(value)
        return raw.isFinite ? min(max(raw, 0), 1) : 0
    }

    private var percent: Int {
        Int((clampedValue * 100).rounded())
    }

    var body: some View {
        let percentText = "\(percent)%"
        Group {
            switch orientation {
            case .vertical:
                verticalBody(percentText: percentText)
            case .horizontal:
                horizontalBody(percentText: percentText)
            }
        }
        .biliLiquidGlassForeground(shadowOpacity: 0.24)
        .biliPlayerLegibleClearGlass(interactive: false, in: Capsule())
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(target.accessibilityLabel)
        .accessibilityValue(percentText)
        .accessibilityAddTraits(.updatesFrequently)
    }

    private func verticalBody(percentText: String) -> some View {
        let length = trackLength ?? PlayerDialHUDLayoutPolicy.defaultVerticalTrackLength
        return VStack(spacing: 10) {
            glyph
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 20, height: 18, alignment: .center)
                .accessibilityHidden(true)
            PlayerLevelFillTrack(value: clampedValue, orientation: .vertical)
                .frame(width: 6, height: length)
            Text(percentText)
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.82)
                .contentTransition(reduceMotion ? .identity : .numericText())
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 4)
        .frame(width: 48)
    }

    private func horizontalBody(percentText: String) -> some View {
        let length = trackLength ?? PlayerDialHUDLayoutPolicy.defaultHorizontalTrackLength
        return HStack(spacing: 10) {
            glyph
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 18, height: 16, alignment: .center)
                .accessibilityHidden(true)
            PlayerLevelFillTrack(value: clampedValue, orientation: .horizontal)
                .frame(width: length, height: 6)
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
    var safeAreaInsets: EdgeInsets? = nil

    var body: some View {
        GeometryReader { proxy in
            let orientation = PlayerDialHUDLayoutPolicy.orientation(for: proxy.size)
            switch orientation {
            case .vertical:
                let isLeading = target == .brightness
                let window = UIApplication.shared.playbackDetailForegroundKeyWindow
                let windowSafe = window?.safeAreaInsets ?? .zero
                let windowWidth = window?.bounds.width ?? 0
                let effectiveSafeInset = PlayerDialHUDLayoutPolicy.effectiveHorizontalSafeAreaInset(
                    explicitInset: isLeading ? safeAreaInsets?.leading : safeAreaInsets?.trailing,
                    proxyInset: isLeading ? proxy.safeAreaInsets.leading : proxy.safeAreaInsets.trailing,
                    windowInset: isLeading ? windowSafe.left : windowSafe.right,
                    containerWidth: proxy.size.width,
                    windowWidth: windowWidth
                )
                let edgeInset = PlayerDialHUDLayoutPolicy.horizontalEdgeInset(
                    for: proxy.size,
                    safeAreaInset: effectiveSafeInset
                )
                let trackLength = PlayerDialHUDLayoutPolicy.verticalTrackLength(for: proxy.size.height)
                PlayerDialHUD(
                    target: target,
                    value: value,
                    orientation: .vertical,
                    trackLength: trackLength
                )
                .padding(isLeading ? .leading : .trailing, edgeInset)
                .frame(
                    maxWidth: .infinity,
                    maxHeight: .infinity,
                    alignment: isLeading ? .leading : .trailing
                )
            case .horizontal:
                PlayerDialHUD(
                    target: target,
                    value: value,
                    orientation: .horizontal
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            }
        }
        .allowsHitTesting(false)
    }
}
