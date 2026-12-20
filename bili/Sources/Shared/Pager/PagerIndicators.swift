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

/// 44pt Dynamic kind tab bar driven continuously by `motion.progress` with centered scroll-to-selected.
struct DynamicKindUnderlineBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appThemeTintColor) private var appTintColor
    let kinds: [DynamicFeedKind]
    @Binding var selection: DynamicFeedKind
    let motion: PagerIndicatorMotion
    var horizontalInset: CGFloat = 16

    @State private var itemFrames: [Int: CGRect] = [:]
    private static let coordinateSpaceName = "dynamic-kind-underline-bar"

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                ZStack(alignment: .bottomLeading) {
                    HStack(spacing: 4) {
                        ForEach(Array(kinds.enumerated()), id: \.element) { index, kind in
                            DynamicKindUnderlineTabButton(
                                kind: kind,
                                index: index,
                                motion: motion,
                                isSelected: selection == kind
                            ) {
                                guard selection != kind else { return }
                                Haptics.light()
                                selection = kind
                            }
                            .id(kind)
                            .onGeometryChange(for: CGRect.self) { proxy in
                                proxy.frame(in: .named(Self.coordinateSpaceName))
                            } action: { frame in
                                if itemFrames[index] != frame {
                                    itemFrames[index] = frame
                                }
                            }
                        }
                    }
                    .padding(.horizontal, horizontalInset)
                    .frame(height: PagerIndicatorLayoutPolicy.dynamicTabBarHeight)

                    PagerUnderlineIndicator(motion: motion, frames: itemFrames)
                        .frame(height: PagerIndicatorLayoutPolicy.underlineHeight)
                        .padding(.bottom, 5)
                }
                .coordinateSpace(name: Self.coordinateSpaceName)
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .frame(height: PagerIndicatorLayoutPolicy.dynamicTabBarHeight)
            .overlay(alignment: .bottom) {
                Divider().opacity(0.5)
            }
            .accessibilityElement(children: .contain)
            .onChange(of: selection) { _, next in
                if reduceMotion {
                    proxy.scrollTo(next, anchor: .center)
                } else {
                    withAnimation(.snappy(duration: 0.25)) {
                        proxy.scrollTo(next, anchor: .center)
                    }
                }
            }
            .onAppear {
                proxy.scrollTo(selection, anchor: .center)
            }
        }
    }
}

private struct DynamicKindUnderlineTabButton: View {
    @Environment(\.appThemeTintColor) private var appTintColor
    let kind: DynamicFeedKind
    let index: Int
    let motion: PagerIndicatorMotion
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        let isNearest = motion.nearestIndex == index
        let proximity = max(0, 1 - abs(motion.progress - CGFloat(index)))
        Button(action: action) {
            Text(kind.title)
                .font(.system(size: 15, weight: isNearest ? .semibold : .medium))
                .foregroundStyle(isNearest ? Color.primary : Color.secondary)
                .opacity(0.68 + Double(proximity) * 0.32)
                .padding(.horizontal, 12)
                .frame(minHeight: PagerIndicatorLayoutPolicy.dynamicTabBarHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("dynamic.kindTab.\(kind.rawValue)")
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
