import SwiftUI

/// Pure interpolation helpers for sliding underline and morphing capsule pager indicators.
nonisolated enum PagerIndicatorLayoutPolicy {
    static let underlineWidth: CGFloat = 18
    static let underlineHeight: CGFloat = 3
    static let dynamicTabBarHeight: CGFloat = 44
    static let inactiveCapsuleFillOpacity: Double = 0.36
    static let inactiveCapsuleBaseOpacity: Double = 0.75

    static func interpolatedCenterX(progress: CGFloat, frames: [Int: CGRect]) -> CGFloat? {
        guard progress.isFinite, !frames.isEmpty else { return nil }
        let sortedKeys = frames.keys.sorted()
        guard let minKey = sortedKeys.first, let maxKey = sortedKeys.last,
            let minFrame = frames[minKey], let maxFrame = frames[maxKey]
        else { return nil }
        let clamped = min(max(progress, CGFloat(minKey)), CGFloat(maxKey))
        let lowerIndex = Int(floor(clamped))
        let upperIndex = Int(ceil(clamped))
        guard let lowerFrame = frames[lowerIndex] else {
            return clamped <= CGFloat(minKey) ? minFrame.midX : maxFrame.midX
        }
        guard lowerIndex != upperIndex, let upperFrame = frames[upperIndex] else {
            return lowerFrame.midX
        }
        let fraction = clamped - CGFloat(lowerIndex)
        return lowerFrame.midX + (upperFrame.midX - lowerFrame.midX) * fraction
    }

    static func capsuleWidth(for index: Int, progress: CGFloat, inactiveWidth: CGFloat = 5, activeWidth: CGFloat = 14)
        -> CGFloat
    {
        guard progress.isFinite else { return inactiveWidth }
        let proximity = max(0, 1 - abs(progress - CGFloat(index)))
        return inactiveWidth + (activeWidth - inactiveWidth) * proximity
    }
}

/// 18x3 capsule underline indicator that continuously interpolates `midX` from `motion.progress`.
struct PagerUnderlineIndicator: View {
    @Environment(\.appThemeTintColor) private var appTintColor
    let motion: PagerIndicatorMotion
    let frames: [Int: CGRect]
    var width: CGFloat = PagerIndicatorLayoutPolicy.underlineWidth
    var height: CGFloat = PagerIndicatorLayoutPolicy.underlineHeight

    var body: some View {
        if let centerX = PagerIndicatorLayoutPolicy.interpolatedCenterX(progress: motion.progress, frames: frames) {
            Capsule()
                .fill(appTintColor)
                .frame(width: width, height: height)
                .position(x: centerX, y: height / 2)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// Compact morphing capsule indicator for the Home channel switcher (`推荐 ↔ 热门`).
/// Reads `motion.progress` locally so dragging updates only this leaf view.
struct HomeChannelCapsuleIndicator: View {
    @Environment(\.appThemeTintColor) private var appTintColor
    let count: Int
    let motion: PagerIndicatorMotion

    var body: some View {
        if count > 1 {
            HStack(spacing: 4) {
                ForEach(0..<count, id: \.self) { index in
                    let proximity = max(0, 1 - abs(motion.progress - CGFloat(index)))
                    let width = PagerIndicatorLayoutPolicy.capsuleWidth(
                        for: index, progress: motion.progress, inactiveWidth: 5, activeWidth: 14)
                    Capsule()
                        .fill(
                            proximity > 0.35
                                ? appTintColor
                                : Color.primary.opacity(PagerIndicatorLayoutPolicy.inactiveCapsuleFillOpacity)
                        )
                        .opacity(
                            PagerIndicatorLayoutPolicy.inactiveCapsuleBaseOpacity
                                + Double(proximity) * (1 - PagerIndicatorLayoutPolicy.inactiveCapsuleBaseOpacity)
                        )
                        .frame(width: width, height: 4)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}
