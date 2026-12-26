import SwiftUI
import UIKit

nonisolated enum PlayerEndedOverlayTrailingActionKind: Equatable, Sendable {
    case dismiss
    case exitFullscreen
}

nonisolated enum PlayerEndedOverlayHeaderActionPolicy {
    static func showsLeadingBackButton(isFullscreen: Bool, hasExitFullscreen: Bool) -> Bool {
        isFullscreen && hasExitFullscreen
    }

    static func trailingAction(isFullscreen _: Bool, hasExitFullscreen _: Bool) -> PlayerEndedOverlayTrailingActionKind {
        .dismiss
    }
}

struct PlayerEndedRecommendationOverlayHost: View {
    @ObservedObject var controller: PlayerEndedOverlayController
    let playerViewportSize: CGSize
    // Device safe area only; aspect-fit video padding is not an overlay boundary.
    let deviceSafeAreaInsets: UIEdgeInsets
    let isSuppressed: Bool
    var isFullscreen: Bool = false
    let onReplay: () -> Void
    let onSelectCandidate: (PlayerEndedOverlayCandidate) -> Void
    let onCancelCountdown: () -> Void
    let onDismiss: () -> Void
    var onExitFullscreen: (() -> Void)? = nil
    var onReturnToOrigin: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var shouldRender: Bool {
        !isSuppressed && controller.mode.isVisible && !controller.isDismissedForCurrentEnd
    }

    var overlaySafeAreaInsets: EdgeInsets {
        EdgeInsets(top: deviceSafeAreaInsets.top, leading: deviceSafeAreaInsets.left,
            bottom: deviceSafeAreaInsets.bottom, trailing: deviceSafeAreaInsets.right)
    }

    var body: some View {
        ZStack {
            if shouldRender {
                PlayerEndedRecommendationOverlay(
                    mode: controller.mode,
                    isLoadingCandidates: controller.isLoadingCandidates,
                    playerSize: playerViewportSize,
                    safeAreaInsets: overlaySafeAreaInsets,
                    isFullscreen: isFullscreen,
                    onReplay: onReplay,
                    onSelectCandidate: onSelectCandidate,
                    onCancelCountdown: onCancelCountdown,
                    onDismiss: onDismiss,
                    onExitFullscreen: onExitFullscreen,
                    onReturnToOrigin: onReturnToOrigin
                )
                .transition(
                    reduceMotion
                        ? .opacity
                        : .opacity.combined(with: .scale(scale: 0.985))
                )
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: shouldRender)
        .allowsHitTesting(shouldRender)
    }
}

struct PlayerEndedRecommendationOverlay: View {
    let mode: PlayerEndedOverlayController.Mode
    let isLoadingCandidates: Bool
    let playerSize: CGSize
    let safeAreaInsets: EdgeInsets
    var isFullscreen: Bool = false
    let onReplay: () -> Void
    let onSelectCandidate: (PlayerEndedOverlayCandidate) -> Void
    let onCancelCountdown: () -> Void
    let onDismiss: () -> Void
    var onExitFullscreen: (() -> Void)? = nil
    var onReturnToOrigin: (() -> Void)? = nil
    var onContentFrameChange: ((CGRect) -> Void)? = nil

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State private var didAnnounceCurrentAppearance = false

    private var layoutSpec: (mode: PlayerEndedOverlayLayoutMode, maxCards: Int, columns: Int) {
        PlayerEndedOverlayPolicy.layout(
            for: playerSize,
            horizontalSizeClass: horizontalSizeClass,
            verticalSizeClass: verticalSizeClass)
    }

    private var controlMetrics: PlayerNativeControlMetrics {
        PlayerNativeControlMetrics.adaptive(
            for: playerSize,
            horizontalSizeClass: horizontalSizeClass,
            verticalSizeClass: verticalSizeClass,
            isFullscreen: playerSize.height >= 500 || verticalSizeClass == .compact,
            isLandscapeFullscreen: verticalSizeClass == .compact)
    }

    private var countdownInfo: (target: PlayerEndedOverlayCandidate, remaining: Int, total: Int)? {
        guard case .autoAdvanceCountdown(let target, _, let remaining, let total) = mode else { return nil }
        return (target, remaining, total)
    }

    private var statusTitle: String {
        switch mode {
        case .hidden:
            return "播放完成"
        case .autoAdvanceCountdown(_, _, let remaining, _):
            return "即将播放 · \(remaining)s"
        case .recommendations(_, let caption):
            return caption ?? "播放完成"
        }
    }

    private var visibleCandidates: [PlayerEndedOverlayCandidate] {
        Array(mode.candidates.prefix(layoutSpec.maxCards))
    }

    var body: some View {
        let horizontalPadding = max(safeAreaInsets.leading, safeAreaInsets.trailing, layoutSpec.mode == .compactSingle ? 14 : 20)
        let topPadding = max(safeAreaInsets.top, layoutSpec.mode == .compactSingle ? 10 : 16)
        let bottomPadding = max(safeAreaInsets.bottom, layoutSpec.mode == .compactSingle ? 10 : 16)
        let maxContentWidth: CGFloat? = {
            switch layoutSpec.mode {
            case .compactSingle: nil
            case .compactWide: 760
            case .mediumRow, .mediumGrid2x2: 680
            case .wideGrid3x1, .wideGrid3x2: 880
            case .largeGrid: 980
            }
        }()

        ZStack {
            backdrop
                .contentShape(Rectangle())
                .onTapGesture { }

            GeometryReader { viewport in
                let safeWidth = max(0, viewport.size.width - horizontalPadding * 2)
                let resolvedContentWidth = maxContentWidth.map { min(safeWidth, $0) } ?? safeWidth
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: layoutSpec.mode == .compactSingle ? 10 : 14) {
                        headerBar
                        contentArea(availableWidth: resolvedContentWidth)
                    }
                    .frame(width: resolvedContentWidth > 0 ? resolvedContentWidth : nil)
                    .modifier(
                        PlayerEndedOverlayFrameReporter(
                            coordinateSpaceName: "PlayerEndedOverlayViewport",
                            onChange: onContentFrameChange))
                    .padding(.leading, horizontalPadding)
                    .padding(.trailing, horizontalPadding)
                    .padding(.top, topPadding)
                    .padding(.bottom, bottomPadding)
                    .frame(
                        minWidth: viewport.size.width,
                        minHeight: viewport.size.height,
                        alignment: .center)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .coordinateSpace(.named("PlayerEndedOverlayViewport"))
        }
        .environment(\.colorScheme, .dark)
        .onAppear {
            guard !didAnnounceCurrentAppearance else { return }
            didAnnounceCurrentAppearance = true
            let announcement: String
            if let info = countdownInfo {
                announcement = "播放完成，即将播放 \(info.target.title)，\(info.remaining) 秒后自动播放"
            } else {
                announcement = statusTitle
            }
            AccessibilityNotification.Announcement(announcement).post()
        }
    }

    @ViewBuilder private var backdrop: some View {
        if reduceTransparency || colorSchemeContrast == .increased {
            Color.black.opacity(0.88)
        } else {
            Rectangle()
                .fill(.ultraThinMaterial)
                .overlay(Color.black.opacity(0.60))
        }
    }

    private var headerBar: some View {
        let isCompact = layoutSpec.mode == .compactSingle
        let buttonSize: CGFloat = isCompact ? 28 : 32
        let hitInset = max((44 - buttonSize) / 2, 0)
        let trailingActionKind = PlayerEndedOverlayHeaderActionPolicy.trailingAction(
            isFullscreen: isFullscreen,
            hasExitFullscreen: onExitFullscreen != nil
        )
        return HStack(spacing: isCompact ? 8 : 10) {
            if PlayerEndedOverlayHeaderActionPolicy.showsLeadingBackButton(
                isFullscreen: isFullscreen,
                hasExitFullscreen: onExitFullscreen != nil
            ), let onExitFullscreen {
                leadingBackButton(
                    diameter: buttonSize,
                    onExitFullscreen: onExitFullscreen,
                    onReturnToOrigin: onReturnToOrigin
                )
            }
            HStack(spacing: 6) {
                Image(systemName: countdownInfo != nil ? "play.circle.fill" : "checkmark.circle.fill")
                    .font(.system(size: isCompact ? 13 : 15, weight: .semibold))
                    .foregroundStyle(countdownInfo != nil ? Color.accentColor : Color.white.opacity(0.88))
                Text(statusTitle)
                    .font(.system(size: isCompact ? 13 : 15, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
            }
            Spacer(minLength: 6)
            Button(action: onReplay) {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: isCompact ? 11.5 : 12.5, weight: .semibold))
                    Text("重播")
                        .font(.system(size: isCompact ? 12 : 13, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, isCompact ? 9 : 12)
                .frame(height: buttonSize)
            }
            .biliPlayerCompactGlassCapsule(metrics: controlMetrics)
            .hoverEffect(.highlight)
            .accessibilityLabel("重播当前视频")

            if countdownInfo != nil {
                Button(action: onCancelCountdown) {
                    Text("取消")
                        .font(.system(size: isCompact ? 12 : 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                        .padding(.horizontal, isCompact ? 9 : 12)
                        .frame(height: buttonSize)
                }
                .biliPlayerCompactGlassCapsule(metrics: controlMetrics)
                .hoverEffect(.highlight)
                .accessibilityLabel("取消自动连播")
            }

            switch trailingActionKind {
            case .exitFullscreen:
                if let onExitFullscreen {
                    Button(action: onExitFullscreen) {
                        Image(systemName: "arrow.down.right.and.arrow.up.left")
                            .font(.system(size: isCompact ? 11.5 : 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: buttonSize, height: buttonSize)
                    }
                    .biliPlayerCompactGlassCircle(metrics: controlMetrics)
                    .biliPlayerExpandedHitTarget(horizontal: hitInset, vertical: hitInset)
                    .hoverEffect(.highlight)
                    .accessibilityLabel("退出全屏")
                    .accessibilityIdentifier("player.endedOverlay.exitFullscreen")
                }
            case .dismiss:
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: isCompact ? 11.5 : 13, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: buttonSize, height: buttonSize)
                }
                .biliPlayerCompactGlassCircle(metrics: controlMetrics)
                .biliPlayerExpandedHitTarget(horizontal: hitInset, vertical: hitInset)
                .hoverEffect(.highlight)
                .accessibilityLabel("关闭推荐浮层")
                .accessibilityIdentifier("player.endedOverlay.dismiss")
            }
        }
    }

    private func leadingBackButton(
        diameter: CGFloat,
        onExitFullscreen: @escaping () -> Void,
        onReturnToOrigin: (() -> Void)?
    ) -> some View {
        let iconSize = min(max((diameter * 0.42).rounded(.toNearestOrEven), 12), 14)
        let hitInset = max((44 - diameter) / 2, 0)
        let hasReturnToOrigin = onReturnToOrigin != nil
        let performShortTap = {
            Haptics.light()
            onExitFullscreen()
        }
        let performLongPressReturnToOrigin = {
            Haptics.light()
            if let onReturnToOrigin {
                onReturnToOrigin()
            } else {
                onExitFullscreen()
            }
        }
        return Image(systemName: "chevron.backward")
            .font(.system(size: iconSize, weight: .semibold))
            .foregroundStyle(Color.white)
            .offset(x: -0.5)
            .frame(width: diameter, height: diameter)
            .fixedSize()
            .contentShape(Circle())
            .biliPlayerClearGlass(interactive: true, in: Circle())
            .biliPlayerExpandedHitTarget(horizontal: hitInset, vertical: hitInset)
            .hoverEffect(.highlight)
            .gesture(
                LongPressGesture(minimumDuration: 0.45)
                    .onEnded { _ in performLongPressReturnToOrigin() }
                    .exclusively(before: TapGesture().onEnded { performShortTap() })
            )
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("退出全屏")
            .accessibilityHint(hasReturnToOrigin ? "轻点退出全屏，长按返回首页" : "退出全屏")
            .accessibilityAction { performShortTap() }
            .accessibilityAction(named: Text(hasReturnToOrigin ? "返回首页" : "退出全屏")) {
                performLongPressReturnToOrigin()
            }
            .accessibilityIdentifier("player.endedOverlay.back")
    }

    @ViewBuilder private func contentArea(availableWidth: CGFloat) -> some View {
        if let first = visibleCandidates.first {
            if layoutSpec.mode == .compactSingle {
                compactSingleCard(candidate: first)
            } else {
                candidateGrid(
                    candidates: visibleCandidates,
                    columns: layoutSpec.columns,
                    availableWidth: availableWidth)
            }
        } else if isLoadingCandidates {
            VStack(spacing: 8) {
                ProgressView()
                    .tint(.white)
                Text("正在加载推荐…")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.75))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
        } else {
            VStack(spacing: 6) {
                Image(systemName: "film.stack")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(.white.opacity(0.5))
                Text("暂无更多推荐")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.7))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
        }
    }

    private func compactSingleCard(candidate: PlayerEndedOverlayCandidate) -> some View {
        let isHighlighted = countdownInfo?.target.id == candidate.id
        let progress: Double = {
            guard let info = countdownInfo, isHighlighted, info.total > 0 else { return 0 }
            let elapsed = Double(info.total - info.remaining)
            return min(max(elapsed / Double(info.total), 0), 1)
        }()

        return Button {
            onSelectCandidate(candidate)
        } label: {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    AdaptiveVideoCoverImage(
                        display: candidate.makeDisplayModel(),
                        style: .exactCrop,
                        maximumPixelLength: 480,
                        showsViewCount: false,
                        showsDurationBadge: true,
                        usesLightweightDuration: true,
                        metadataInset: 5
                    )
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .frame(width: min(max(playerSize.width * 0.34, 118), 160))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(alignment: .topLeading) {
                        if let badge = candidate.badge {
                            badgePill(badge, isAccent: true)
                                .padding(5)
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text(candidate.title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        if let meta = compactMetadataLine(for: candidate) {
                            Text(meta)
                                .font(.system(size: 11))
                                .foregroundStyle(.white.opacity(0.7))
                                .lineLimit(1)
                        }

                        HStack(spacing: 6) {
                            Text("立即播放")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(Color.accentColor, in: Capsule())
                        }
                        .padding(.top, 2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(8)

                if isHighlighted {
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.18))
                            Capsule()
                                .fill(Color.accentColor)
                                .frame(width: proxy.size.width * progress)
                                .animation(.linear(duration: 0.9), value: progress)
                        }
                    }
                    .frame(height: 3)
                }
            }
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(
                        isHighlighted ? Color.accentColor.opacity(0.9) : Color.white.opacity(0.14),
                        lineWidth: isHighlighted ? 1.5 : 0.75)
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(PlayerEndedCardPressStyle())
        .hoverEffect(.highlight)
        .accessibilityLabel(accessibilityLabel(for: candidate, isCountdownTarget: isHighlighted))
    }

    private func candidateGrid(
        candidates: [PlayerEndedOverlayCandidate],
        columns: Int,
        availableWidth: CGFloat
    ) -> some View {
        let safeColumns = max(columns, 1)
        let spacing: CGFloat = layoutSpec.mode == .largeGrid ? 14 : 10
        let rows: [[PlayerEndedOverlayCandidate]] = stride(from: 0, to: candidates.count, by: safeColumns).map {
            Array(candidates[$0..<min($0 + safeColumns, candidates.count)])
        }
        let slotWidth: CGFloat? = {
            guard availableWidth > 0 else { return nil }
            let totalSpacing = spacing * CGFloat(max(safeColumns - 1, 0))
            let width = (availableWidth - totalSpacing) / CGFloat(safeColumns)
            return width > 1 ? width : nil
        }()

        return VStack(spacing: spacing) {
            ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, row in
                HStack(alignment: .top, spacing: spacing) {
                    ForEach(Array(row.enumerated()), id: \.element.id) { colIndex, candidate in
                        let flatIndex = rowIndex * safeColumns + colIndex
                        let isCountdownTarget = flatIndex == 0 && countdownInfo?.target.id == candidate.id
                        gridCard(candidate: candidate, isCountdownTarget: isCountdownTarget)
                            .frame(width: slotWidth, alignment: .top)
                            .frame(maxWidth: slotWidth == nil ? .infinity : nil, alignment: .top)
                    }
                    if rows.count > 1, row.count < safeColumns {
                        ForEach(0..<(safeColumns - row.count), id: \.self) { _ in
                            Color.clear
                                .frame(width: slotWidth, height: 0)
                                .frame(maxWidth: slotWidth == nil ? .infinity : nil)
                                .accessibilityHidden(true)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func gridCard(candidate: PlayerEndedOverlayCandidate, isCountdownTarget: Bool) -> some View {
        let isCompactGrid = layoutSpec.mode == .compactWide || layoutSpec.mode == .mediumRow
        return Button {
            onSelectCandidate(candidate)
        } label: {
            VStack(alignment: .leading, spacing: isCompactGrid ? 5 : 6) {
                AdaptiveVideoCoverImage(
                    display: candidate.makeDisplayModel(),
                    style: .exactCrop,
                    maximumPixelLength: 480,
                    showsViewCount: false,
                    showsDurationBadge: true,
                    usesLightweightDuration: isCompactGrid,
                    metadataInset: 6
                )
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .stroke(
                            isCountdownTarget ? Color.accentColor : Color.white.opacity(0.14),
                            lineWidth: isCountdownTarget ? 2 : 0.6)
                }
                .overlay(alignment: .topLeading) {
                    if isCountdownTarget, let remaining = countdownInfo?.remaining {
                        badgePill("即将播放 \(remaining)s", isAccent: true)
                            .padding(6)
                    } else if let badge = candidate.badge {
                        badgePill(badge, isAccent: true)
                            .padding(6)
                    }
                }

                Text(candidate.title)
                    .font(.system(size: isCompactGrid ? 11.5 : 12.5, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if let meta = compactMetadataLine(for: candidate) {
                    Text(meta)
                        .font(.system(size: isCompactGrid ? 10 : 11))
                        .foregroundStyle(.white.opacity(0.68))
                        .lineLimit(1)
                }
            }
            .padding(isCompactGrid ? 5 : 6)
            .background(
                Color.white.opacity(isCountdownTarget ? 0.14 : 0.06),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                if isCountdownTarget {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.accentColor.opacity(0.65), lineWidth: 1)
                }
            }
        }
        .buttonStyle(PlayerEndedCardPressStyle())
        .hoverEffect(.highlight)
        .accessibilityLabel(accessibilityLabel(for: candidate, isCountdownTarget: isCountdownTarget))
    }

    private func badgePill(_ text: String, isAccent: Bool) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(isAccent ? Color.accentColor : Color.black.opacity(0.65), in: Capsule())
    }

    private func compactMetadataLine(for candidate: PlayerEndedOverlayCandidate) -> String? {
        let parts = [
            candidate.subtitle,
            candidate.viewCountText.map { "\($0)播放" },
        ].compactMap { value -> String? in
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func accessibilityLabel(for candidate: PlayerEndedOverlayCandidate, isCountdownTarget: Bool) -> String {
        var parts: [String] = []
        if isCountdownTarget, let remaining = countdownInfo?.remaining {
            parts.append("即将播放，\(remaining)秒后自动播放")
        } else if let badge = candidate.badge {
            parts.append(badge)
        }
        parts.append(candidate.title)
        if let meta = compactMetadataLine(for: candidate) { parts.append(meta) }
        if let duration = candidate.durationText { parts.append("时长 \(duration)") }
        return parts.joined(separator: "，")
    }
}

private struct PlayerEndedOverlayFrameReporter: ViewModifier {
    let coordinateSpaceName: String
    let onChange: ((CGRect) -> Void)?

    func body(content: Content) -> some View {
        if let onChange {
            content.onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .named(coordinateSpaceName))
            } action: { newFrame in
                onChange(newFrame)
            }
        } else {
            content
        }
    }
}

private struct PlayerEndedCardPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

fileprivate extension PlayerEndedOverlayCandidate {
    func makeDisplayModel() -> VideoCardDisplayModel {
        let stub = VideoItem(
            bvid: id,
            aid: nil,
            title: title,
            pic: coverURLString,
            desc: nil,
            duration: durationSeconds,
            pubdate: nil,
            owner: subtitle.map { VideoOwner(mid: 0, name: $0, face: nil) },
            stat: viewCount.map { VideoStat(view: $0, danmaku: nil, reply: nil, like: nil, coin: nil, favorite: nil) },
            cid: nil,
            pages: nil,
            dimension: nil)
        return VideoCardDisplayModel(video: stub)
    }
}
