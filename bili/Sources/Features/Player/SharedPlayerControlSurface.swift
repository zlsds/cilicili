import Combine
import SwiftUI
import MediaAccessibility

private struct PlayerNativeControlMetricsKey: EnvironmentKey { static let defaultValue =
    PlayerNativeControlMetrics.portrait }
private struct PlayerBottomEdgeButtonRowInsetsKey: EnvironmentKey {
    static let defaultValue = EdgeInsets(top: 0, leading: 16, bottom: 8, trailing: 16)
}
private struct PlayerScrubProgressOnlyActiveKey: EnvironmentKey { static let defaultValue = false }
private struct PlayerShowsControlButtonRowKey: EnvironmentKey { static let defaultValue = true }

extension EnvironmentValues {
    var playerNativeControlMetrics: PlayerNativeControlMetrics {
        get { self[PlayerNativeControlMetricsKey.self] }
        set { self[PlayerNativeControlMetricsKey.self] = newValue }
    }
    var playerBottomEdgeButtonRowInsets: EdgeInsets {
        get { self[PlayerBottomEdgeButtonRowInsetsKey.self] }
        set { self[PlayerBottomEdgeButtonRowInsetsKey.self] = newValue }
    }
    var playerScrubProgressOnlyActive: Bool {
        get { self[PlayerScrubProgressOnlyActiveKey.self] }
        set { self[PlayerScrubProgressOnlyActiveKey.self] = newValue }
    }
    var playerShowsControlButtonRow: Bool {
        get { self[PlayerShowsControlButtonRowKey.self] }
        set { self[PlayerShowsControlButtonRowKey.self] = newValue }
    }
}

/// A timeline undo belongs to the same concrete media attempt and network scope.
nonisolated enum PlayerSeekUndoScope: Equatable, Sendable {
    case mobile(generation: Int, network: UInt64)
    case desktop(attempt: UUID, network: UInt64)
}

nonisolated struct PlayerSeekUndoState: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        let originalTime: Double
        let scope: PlayerSeekUndoScope
        let expiresAt: ContinuousClock.Instant
    }
    private(set) var entry: Entry?
    private struct Start: Equatable, Sendable {
        let time: Double
        let scope: PlayerSeekUndoScope
    }
    private var start: Start?
    mutating func begin(time: Double, scope: PlayerSeekUndoScope, now: ContinuousClock.Instant) {
        if entry.map({ $0.scope != scope || $0.expiresAt <= now }) == true { entry = nil }
        if start?.scope != scope { start = nil }
        guard time.isFinite, time >= 0, start == nil else { return }
        start = .init(time: time, scope: scope)
    }
    mutating func commit(progress: Double, duration: Double, scope: PlayerSeekUndoScope, now: ContinuousClock.Instant) {
        defer { start = nil }
        if entry.map({ $0.scope != scope || $0.expiresAt <= now }) == true { entry = nil }
        guard let start, start.scope == scope, progress.isFinite, duration.isFinite, duration > 0 else { return }
        let target = min(max(progress, 0), 1) * duration
        guard abs(target - start.time) >= 0.25 else { return }
        let original = entry.flatMap { $0.scope == scope && $0.expiresAt > now ? $0.originalTime : nil } ?? start.time
        entry = .init(originalTime: original, scope: scope, expiresAt: now.advanced(by: .seconds(8)))
    }
    mutating func cancel() { start = nil }
    mutating func expire(now: ContinuousClock.Instant) {
        if entry.map({ $0.expiresAt <= now }) == true { entry = nil }
    }
    mutating func take(duration: Double, scope: PlayerSeekUndoScope, now: ContinuousClock.Instant) -> Double? {
        defer { self = .init() }
        guard let entry, entry.scope == scope, entry.expiresAt > now, duration.isFinite, duration > 0 else { return nil }
        return min(max(entry.originalTime, 0), duration) / duration
    }
}

@MainActor final class PlayerSeekUndoController: ObservableObject {
    @Published private(set) var state = PlayerSeekUndoState()
    private var expiryTask: Task<Void, Never>?
    func begin(time: Double, scope: PlayerSeekUndoScope) {
        state.begin(time: time, scope: scope, now: .now)
    }
    func commit(progress: Double, duration: Double, scope: PlayerSeekUndoScope) {
        let previous = state.entry
        state.commit(progress: progress, duration: duration, scope: scope, now: .now)
        guard state.entry != previous, let entry = state.entry else { return }
        expiryTask?.cancel()
        expiryTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(until: entry.expiresAt, clock: .continuous) } catch { return }
            guard let self, !Task.isCancelled, self.state.entry == entry else { return }
            self.state.expire(now: .now)
            self.expiryTask = nil
        }
    }
    func cancel() { state.cancel() }
    func reset() {
        expiryTask?.cancel(); expiryTask = nil
        if state != .init() { state = .init() }
    }
    func take(duration: Double, scope: PlayerSeekUndoScope) -> Double? {
        expiryTask?.cancel(); expiryTask = nil
        return state.take(duration: duration, scope: scope, now: .now)
    }
}

nonisolated enum PlayerActionNoticeStyle {
    static let iconMessageSpacing: CGFloat = 8
    static let leadingPadding: CGFloat = 12
    static let trailingPaddingWithoutAction: CGFloat = 12
    static let trailingPaddingWithAction: CGFloat = 6
    static let glassMinHeight: CGFloat = 40
    static let touchMinHeight: CGFloat = 44
    static let dividerWidth: CGFloat = 1
    static let dividerHeight: CGFloat = 14
    static let dividerOpacity: Double = 0.28
    static let actionBackgroundOpacity: Double = 0.20
    static let actionHorizontalPadding: CGFloat = 10
    static let actionVerticalPadding: CGFloat = 6
    static let noticeStackSpacing: CGFloat = 8
    static let overlayBottomPaddingWithControls: CGFloat = 106
    static let overlayBottomPaddingWithoutControls: CGFloat = 20
    static func sponsorBottomClearance(
        contentBottomInset: CGFloat,
        fullscreenBottomInset: CGFloat = 0,
        controlsBottomLift: CGFloat = 0,
        showsActivePlaybackControls: Bool,
        hasActiveSeekUndo: Bool = false
    ) -> CGFloat {
        let base = showsActivePlaybackControls ? overlayBottomPaddingWithControls : overlayBottomPaddingWithoutControls
        let seekUndoLift: CGFloat = (showsActivePlaybackControls && hasActiveSeekUndo)
            ? (touchMinHeight + noticeStackSpacing) : 0
        return max(0, max(contentBottomInset, fullscreenBottomInset)) + controlsBottomLift + base + seekUndoLift
    }
}

nonisolated enum PlayerSeekUndoPresentation {
    static func timestampText(for seconds: Double) -> String {
        guard seconds.isFinite else { return "00:00" }
        let clamped = Int(min(max(seconds, 0).rounded(), Double(Int32.max)))
        return BiliFormatters.clockDuration(clamped, padLeadingMinutes: true)
    }
    static func returnTitle(for seconds: Double) -> String {
        "回到 \(timestampText(for: seconds))"
    }
}

struct PlayerActionNoticeCapsule: View {
    let systemImage: String
    let message: String
    var actionTitle: String? = nil
    var actionAccessibilityLabel: String? = nil
    var actionAccessibilityIdentifier: String? = nil
    var onAction: (() -> Void)? = nil
    var onPrimaryTap: (() -> Void)? = nil
    private var hasTrailingAction: Bool { actionTitle != nil && onAction != nil }
    private var isInteractive: Bool { hasTrailingAction || onPrimaryTap != nil }
    private var capsuleContent: some View {
        HStack(spacing: PlayerActionNoticeStyle.iconMessageSpacing) {
            Image(systemName: systemImage)
                .font(.caption.weight(.bold))
                .accessibilityHidden(true)
            Text(message)
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
            if let actionTitle, let onAction {
                Color.white.opacity(PlayerActionNoticeStyle.dividerOpacity)
                    .frame(width: PlayerActionNoticeStyle.dividerWidth, height: PlayerActionNoticeStyle.dividerHeight)
                    .accessibilityHidden(true)
                Button(action: onAction) {
                    Text(actionTitle)
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, PlayerActionNoticeStyle.actionHorizontalPadding)
                        .padding(.vertical, PlayerActionNoticeStyle.actionVerticalPadding)
                        .background(Color.white.opacity(PlayerActionNoticeStyle.actionBackgroundOpacity), in: Capsule())
                        .frame(minHeight: PlayerActionNoticeStyle.touchMinHeight)
                        .contentShape(Rectangle())
                        .padding(.vertical, -2)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(actionAccessibilityLabel ?? actionTitle)
                .modifier(OptionalAccessibilityIdentifierModifier(identifier: actionAccessibilityIdentifier))
            }
        }
        .foregroundStyle(.white)
        .padding(.leading, PlayerActionNoticeStyle.leadingPadding)
        .padding(.trailing, hasTrailingAction
            ? PlayerActionNoticeStyle.trailingPaddingWithAction
            : PlayerActionNoticeStyle.trailingPaddingWithoutAction)
        .frame(minHeight: PlayerActionNoticeStyle.glassMinHeight)
        .biliPlayerLegibleClearGlass(interactive: isInteractive, in: Capsule())
        .frame(minHeight: PlayerActionNoticeStyle.touchMinHeight)
    }
    var body: some View {
        if !hasTrailingAction, let onPrimaryTap {
            Button(action: onPrimaryTap) {
                capsuleContent.contentShape(Capsule())
            }
            .buttonStyle(.plain)
        } else {
            capsuleContent
        }
    }
}

private struct OptionalAccessibilityIdentifierModifier: ViewModifier {
    let identifier: String?
    func body(content: Content) -> some View {
        if let identifier, !identifier.isEmpty {
            content.accessibilityIdentifier(identifier)
        } else {
            content
        }
    }
}

/// The existing row remains unchanged in size. A full touch target fits only
/// within a measured free gap, clear of neighboring buttons and the slider.
nonisolated enum PlayerSeekUndoPlacementPolicy {
    // Reserve a conservative gap for long timestamps; the glass itself
    // follows the actual icon and text width instead of filling this budget.
    static let reservedPillWidth: CGFloat = 132
    static let touchHeight: CGFloat = 44
    static let minimumGapWidth: CGFloat = reservedPillWidth + 16
    static let fallbackClearance: CGFloat = 16
    static func canUseControlRowGap(width: CGFloat, hasCenterAccessory: Bool, rowHeight: CGFloat,
        verticalSpacing: CGFloat, sliderBottomHitOverflow: CGFloat) -> Bool {
        !hasCenterAccessory && width >= minimumGapWidth
            && verticalSpacing >= max(0, (touchHeight - rowHeight) / 2) + sliderBottomHitOverflow
    }
}

struct PlayerNativePlaybackControlsActions {
    let onScrubStart: (Double) -> Void
    let onScrubChanged: (Double) -> Void
    let onScrubEnded: (Double) -> Void
    let onScrubCancelled: () -> Void
    var onFineScrubScaleChanged: ((Double) -> Void)? = nil
    var onHoverProgressChanged: ((Double?) -> Void)? = nil
    let onTogglePlayback: () -> Void
    let onToggleDanmaku: () -> Void
    let onToggleFullscreen: () -> Void
    var seekUndoScope: (() -> PlayerSeekUndoScope?)? = nil
    var onUndoSeek: ((Double) -> Void)? = nil
    var onSeekUndoVisibilityChanged: ((Bool) -> Void)? = nil
}


struct PlayerNativeTimeLabel: View {
    @ObservedObject var clock: NativeControlClock
    let metrics: PlayerNativeControlMetrics
    private var currentText: String { BiliFormatters.duration(Int(clock.displayCurrentTime.rounded())) }
    private var fullTimeText: String {
        guard let duration = clock.nativeControlDuration, duration > 0 else { return "\(currentText) / --:--" }
        return "\(currentText) / \(BiliFormatters.duration(Int(duration.rounded())))"
    }
    var body: some View {
        ViewThatFits(in: .horizontal) {
            Text(fullTimeText)
            Text(currentText)
        }.font(metrics.timeFont).biliLiquidGlassForeground(shadowOpacity: 0.20).lineLimit(1).minimumScaleFactor(0.82)
            .accessibilityLabel("播放时间 \(fullTimeText)")
    }
}

struct PlayerNativeEdgeTimestampLabel: View {
    enum Kind {
        case current
        case duration
    }
    let clock: NativeControlClock
    let metrics: PlayerNativeControlMetrics
    let kind: Kind
    let isEmphasized: Bool
    var body: some View {
        switch kind {
        case .current:
            PlayerNativeCurrentTimestampLabel(clock: clock, metrics: metrics, isEmphasized: isEmphasized)
        case .duration:
            PlayerNativeDurationTimestampLabel(clock: clock, metrics: metrics, isEmphasized: isEmphasized)
        }
    }
}

private struct PlayerNativeCurrentTimestampLabel: View {
    @ObservedObject var clock: NativeControlClock
    let metrics: PlayerNativeControlMetrics
    let isEmphasized: Bool
    var body: some View {
        SharedPlayerEdgeTimeLabel(
            text: BiliFormatters.duration(Int(clock.displayCurrentTime.rounded())),
            current: true,
            emphasized: isEmphasized,
            metrics: metrics
        )
    }
}

#if os(iOS)
private struct PlayerNativeDurationTimestampLabel: View {
    let clock: NativeControlClock
    let metrics: PlayerNativeControlMetrics
    let isEmphasized: Bool
    @State private var durationText: String

    init(clock: NativeControlClock, metrics: PlayerNativeControlMetrics, isEmphasized: Bool) {
        self.clock = clock
        self.metrics = metrics
        self.isEmphasized = isEmphasized
        let text: String
        if let duration = clock.nativeControlDuration, duration > 0 {
            text = BiliFormatters.duration(Int(duration.rounded()))
        } else {
            text = "--:--"
        }
        _durationText = State(initialValue: text)
    }

    var body: some View {
        SharedPlayerEdgeTimeLabel(text: durationText, current: false, emphasized: isEmphasized, metrics: metrics)
            .onReceive(
                clock.$duration
                    .map { duration -> String in
                        guard let duration, duration > 0 else { return "--:--" }
                        return BiliFormatters.duration(Int(duration.rounded()))
                    }
                    .removeDuplicates()
            ) { next in
                if durationText != next { durationText = next }
            }
    }
}
#else
private struct PlayerNativeDurationTimestampLabel: View {
    @ObservedObject var clock: NativeControlClock
    let metrics: PlayerNativeControlMetrics
    let isEmphasized: Bool
    private var displayText: String {
        guard let duration = clock.nativeControlDuration, duration > 0 else { return "--:--" }
        return BiliFormatters.duration(Int(duration.rounded()))
    }
    var body: some View {
        SharedPlayerEdgeTimeLabel(text: displayText, current: false, emphasized: isEmphasized, metrics: metrics)
    }
}
#endif

extension EnvironmentValues {
    @Entry var playerFullscreenToggleOverride: PlayerFullscreenToggleOverride? = nil
    @Entry var playerPortraitFeedEntry: PlayerPortraitFeedEntry? = nil
    /// Shown above the progress bar with the other controls, e.g. the portrait player's uploader row.
    @Entry var playerControlsTopAccessory: AnyView? = nil
    /// Leading accessory in the native playback button row.
    @Entry var playerControlsLeadingAccessory: AnyView? = nil
    /// Only the optional chapter chip yields width before the existing controls.
    @Entry var playerControlsLeadingAccessoryYieldsWidth = false
    /// Narrow-window chapter fallback, beside the existing progress track rather than in a new row.
    @Entry var playerControlsProgressLeadingAccessory: AnyView? = nil
    @Entry var playerControlsBottomAccessory: AnyView? = nil
    /// The fullscreen shelf keeps the existing progress and tab identity while
    /// the remaining transport buttons fade without reflowing their layout.
    @Entry var playerShelfHidesOtherTransportActions = false
    @Entry var playerShelfDisablesProgress = false
    @Entry var playerShelfFadesProgress: Bool? = nil
    @Entry var playerReportsProgressBounds = true
    /// Hides the trailing fullscreen/collapse button when collapse already lives in the top-leading bar.
    @Entry var playerHidesFullscreenToggle = false
    /// Hides the entire playback button row (e.g. portrait swipe-feed mode where actions live in top/bottom toolbars).
    @Entry var playerHidesControlButtonRow = false
    /// Uses a refined 3.5 pt idle hairline track (expanding to 8 pt while scrubbing) in portrait feed playback.
    @Entry var playerProgressCompactTrack = false
}

/// The detail player's 竖屏 button next to fullscreen (Issue #78).
struct PlayerPortraitFeedEntry {
    let action: () -> Void
}

/// Same size as the other round buttons, so the row keeps its width on every iPhone. The symbol is the
/// official client's: four corner brackets around a portrait rectangle.
struct PlayerPortraitFeedEntryButton: View {
    let metrics: PlayerNativeControlMetrics
    let action: () -> Void
    var body: some View {
        Button {
            NativePlayerTactile.light()
            action()
        } label: {
            PlayerPortraitFeedEntrySymbol(
                width: (metrics.iconSize * 0.92).rounded(), height: (metrics.iconSize * 1.2).rounded()
            ).frame(width: metrics.controlHeight, height: metrics.controlHeight)
                .biliLiquidGlassForeground(shadowOpacity: 0.20)
        }.biliPlayerCompactGlassCircle(metrics: metrics)
            .accessibilityLabel("竖屏播放").accessibilityHint("全屏竖着播放，上下滑动切换视频")
            .accessibilityIdentifier("ui.player.portraitFeed.enter")
    }
}

struct PlayerPortraitFeedEntrySymbol: View {
    let width, height: CGFloat
    var body: some View {
        let arm = min(width, height) * 0.4
        Path { path in
            path.move(to: CGPoint(x: 0, y: arm))
            path.addLine(to: .zero)
            path.addLine(to: CGPoint(x: arm, y: 0))
            path.move(to: CGPoint(x: width - arm, y: 0))
            path.addLine(to: CGPoint(x: width, y: 0))
            path.addLine(to: CGPoint(x: width, y: arm))
            path.move(to: CGPoint(x: width, y: height - arm))
            path.addLine(to: CGPoint(x: width, y: height))
            path.addLine(to: CGPoint(x: width - arm, y: height))
            path.move(to: CGPoint(x: arm, y: height))
            path.addLine(to: CGPoint(x: 0, y: height))
            path.addLine(to: CGPoint(x: 0, y: height - arm))
        }.stroke(style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
            .frame(width: width, height: height).accessibilityHidden(true)
    }
}

nonisolated enum PlayerPortraitFeedEntryLayoutPolicy {
    /// With the extra button the row tightens its gaps, so it fits a 375 pt wide iPhone with the quality and
    /// subtitle controls showing.
    static let maximumRowSpacing: CGFloat = 8
    static func rowSpacing(controlSpacing: CGFloat, showsEntry: Bool) -> CGFloat {
        showsEntry ? min(controlSpacing, maximumRowSpacing) : controlSpacing
    }
}


struct PlayerNativeControlButtonRow: View {
    @Environment(\.playerControlsLeadingAccessory) private var envControlsLeadingAccessory
    @Environment(\.playerControlsLeadingAccessoryYieldsWidth) private var leadingAccessoryYieldsWidth
    @Environment(\.playerFullscreenToggleOverride) private var fullscreenToggleOverride
    @Environment(\.playerPortraitFeedEntry) private var portraitFeedEntry
    @Environment(\.playerHidesFullscreenToggle) private var hidesFullscreenToggle
    @Environment(\.playerShelfHidesOtherTransportActions) private var shelfHidesOtherActions
    let clock: NativeControlClock
    let metrics: PlayerNativeControlMetrics
    let layout: BiliPlayerControlLayout
    var allowsPlay = true
    let isPlaying, isDanmakuEnabled, showsDanmakuButton, canToggleFullscreen, isFullscreenActive: Bool
    var controlsLeadingAccessory: AnyView? = nil
    let controlsAccessory, controlsCenterAccessory: AnyView?
    var hidesTimeLabel = false
    let actions: PlayerNativePlaybackControlsActions
    private var showsPortraitFeedEntry: Bool {
        canToggleFullscreen && !isFullscreenActive && portraitFeedEntry != nil
    }
    var body: some View {
        SharedVideoTransportControls(metrics: metrics, spacing: PlayerPortraitFeedEntryLayoutPolicy.rowSpacing(
            controlSpacing: metrics.controlSpacing, showsEntry: showsPortraitFeedEntry),
            yieldsWidth: leadingAccessoryYieldsWidth,
            isPlaying: isPlaying, showsPlay: layout.showsPlaybackToggle,
            allowsPlay: allowsPlay, isFullscreen: isFullscreenActive, showsFullscreen: canToggleFullscreen && !hidesFullscreenToggle,
            fullscreenOverride: fullscreenToggleOverride, togglePlay: actions.onTogglePlayback,
            toggleFullscreen: actions.onToggleFullscreen) {
                if let leading = controlsLeadingAccessory ?? envControlsLeadingAccessory {
                    let hitVerticalOverflow = max((44 - metrics.controlHeight) / 2, 0)
                    leading
                        .frame(height: max(metrics.controlHeight, 44))
                        .padding(.vertical, -hitVerticalOverflow)
                        .layoutPriority(leadingAccessoryYieldsWidth ? -1 : 0)
                }
                if layout.showsTimeLabel && !hidesTimeLabel {
                    PlayerNativeTimeLabel(clock: clock, metrics: metrics)
                        .frame(width: metrics.timeLabelWidth, height: metrics.controlHeight)
                        .opacity(shelfHidesOtherActions ? 0 : 1).accessibilityHidden(shelfHidesOtherActions)
                }
                if layout.isLive, let controlsAccessory { controlsAccessory.frame(height: metrics.controlHeight)
                    .opacity(shelfHidesOtherActions ? 0 : 1).allowsHitTesting(!shelfHidesOtherActions).accessibilityHidden(shelfHidesOtherActions) }
            } trailing: {
                if !layout.isLive, let controlsAccessory { controlsAccessory.frame(height: metrics.controlHeight)
                    .opacity(shelfHidesOtherActions ? 0 : 1).allowsHitTesting(!shelfHidesOtherActions).accessibilityHidden(shelfHidesOtherActions) }
                if showsDanmakuButton {
                    PlayerNativeGlassIconButton(
                        systemName: "gear",
                        accessibilityLabel: layout.isLive ? "直播播放设置" : "弹幕设置",
                        assetImageName: layout.isLive ? nil : DanmakuControlIconPolicy.visibilityAssetName(isEnabled: isDanmakuEnabled),
                        accessibilityIdentifier: "ui.player.danmaku.toggle", metrics: metrics,
                        action: actions.onToggleDanmaku)
                        .opacity(shelfHidesOtherActions ? 0 : 1).allowsHitTesting(!shelfHidesOtherActions).accessibilityHidden(shelfHidesOtherActions)
                }
                if showsPortraitFeedEntry, let portraitFeedEntry {
                    PlayerPortraitFeedEntryButton(metrics: metrics, action: portraitFeedEntry.action)
                        .opacity(shelfHidesOtherActions ? 0 : 1).allowsHitTesting(!shelfHidesOtherActions).accessibilityHidden(shelfHidesOtherActions)
                }
            } center: {
                if let controlsCenterAccessory { controlsCenterAccessory.frame(height: metrics.controlHeight) }
            }
    }
}

struct PlayerNativePlaybackControls: View {
    @Environment(\.playerControlsTopAccessory) private var topAccessory
    @Environment(\.playerControlsProgressLeadingAccessory) private var progressLeadingAccessory
    @Environment(\.playerControlsBottomAccessory) private var bottomAccessory
    @Environment(\.playerBottomEdgeButtonRowInsets) private var bottomEdgeButtonRowInsets
    @Environment(\.playerScrubProgressOnlyActive) private var isScrubProgressOnlyActive
    @Environment(\.playerShowsControlButtonRow) private var showsControlButtonRowEnvironment
    @Environment(\.playerHidesControlButtonRow) private var hidesControlButtonRow
    @Environment(\.playerShelfHidesOtherTransportActions) private var shelfHidesOtherActions
    @Environment(\.playerShelfDisablesProgress) private var shelfDisablesProgress
    @Environment(\.playerShelfFadesProgress) private var shelfFadesProgress
    @Environment(\.playerReportsProgressBounds) private var reportsProgressBounds
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let clock: NativeControlClock
    @ObservedObject var seekUndo: PlayerSeekUndoController
    let metrics: PlayerNativeControlMetrics
    let layout: BiliPlayerControlLayout
    var allowsPlay = true
    let canSeek, isPlaying, isDanmakuEnabled, showsDanmakuButton, canToggleFullscreen, isFullscreenActive: Bool
    var controlsLeadingAccessory: AnyView? = nil
    let controlsAccessory, controlsCenterAccessory: AnyView?
    let progressStyle: PlayerNativeProgressStyle
    let actions: PlayerNativePlaybackControlsActions
    private var showsControlButtonRow: Bool { showsControlButtonRowEnvironment && !isScrubProgressOnlyActive }
    private var progressSection: some View {
        let height = progressStyle.usesEdgeToEdgeBottomAlignment
            ? PlayerNativeProgressSlider.bottomEdgeLayoutHeight : metrics.progressControlHeight
        return PlayerNativeProgressSlider(
            clock: clock, canSeek: canSeek, sliderVisualScale: metrics.sliderVisualScale, style: progressStyle,
            onScrubStart: { progress in
                if let scope = actions.seekUndoScope?(), canSeek {
                    seekUndo.begin(time: clock.nativeSeekActualTime, scope: scope)
                }
                actions.onScrubStart(progress)
            }, onScrubChanged: actions.onScrubChanged,
            onScrubEnded: { progress in
                if let scope = actions.seekUndoScope?(), canSeek, let duration = clock.nativeControlDuration {
                    seekUndo.commit(progress: progress, duration: duration, scope: scope)
                } else { seekUndo.cancel() }
                actions.onScrubEnded(progress)
            }, onScrubCancelled: { seekUndo.cancel(); actions.onScrubCancelled() },
            onFineScrubScaleChanged: actions.onFineScrubScaleChanged,
            onHoverProgressChanged: actions.onHoverProgressChanged
        ).frame(maxWidth: .infinity).frame(height: height)
            .transformAnchorPreference(key: PlayerProgressBoundsPreferenceKey.self, value: .bounds) { value, anchor in
                if reportsProgressBounds { value = anchor }
            }
            .accessibilityIdentifier("ui.player.progress").id(ObjectIdentifier(clock))
            .allowsHitTesting(!shelfDisablesProgress).accessibilityHidden(shelfDisablesProgress)
    }
    private var seekUndoEntry: PlayerSeekUndoState.Entry? {
        guard canSeek, let entry = seekUndo.state.entry, entry.scope == actions.seekUndoScope?() else { return nil }
        return entry
    }
    private var showsSeekUndoPill: Bool {
        layout.showsProgress && seekUndoEntry != nil && !isScrubProgressOnlyActive && !shelfHidesOtherActions && actions.onUndoSeek != nil
    }
    private var seekUndoLeadingPadding: CGFloat {
        progressStyle.usesEdgeToEdgeBottomAlignment ? max(14, bottomEdgeButtonRowInsets.leading) : 0
    }
    @ViewBuilder private var seekUndoPill: some View {
        if let entry = seekUndoEntry, !isScrubProgressOnlyActive, let onReturn = actions.onUndoSeek {
            let title = PlayerSeekUndoPresentation.returnTitle(for: entry.originalTime)
            PlayerActionNoticeCapsule(
                systemImage: "arrow.uturn.backward",
                message: title,
                onPrimaryTap: {
                    guard let scope = actions.seekUndoScope?(),
                          let progress = seekUndo.take(duration: clock.nativeControlDuration ?? 0, scope: scope) else { return }
                    NativePlayerTactile.light()
                    onReturn(progress)
                })
            .accessibilityIdentifier("ui.player.seekUndo")
            .accessibilityLabel(title)
            .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96)))
        }
    }
    private func buttonRow(hidesTimeLabel: Bool) -> some View {
        PlayerNativeControlButtonRow(
            clock: clock, metrics: metrics, layout: layout, allowsPlay: allowsPlay, isPlaying: isPlaying, isDanmakuEnabled: isDanmakuEnabled,
            showsDanmakuButton: showsDanmakuButton, canToggleFullscreen: canToggleFullscreen,
            isFullscreenActive: isFullscreenActive, controlsLeadingAccessory: controlsLeadingAccessory,
            controlsAccessory: controlsAccessory, controlsCenterAccessory: controlsCenterAccessory,
            hidesTimeLabel: hidesTimeLabel, actions: actions)
    }
    var body: some View {
        Group {
            if progressStyle.usesEdgeToEdgeBottomAlignment {
                VStack(spacing: 8) {
                    if let topAccessory, !isScrubProgressOnlyActive {
                        topAccessory.frame(maxWidth: metrics.maxChromeWidth ?? .infinity, alignment: .leading).padding(.bottom, 8)
                    }
                    if layout.showsProgress {
                        HStack(spacing: 10) {
                            if let progressLeadingAccessory {
                                progressLeadingAccessory.layoutPriority(-1)
                                    .opacity(isScrubProgressOnlyActive ? 0 : 1)
                                    .allowsHitTesting(!isScrubProgressOnlyActive)
                                    .accessibilityHidden(isScrubProgressOnlyActive)
                            }
                            PlayerNativeEdgeTimestampLabel(
                                clock: clock, metrics: metrics, kind: .current, isEmphasized: isScrubProgressOnlyActive)
                            progressSection
                            PlayerNativeEdgeTimestampLabel(
                                clock: clock, metrics: metrics, kind: .duration,
                                    isEmphasized: isScrubProgressOnlyActive)
                        }.frame(maxWidth: .infinity)
                            .opacity(shelfFadesProgress == true ? 0 : 1)
                            .allowsHitTesting(!shelfDisablesProgress).accessibilityHidden(shelfDisablesProgress)
                    }
                    if !hidesControlButtonRow {
                        // Keep the control button row mounted across scrub progress-only transitions
                        // so UIKit menus, glass surfaces, and shelf tabs are never rebuilt on release.
                        let container = buttonRow(hidesTimeLabel: layout.showsProgress)
                            .opacity(showsControlButtonRow ? 1 : 0)
                            .allowsHitTesting(showsControlButtonRow)
                            .accessibilityHidden(!showsControlButtonRow)
                        if !layout.showsProgress {
                            container.transformAnchorPreference(
                                key: PlayerProgressBoundsPreferenceKey.self, value: .bounds
                            ) { value, anchor in
                                if reportsProgressBounds { value = anchor }
                            }
                        } else { container }
                    }
                    if let bottomAccessory {
                        bottomAccessory.frame(maxWidth: metrics.maxChromeWidth ?? .infinity).padding(.top, 10)
                            .opacity(isScrubProgressOnlyActive ? 0 : 1)
                            .allowsHitTesting(!isScrubProgressOnlyActive)
                            .accessibilityHidden(isScrubProgressOnlyActive)
                    }
                }.frame(maxWidth: metrics.maxTransportChromeWidth ?? .infinity)
                    .frame(width: metrics.embeddedTransportContentWidth)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.leading, bottomEdgeButtonRowInsets.leading)
                    .padding(.trailing, bottomEdgeButtonRowInsets.trailing)
                    .padding(.bottom, bottomEdgeButtonRowInsets.bottom).frame(maxWidth: .infinity)
            } else {
                VStack(spacing: metrics.stackSpacing) {
                    if let topAccessory, !isScrubProgressOnlyActive {
                        topAccessory.frame(maxWidth: metrics.maxChromeWidth ?? .infinity, alignment: .leading)
                    }
                    if layout.showsProgress {
                        progressSection.opacity(shelfFadesProgress == true ? 0 : 1)
                    }
                    if !hidesControlButtonRow {
                        buttonRow(hidesTimeLabel: false)
                            .opacity(showsControlButtonRow ? 1 : 0)
                            .allowsHitTesting(showsControlButtonRow)
                            .accessibilityHidden(!showsControlButtonRow)
                    }
                    if let bottomAccessory {
                        bottomAccessory.frame(maxWidth: metrics.maxChromeWidth ?? .infinity).padding(.top, 6)
                            .opacity(isScrubProgressOnlyActive ? 0 : 1)
                            .allowsHitTesting(!isScrubProgressOnlyActive)
                            .accessibilityHidden(isScrubProgressOnlyActive)
                    }
                }.frame(maxWidth: metrics.maxTransportChromeWidth ?? .infinity).frame(maxWidth: .infinity,
                    alignment: .center)
            }
        }.frame(maxWidth: .infinity).biliLiquidGlassForeground(shadowOpacity: 0.20).controlSize(.mini)
            // Always match SponsorBlock skip notice placement above the controls
            // bar at bottom-leading. Overlay placement never alters VStack height.
            .overlay(alignment: .topLeading) {
                if showsSeekUndoPill {
                    seekUndoPill
                        .padding(.leading, seekUndoLeadingPadding)
                        .offset(y: -PlayerSeekUndoPlacementPolicy.touchHeight
                            - PlayerSeekUndoPlacementPolicy.fallbackClearance)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: showsSeekUndoPill)
            .onChange(of: seekUndoEntry != nil, initial: true) { _, active in
                actions.onSeekUndoVisibilityChanged?(active)
            }
            .onChange(of: actions.seekUndoScope?()) { _, scope in
                // A temporary non-seekable/hidden surface does not change media
                // ownership. Generation changes reset at the clock owner; a
                // different valid scope must still invalidate the old entry.
                if let scope, let entry = seekUndo.state.entry, entry.scope != scope { seekUndo.reset() }
            }
            .onDisappear {
                // The progress-only surface can be replaced by the full controls
                // after a drag. Keep the clock-owned undo until expiry or scope
                // invalidation; the slider itself cancels an unfinished scrub.
                actions.onSeekUndoVisibilityChanged?(false)
            }
    }
}

enum PlayerNativeProgressScrubCalculator {
    static let halfSpeedLiftThreshold: CGFloat = 32
    static let quarterSpeedLiftThreshold: CGFloat = 64
    static func progress(locationX: CGFloat, width: CGFloat) -> Double {
        width > 0 ? min(max(Double(locationX / width), 0), 1) : 0
    }
    static func fineScrubScale(verticalLift: CGFloat) -> Double {
        if verticalLift >= quarterSpeedLiftThreshold { return 0.25 }
        return verticalLift >= halfSpeedLiftThreshold ? 0.5 : 1.0
    }
    static func adjustedProgress(
        anchorProgress: Double, anchorX: CGFloat, currentX: CGFloat, width: CGFloat, scale: Double) -> Double {
        guard width > 0 else { return 0 }
        return min(max(anchorProgress + Double((currentX - anchorX) / width) * scale, 0), 1)
    }
}

struct PlayerNativeProgressScrubbingState {
    var editingProgress = 0.0
    var isEditing = false
    var hasReportedScrubStart = false
    private var lastReportedChangeProgress: Double?
    mutating func beginScrub(at progress: Double, canSeek: Bool, onScrubStart: (Double) -> Void) {
        guard canSeek else { return }
        let clamped = min(max(progress, 0), 1)
        isEditing = true
        editingProgress = clamped
        guard !hasReportedScrubStart else { return }
        hasReportedScrubStart = true
        lastReportedChangeProgress = nil
        onScrubStart(clamped)
    }
    mutating func finishScrub(at progress: Double, canSeek: Bool, onScrubEnded: (Double) -> Void) {
        guard canSeek else { return }
        let clamped = min(max(progress, 0), 1)
        editingProgress = clamped
        reset()
        onScrubEnded(clamped)
    }
    mutating func shouldReportChange(at progress: Double, minimumDelta: Double) -> Bool {
        let clamped = min(max(progress, 0), 1)
        if let last = lastReportedChangeProgress, abs(clamped - last) < minimumDelta { return false }
        lastReportedChangeProgress = clamped
        return true
    }
    mutating func reset() {
        hasReportedScrubStart = false
        isEditing = false
        lastReportedChangeProgress = nil
    }
}

extension EnvironmentValues {
    @Entry var playerProtectsLandscapeBottomProgress = false
}

/** A protected progress control previews only after a deliberate horizontal drag.
    The explicit visible controls retain release-only taps. The screen-edge hairline
    requires a confirmed horizontal drag; release alone can never start one. */
nonisolated enum PlayerProtectedProgressIntent: Equatable {
    case pending, pendingMoved, horizontal, rejected
    mutating func update(_ translation: CGSize) {
        guard self == .pending || self == .pendingMoved else { return }
        let x = abs(translation.width), y = abs(translation.height)
        if x >= 8, x >= 1.5 * y { self = .horizontal }
        else if y >= 6, y >= x { self = .rejected }
        else if hypot(x, y) > 3 || y > 1.5 || y > x + 0.5 { self = .pendingMoved }
    }
    func permitsTap(_ translation: CGSize) -> Bool {
        let x = abs(translation.width), y = abs(translation.height)
        return self == .pending && hypot(x, y) <= 3 && y <= 1.5 && y <= x + 0.5
    }
    mutating func permitsCommitOnRelease(_ translation: CGSize, requiresIntentionalDrag: Bool) -> Bool {
        if requiresIntentionalDrag { return self == .horizontal }
        update(translation)
        return self == .horizontal || permitsTap(translation)
    }
}

struct PlayerNativeProgressGestureCaptureLayer: View {
    private struct FineScrubSession {
        var anchorProgress: Double
        var anchorX, startY: CGFloat
        var scale: Double
    }
    let isEnabled: Bool
    var verticalHitPadding: CGFloat = -8
    var bottomHitPaddingOverride: CGFloat? = nil
    var usesFineScrubbing = false
    var requiresIntentionalDrag = false
    @Environment(\.playerProtectsLandscapeBottomProgress) private var protectsLandscapeProgress
    var onScrubCancelled: (() -> Void)? = nil
    let onScrubChanged: (Double) -> Void
    let onScrubEnded: (Double) -> Void
    var onFineScrubScaleChanged: ((Double) -> Void)? = nil
    @State private var activeFineScrubSession: FineScrubSession?
    @State private var hasActiveUnprotectedScrub = false
    @State private var protectedIntent = PlayerProtectedProgressIntent.pending
    @GestureState private var touchActive = false
    private var usesEdgeDragOnly: Bool { protectsLandscapeProgress && requiresIntentionalDrag }
    var body: some View {
        GeometryReader { proxy in
            Color.clear.contentShape(Rectangle()).gesture(
                // A small activation slop gives system edge gestures room to begin.
                // The existing 8 pt horizontal intent threshold is unchanged.
                DragGesture(minimumDistance: usesEdgeDragOnly ? 6 : 0)
                    .updating($touchActive) { _, active, _ in active = true }
                    .onChanged { value in
                        guard isEnabled else { return }
                        if protectsLandscapeProgress {
                            protectedIntent.update(value.translation)
                            guard protectedIntent == .horizontal else { return }
                        } else {
                            hasActiveUnprotectedScrub = true
                        }
                        onScrubChanged(resolvedScrubChangedProgress(for: value, width: proxy.size.width))
                    }.onEnded { value in
                        defer {
                            protectedIntent = .pending
                            hasActiveUnprotectedScrub = false
                        }
                        if isEnabled {
                            if protectsLandscapeProgress {
                                guard protectedIntent.permitsCommitOnRelease(value.translation,
                                    requiresIntentionalDrag: usesEdgeDragOnly) else {
                                    activeFineScrubSession = nil
                                    onFineScrubScaleChanged?(1.0)
                                    return
                                }
                                // Only the explicit progress control permits a release-only tap.
                                // A pinned edge drag must already have delivered horizontal updates.
                                if activeFineScrubSession == nil {
                                    onScrubChanged(resolvedScrubChangedProgress(for: value, width: proxy.size.width))
                                }
                            }
                            onScrubEnded(resolvedScrubEndedProgress(for: value, width: proxy.size.width))
                        } else {
                            activeFineScrubSession = nil
                            onFineScrubScaleChanged?(1.0)
                        }
                    }
            ).allowsHitTesting(isEnabled)
        }.padding(.top, verticalHitPadding)
            .padding(.bottom, protectsLandscapeProgress ? 0 : (bottomHitPaddingOverride ?? verticalHitPadding))
            .onChange(of: touchActive) { _, active in
                guard !active else { return }
                if protectsLandscapeProgress {
                    // A system-cancelled drag does not get onEnded. Defer across that
                    // normal release callback, then roll back only a still-active drag.
                    DispatchQueue.main.async {
                        guard !touchActive, protectedIntent != .pending else { return }
                        if protectedIntent == .horizontal { onScrubCancelled?() }
                        protectedIntent = .pending
                        activeFineScrubSession = nil
                        onFineScrubScaleChanged?(1.0)
                    }
                } else if hasActiveUnprotectedScrub || activeFineScrubSession != nil {
                    DispatchQueue.main.async {
                        // Ordinary release cleared the active session in onEnded. A cancelled
                        // drag lost its onEnded: unwind the scrub without committing a seek.
                        guard !touchActive, hasActiveUnprotectedScrub || activeFineScrubSession != nil else { return }
                        hasActiveUnprotectedScrub = false
                        activeFineScrubSession = nil
                        onFineScrubScaleChanged?(1.0)
                        onScrubCancelled?()
                    }
                }
            }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled {
                    protectedIntent = .pending
                    hasActiveUnprotectedScrub = false
                    activeFineScrubSession = nil
                    onFineScrubScaleChanged?(1.0)
                }
            }
            .onDisappear {
                protectedIntent = .pending
                hasActiveUnprotectedScrub = false
                activeFineScrubSession = nil
                onFineScrubScaleChanged?(1.0)
            }
    }
    private func resolvedScrubChangedProgress(for value: DragGesture.Value, width: CGFloat) -> Double {
        guard usesFineScrubbing else {
            return PlayerNativeProgressScrubCalculator.progress(locationX: value.location.x, width: width)
        }
        var session = activeFineScrubSession
            ?? FineScrubSession(anchorProgress: PlayerNativeProgressScrubCalculator.progress(
                    locationX: value.startLocation.x, width: width),
                anchorX: value.startLocation.x, startY: value.startLocation.y, scale: 1.0)
        let newScale = PlayerNativeProgressScrubCalculator.fineScrubScale(
            verticalLift: max(0, session.startY - value.location.y))
        let current = PlayerNativeProgressScrubCalculator.adjustedProgress(
            anchorProgress: session.anchorProgress, anchorX: session.anchorX, currentX: value.location.x, width: width,
            scale: session.scale)
        if newScale != session.scale {
            session.anchorProgress = current
            session.anchorX = value.location.x
            session.scale = newScale
            onFineScrubScaleChanged?(newScale)
            NativePlayerTactile.light()
        }
        activeFineScrubSession = session
        return current
    }
    private func resolvedScrubEndedProgress(for value: DragGesture.Value, width: CGFloat) -> Double {
        defer {
            activeFineScrubSession = nil
            onFineScrubScaleChanged?(1.0)
        }
        guard usesFineScrubbing, let session = activeFineScrubSession else {
            return PlayerNativeProgressScrubCalculator.progress(locationX: value.location.x, width: width)
        }
        return PlayerNativeProgressScrubCalculator.adjustedProgress(
            anchorProgress: session.anchorProgress, anchorX: session.anchorX, currentX: value.location.x, width: width,
            scale: session.scale)
    }
}


nonisolated struct PlayerSlideDetents: Equatable, Sendable {
    enum DetentEvent: Equatable, Sendable {
        case none
        case tick
        case endStop
    }
    static let endStopEpsilon: Double = 0.0005
    static let bucketSize: Double = 0.1
    private(set) var origin: Double
    private var lastBucket: Int
    private var lastSideOfOrigin: Int
    private var isAtLowerBound: Bool
    private var isAtUpperBound: Bool
    init(origin: Double) {
        let clamped = Self.clamp(origin)
        self.origin = clamped
        self.lastBucket = Self.bucket(for: clamped)
        self.lastSideOfOrigin = 0
        self.isAtLowerBound = clamped <= Self.endStopEpsilon
        self.isAtUpperBound = clamped >= 1.0 - Self.endStopEpsilon
    }
    mutating func update(progress: Double) -> DetentEvent {
        let clamped = Self.clamp(progress)
        let atLower = clamped <= Self.endStopEpsilon
        let atUpper = clamped >= 1.0 - Self.endStopEpsilon
        let nextBucket = Self.bucket(for: clamped)
        let nextSide: Int
        if clamped < origin - Self.endStopEpsilon {
            nextSide = -1
        } else if clamped > origin + Self.endStopEpsilon {
            nextSide = 1
        } else {
            nextSide = 0
        }
        let hitLowerStop = atLower && !isAtLowerBound
        let hitUpperStop = atUpper && !isAtUpperBound
        let crossedBucket = nextBucket != lastBucket
        let crossedOrigin = lastSideOfOrigin != 0 && nextSide != lastSideOfOrigin
        isAtLowerBound = atLower
        isAtUpperBound = atUpper
        lastBucket = nextBucket
        if nextSide != 0 || lastSideOfOrigin != 0 {
            lastSideOfOrigin = nextSide
        }
        if hitLowerStop || hitUpperStop {
            return .endStop
        }
        if crossedBucket || crossedOrigin {
            return .tick
        }
        return .none
    }
    private static func clamp(_ value: Double) -> Double {
        value.isFinite ? min(max(value, 0), 1) : 0
    }
    private static func bucket(for clamped: Double) -> Int {
        min(max(Int(((clamped / bucketSize) + 1e-9).rounded(.down)), 0), 9)
    }
}

@MainActor enum PlayerSlideDetentHaptics {
#if os(macOS)
    static func prepare() {}
    static func play(_ event: PlayerSlideDetents.DetentEvent) {
        if event != .none { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
    }
#else
    private static let selectionGenerator = UISelectionFeedbackGenerator()
    private static let rigidGenerator = UIImpactFeedbackGenerator(style: .rigid)
    static func prepare() {
        selectionGenerator.prepare()
        rigidGenerator.prepare()
    }
    static func play(_ event: PlayerSlideDetents.DetentEvent) {
        switch event {
        case .none: break
        case .tick:
            selectionGenerator.selectionChanged()
            selectionGenerator.prepare()
        case .endStop:
            rigidGenerator.impactOccurred(intensity: 0.8)
            rigidGenerator.prepare()
        }
    }
#endif
}


enum PlayerNativeProgressStyle: Equatable {
    case standard
    case telegram
    case bottomEdgeHairline
    var usesEdgeToEdgeBottomAlignment: Bool { self == .bottomEdgeHairline }
}

nonisolated enum PlayerProgressAccessibilityFormatter {
    static func accessibilityValue(progress: Double, duration: TimeInterval?) -> String {
        let clampedProgress = progress.isFinite ? min(max(progress, 0), 1) : 0
        let percent = Int((clampedProgress * 100).rounded())
        guard let duration, duration.isFinite, duration > 0 else {
            return "\(percent)%"
        }
        let currentSeconds = max(0, Int((clampedProgress * duration).rounded()))
        let totalSeconds = max(1, Int(duration.rounded()))
        return "\(formatTimestamp(currentSeconds)) / \(formatTimestamp(totalSeconds))（\(percent)%）"
    }
    static func formatTimestamp(_ totalSeconds: Int) -> String {
        let clamped = max(0, totalSeconds)
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let seconds = clamped % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
            : String(format: "%02d:%02d", minutes, seconds)
    }
}

nonisolated enum PlayerNativeProgressTrackStylePolicy {
    static let idlePlayedOpacity: Double = 0.56
    static let editingPlayedOpacity: Double = 0.84
    static let highContrastIdlePlayedOpacity: Double = 0.86
    static let highContrastEditingPlayedOpacity: Double = 0.98
    static let compactHairlineUnplayedOpacity: Double = 0.22

    static func usesClearGlassTrack(style: PlayerNativeProgressStyle, usesCompactTrack: Bool, isEditing: Bool) -> Bool {
        switch style {
        case .bottomEdgeHairline: !usesCompactTrack || isEditing
        case .telegram: true
        case .standard: false
        }
    }

    static func unplayedTrackOpacity(style: PlayerNativeProgressStyle, usesCompactTrack: Bool, isEditing: Bool) -> Double {
        if usesClearGlassTrack(style: style, usesCompactTrack: usesCompactTrack, isEditing: isEditing) {
            return 0
        }
        return style == .bottomEdgeHairline ? compactHairlineUnplayedOpacity : 0.28
    }

    static func playedTrackOpacity(isEditing: Bool, highContrast: Bool) -> Double {
        if highContrast {
            return isEditing ? highContrastEditingPlayedOpacity : highContrastIdlePlayedOpacity
        }
        return isEditing ? editingPlayedOpacity : idlePlayedOpacity
    }
}

private struct PlayerNativeProgressTrackBackdrop: View, Equatable {
    let width: CGFloat
    let height: CGFloat
    let unplayedOpacity: Double
    let usesClearGlass: Bool
    let isEditing: Bool
    let drawsShadow: Bool
    var body: some View {
        Capsule()
            .fill(unplayedOpacity > 0 ? Color.white.opacity(unplayedOpacity) : Color.clear)
            .frame(width: max(0, width), height: height)
            // Keep interactive constant so scrubbing does not reconfigure the Liquid Glass backdrop layer.
            .biliPlayerClearGlass(interactive: true, in: Capsule(), isEnabled: usesClearGlass)
            .environment(\.colorScheme, .dark)
            .shadow(
                color: drawsShadow ? Color.black.opacity(isEditing ? 0.22 : 0.12) : .clear,
                radius: drawsShadow ? (isEditing ? 5 : 2) : 0,
                y: drawsShadow ? (isEditing ? 1.5 : 0.5) : 0)
    }
}

@MainActor private struct PlayerProgressScrubSession {
    var scrubbingState = PlayerNativeProgressScrubbingState()
    var hasDeliveredScrubStart = false
    var slideDetents: PlayerSlideDetents?

    mutating func update(
        at progress: Double, canSeek: Bool, updatesEditingProgress: Bool,
        onBegin: (() -> Void)? = nil, onScrubStart: (Double) -> Void, onScrubChanged: (Double) -> Void
    ) {
        var didBegin = false
        scrubbingState.beginScrub(at: progress, canSeek: canSeek, onScrubStart: { startProgress in
            didBegin = true
            onBegin?()
            slideDetents = PlayerSlideDetents(origin: startProgress)
            PlayerSlideDetentHaptics.prepare()
            NativePlayerTactile.light()
            onScrubStart(startProgress)
            hasDeliveredScrubStart = true
        })
        if !didBegin, hasDeliveredScrubStart, scrubbingState.shouldReportChange(at: progress, minimumDelta: 0.001) {
            if updatesEditingProgress {
                scrubbingState.editingProgress = PlayerNativeProgressSlider.clampedProgress(progress)
            }
            if var detents = slideDetents {
                let event = detents.update(progress: progress)
                slideDetents = detents
                if event != .none { PlayerSlideDetentHaptics.play(event) }
            }
            onScrubChanged(progress)
        }
    }

    mutating func finish(
        at progress: Double, canSeek: Bool, onScrubStart: (Double) -> Void, onScrubEnded: (Double) -> Void,
        onEnd: (() -> Void)? = nil
    ) {
        let shouldHaptic = scrubbingState.isEditing && canSeek
        if canSeek, !hasDeliveredScrubStart {
            onScrubStart(scrubbingState.isEditing ? scrubbingState.editingProgress : progress)
        }
        hasDeliveredScrubStart = false
        slideDetents = nil
        scrubbingState.finishScrub(at: progress, canSeek: canSeek, onScrubEnded: onScrubEnded)
        onEnd?()
        if shouldHaptic { NativePlayerTactile.light() }
    }

    mutating func cancel(onEnd: (() -> Void)? = nil, onScrubCancelled: () -> Void) {
        let wasEditing = scrubbingState.isEditing
        hasDeliveredScrubStart = false
        slideDetents = nil
        scrubbingState.reset()
        onEnd?()
        if wasEditing { onScrubCancelled() }
    }
}

private extension View {
    func playerProgressHover(width: CGFloat, canSeek: Bool, onHoverProgressChanged: ((Double?) -> Void)?) -> some View {
#if os(macOS)
        onContinuousHover { phase in
            guard let onHoverProgressChanged else { return }
            switch phase {
            case .active(let location):
                guard canSeek else { onHoverProgressChanged(nil); return }
                guard width > 0 else { return }
                onHoverProgressChanged(PlayerNativeProgressSlider.clampedProgress(Double(location.x / width)))
            case .ended:
                onHoverProgressChanged(nil)
            }
        }
#else
        self
#endif
    }

    func playerProgressAccessibilityAdjustable(
        canSeek: Bool, duration: Double?, displayProgress: Double,
        onScrubStart: @escaping (Double) -> Void, onScrubChanged: @escaping (Double) -> Void,
        onScrubEnded: @escaping (Double) -> Void
    ) -> some View {
        accessibilityAdjustableAction { direction in
            guard canSeek, let duration, duration > 0 else { return }
            let step = min(max(10.0 / duration, 0.02), 0.10)
            let delta = direction == .increment ? step : -step
            let target = min(max(displayProgress + delta, 0), 1)
            onScrubStart(displayProgress)
            onScrubChanged(target)
            onScrubEnded(target)
        }
    }
}

struct PlayerNativeProgressSlider: View {
    static let bottomEdgeIdleTrackHeight: CGFloat = 8.0
    static let bottomEdgeEditingTrackHeight: CGFloat = 13.0
    static let bottomEdgeLayoutHeight: CGFloat = 28.0
    static let bottomEdgeHitHeight: CGFloat = 44.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.playerScrubProgressOnlyActive) private var isExternallyScrubbing
    @Environment(\.playerProgressCompactTrack) private var usesCompactTrack
    @Environment(\.playerChapterStops) private var chapterStops
    @ObservedObject var clock: NativeControlClock
    let canSeek: Bool
    let sliderVisualScale: CGFloat
    let style: PlayerNativeProgressStyle
    let onScrubStart: (Double) -> Void
    let onScrubChanged: (Double) -> Void
    let onScrubEnded: (Double) -> Void
    let onScrubCancelled: () -> Void
    var onFineScrubScaleChanged: ((Double) -> Void)? = nil
    var onHoverProgressChanged: ((Double?) -> Void)? = nil
    @State private var scrubSession = PlayerProgressScrubSession()
    private var isVisuallyEditing: Bool { scrubSession.scrubbingState.isEditing || isExternallyScrubbing }
    private var effectiveCanSeek: Bool { canSeek && (clock.nativeControlDuration ?? 0) > 0 }
    nonisolated static func clampedProgress(_ progress: Double) -> Double {
        guard progress.isFinite else { return 0 }
        return min(max(progress, 0), 1)
    }
    private var displayProgress: Double {
        Self.clampedProgress(
            scrubSession.scrubbingState.isEditing ? scrubSession.scrubbingState.editingProgress : clock.displayProgress)
    }
    private var trackHeight: CGFloat {
        if usesCompactTrack, style == .bottomEdgeHairline {
            return isVisuallyEditing ? 8.0 : 3.5
        }
        return Self.resolvedTrackHeight(for: style, isEditing: isVisuallyEditing, sliderVisualScale: sliderVisualScale)
    }
    private var thumbDiameter: CGFloat { 16 * min(max(sliderVisualScale / 0.82, 1), 1.15) }
    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                progressTrack(width: proxy.size.width)
                    .overlay { PlayerChapterMarks(stops: chapterStops) }
                if style == .standard {
                    Circle().fill(.white.opacity(0.96)).frame(width: thumbDiameter, height: thumbDiameter)
                        .overlay { Circle().stroke(.white, lineWidth: 0.75) }
                        .shadow(color: .black.opacity(0.34), radius: 4, y: 1.5)
                        .offset(x: Self.thumbLeadingOffset(
                                progress: displayProgress, width: proxy.size.width, thumbDiameter: thumbDiameter)
                        ).opacity(isVisuallyEditing ? 1 : 0.001).allowsHitTesting(false)
                }
                PlayerNativeProgressGestureCaptureLayer(isEnabled: effectiveCanSeek,
                    verticalHitPadding: style.usesEdgeToEdgeBottomAlignment
                        ? -max(Self.bottomEdgeHitHeight - Self.bottomEdgeLayoutHeight - 2, 0) : -8,
                    bottomHitPaddingOverride: style.usesEdgeToEdgeBottomAlignment ? -2 : nil,
                    usesFineScrubbing: true,
                    onScrubCancelled: { scrubSession.cancel(onScrubCancelled: onScrubCancelled) },
                    onScrubChanged: {
                        scrubSession.update(
                            at: $0, canSeek: effectiveCanSeek, updatesEditingProgress: false,
                            onScrubStart: onScrubStart, onScrubChanged: onScrubChanged)
                    },
                    onScrubEnded: {
                        scrubSession.finish(
                            at: $0, canSeek: effectiveCanSeek, onScrubStart: onScrubStart, onScrubEnded: onScrubEnded)
                    },
                    onFineScrubScaleChanged: onFineScrubScaleChanged)
            }.frame(width: proxy.size.width, height: proxy.size.height)
                .playerProgressHover(
                    width: proxy.size.width, canSeek: effectiveCanSeek,
                    onHoverProgressChanged: onHoverProgressChanged)
        }.disabled(!effectiveCanSeek).onChange(of: effectiveCanSeek) { _, canSeek in
                if !canSeek {
                    onHoverProgressChanged?(nil)
                    scrubSession.cancel(onScrubCancelled: onScrubCancelled)
                }
            }.onDisappear {
                onHoverProgressChanged?(nil)
                scrubSession.cancel(onScrubCancelled: onScrubCancelled)
            }
            .transaction { transaction in if !style.usesEdgeToEdgeBottomAlignment { transaction.animation = nil } }
            .accessibilityLabel("播放进度").accessibilityValue(
                PlayerProgressAccessibilityFormatter.accessibilityValue(
                    progress: displayProgress, duration: clock.nativeControlDuration))
            .playerProgressAccessibilityAdjustable(
                canSeek: effectiveCanSeek, duration: clock.nativeControlDuration, displayProgress: displayProgress,
                onScrubStart: onScrubStart, onScrubChanged: onScrubChanged, onScrubEnded: onScrubEnded)
    }
    @ViewBuilder private func progressTrack(width: CGFloat) -> some View {
        let isEditing = isVisuallyEditing
        let highContrast = reduceTransparency || colorSchemeContrast == .increased
        let usesClearGlass = PlayerNativeProgressTrackStylePolicy.usesClearGlassTrack(
            style: style, usesCompactTrack: usesCompactTrack, isEditing: isEditing)
        let unplayedOpacity = PlayerNativeProgressTrackStylePolicy.unplayedTrackOpacity(
            style: style, usesCompactTrack: usesCompactTrack, isEditing: isEditing)
        let playedOpacity = PlayerNativeProgressTrackStylePolicy.playedTrackOpacity(
            isEditing: isEditing, highContrast: highContrast)
        let resolvedPlayedOpacity = (style == .standard && highContrast) ? 0.96 : playedOpacity
        let height = trackHeight
        let clamped = Self.clampedProgress(displayProgress)
        ZStack(alignment: .leading) {
            PlayerNativeProgressTrackBackdrop(
                width: width, height: height, unplayedOpacity: unplayedOpacity,
                usesClearGlass: usesClearGlass, isEditing: isEditing,
                drawsShadow: style == .bottomEdgeHairline
            )
            .equatable()
            Capsule()
                .fill(Color.white.opacity(resolvedPlayedOpacity))
                .frame(width: max(0, width * CGFloat(clamped)), height: height)
                .opacity(clamped > 0 ? 1 : 0)
                .animation(nil, value: clamped)
        }
        .frame(width: max(0, width), height: height, alignment: .leading)
        .animation(style == .bottomEdgeHairline && !reduceMotion ? .snappy(duration: 0.18) : nil, value: isEditing)
        .allowsHitTesting(false)
    }
    static func resolvedTrackHeight(for style: PlayerNativeProgressStyle, isEditing: Bool, sliderVisualScale: CGFloat
    ) -> CGFloat {
        switch style {
        case .bottomEdgeHairline: isEditing ? bottomEdgeEditingTrackHeight : bottomEdgeIdleTrackHeight
        case .telegram: isEditing ? 10 : 8
        case .standard: max(2, 2.5 * sliderVisualScale)
        }
    }
    static func thumbLeadingOffset(progress: Double, width: CGFloat, thumbDiameter: CGFloat) -> CGFloat {
        guard width > 0, thumbDiameter > 0 else { return 0 }
        let proposed = width * CGFloat(min(max(progress, 0), 1)) - thumbDiameter / 2
        return min(max(proposed, 0), max(width - thumbDiameter, 0))
    }
}


enum BiliPlayerControlLayout: Equatable {
    case standard
    case live
    case livePiliPod
    var showsProgress: Bool { self == .standard }
    var showsPlaybackToggle: Bool { self == .standard || self == .livePiliPod }
    var showsTimeLabel: Bool { self == .standard }
    var isLive: Bool { self == .live || self == .livePiliPod }
}


struct PlayerProgressBoundsPreferenceKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = nextValue() ?? value }
}


extension EnvironmentValues {
    @Entry var playerChapterStops: [Double] = []
}

/// Overlays only; the original continuous slider owns every gesture and all scrub math.
struct PlayerChapterMarks: View {
    let stops: [Double]
    var isHairline = false
    var usesMonochromeHighContrast = false
    var body: some View {
        if !stops.isEmpty {
            GeometryReader { proxy in
                let lines = Path { path in
                    var previous: CGFloat = 0
                    for stop in stops {
                        let x = proxy.size.width * CGFloat(stop)
                        guard x - previous >= 4, proxy.size.width - x >= 4 else { continue }
                        path.move(to: CGPoint(x: x, y: 0))
                        path.addLine(to: CGPoint(x: x, y: proxy.size.height))
                        previous = x
                    }
                }
                if isHairline && usesMonochromeHighContrast {
                    lines.stroke(.white.opacity(0.58), lineWidth: 2.5)
                    lines.stroke(.black.opacity(0.84), lineWidth: 1.5)
                } else if isHairline {
                    lines.stroke(.white.opacity(0.85), lineWidth: 1.5)
                } else {
                    lines.stroke(.white.opacity(0.55), lineWidth: 3)
                    lines.stroke(.black.opacity(0.84), lineWidth: 2)
                }
            }.allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}


#if os(macOS)
typealias NativeControlClock = MacPlaybackClockStore
@MainActor private enum NativePlayerTactile {
    static func light() { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
}
extension View {
    func biliLiquidGlassForeground(shadowOpacity: Double = 0.2) -> some View {
        foregroundStyle(.white).shadow(color: .black.opacity(min(max(shadowOpacity,0),1)), radius: 2.5, x: 0, y: 1)
    }

}
#else
typealias NativeControlClock = PlayerPlaybackClock
extension PlayerPlaybackClock {
    var nativeControlDuration: TimeInterval? { duration }
    var nativeSeekActualTime: Double { currentTime }
}
private typealias NativePlayerTactile = Haptics
#endif

enum VideoDetailFullscreenShelfSection: String, CaseIterable, Identifiable {
    case info = "简介", watching = "继续观看", chapters = "章节", episodes = "选集"
    var id: String { rawValue }
}

nonisolated enum PlayerShelfTabAlignmentPolicy {
    static let showsInlineCloseButton = false
    static let tabSpacing: CGFloat = 10
    static let tabHeight: CGFloat = PlayerFullscreenChromeMetricsPolicy.unifiedControlHeight
    static let tabHorizontalPadding: CGFloat = 16
    static let tabToContentSpacing: CGFloat = 16
    static let chapterTabMaxTitleWidth: CGFloat = 132
    static let cardSpacing: CGFloat = 14
    static let cardCornerRadius: CGFloat = 14
    static let cardAspectRatio: CGFloat = 16.0 / 9.0
    static let usesOuterTabWrapper = false
    static func resolvedTabHeight(controlHeight: CGFloat) -> CGFloat {
        guard controlHeight.isFinite, controlHeight > 0 else { return tabHeight }
        return controlHeight
    }
    static func resolvedTabHorizontalPadding(for height: CGFloat) -> CGFloat {
        if height >= PlayerFullscreenChromeMetricsPolicy.unifiedControlHeight { return 18 }
        if height >= 36 { return tabHorizontalPadding }
        return 14
    }
    static func cardWidth(for height: CGFloat) -> CGFloat {
        (max(0, height) * cardAspectRatio).rounded()
    }
    static func orderedSections(
        hasWatching: Bool, hasChapters: Bool, hasEpisodes: Bool
    ) -> [VideoDetailFullscreenShelfSection] {
        var result: [VideoDetailFullscreenShelfSection] = [.info]
        if hasWatching { result.append(.watching) }
        if hasChapters { result.append(.chapters) }
        if hasEpisodes { result.append(.episodes) }
        return result
    }
    static func usesSolidWhiteSelectionPill(isSelected: Bool) -> Bool { isSelected }
    static func collapsedPlaySlotWidth(showsPlay: Bool, controlHeight: CGFloat, spacing: CGFloat) -> CGFloat {
        guard showsPlay else { return 0 }
        return max(0, controlHeight) + max(0, spacing)
    }
    static func resolvedPlaySlotWidth(
        isShelfExpanded: Bool, showsPlay: Bool, controlHeight: CGFloat, spacing: CGFloat
    ) -> CGFloat {
        guard !isShelfExpanded else { return 0 }
        return collapsedPlaySlotWidth(showsPlay: showsPlay, controlHeight: controlHeight, spacing: spacing)
    }
    static func isPageSelected(pageCID: Int, selectedCID: Int?, detailCID: Int?) -> Bool {
        guard let resolvedCID = selectedCID ?? detailCID else { return false }
        return pageCID == resolvedCID
    }
}

nonisolated struct PlayerShelfStreamInfo: Equatable, Sendable {
    let dynamicRange: BiliVideoDynamicRange
    let frameRate: String?
    let audioCodecIdentifier: String?
    init(dynamicRange: BiliVideoDynamicRange = .sdr, frameRate: String? = nil, audioCodecIdentifier: String? = nil) {
        self.dynamicRange = dynamicRange
        self.frameRate = frameRate
        self.audioCodecIdentifier = audioCodecIdentifier
    }
}

nonisolated enum PlayerShelfInfoPresentationPolicy {
    struct SpecBadge: Identifiable, Equatable, Sendable {
        let label: String
        let filled: Bool
        var id: String { label }
    }
    static let coverCornerRadius: CGFloat = 12
    static let columnSpacing: CGFloat = 18
    static let actionPillWidth: CGFloat = 188
    static let actionPillHeight: CGFloat = 44
    static let actionPillSpacing: CGFloat = 10
    static let descriptionBottomFadeHeight: CGFloat = 18
    static func coverWidth(for height: CGFloat) -> CGFloat {
        (max(0, height) * (16.0 / 9.0)).rounded()
    }
    static func resolvedActionPillWidth(containerWidth: CGFloat) -> CGFloat {
        guard containerWidth.isFinite, containerWidth > 0 else { return actionPillWidth }
        if containerWidth >= 720 { return actionPillWidth }
        return min(actionPillWidth, max(136, (containerWidth * 0.27).rounded()))
    }
    static func resolvedCoverSize(containerWidth: CGFloat, shelfHeight: CGFloat) -> CGSize {
        let maxHeight = max(72, min(shelfHeight, 126))
        let naturalWidth = coverWidth(for: maxHeight)
        if !containerWidth.isFinite || containerWidth <= 0 || containerWidth >= 700 {
            return CGSize(width: naturalWidth, height: maxHeight)
        }
        let maxWidth = max(108, (containerWidth * 0.24).rounded())
        let width = min(naturalWidth, maxWidth)
        return CGSize(width: width, height: (width * 9.0 / 16.0).rounded())
    }
    static func metadataLine(
        ownerName: String?, duration: Int?, viewCount: Int?, pubdate: Int?
    ) -> String {
        var parts: [String] = []
        if let owner = ownerName?.trimmingCharacters(in: .whitespacesAndNewlines), !owner.isEmpty {
            parts.append(owner)
        }
        if let duration, duration > 0 {
            parts.append(BiliFormatters.duration(duration))
        }
        if let viewCount, viewCount > 0 {
            parts.append("\(BiliFormatters.compactCount(viewCount))观看")
        }
        if let pubdate, pubdate > 0 {
            let exact = BiliFormatters.exactDateTime(pubdate) ?? ""
            let date = exact.isEmpty ? BiliFormatters.compactNumericDate(pubdate) : exact
            if !date.isEmpty { parts.append(date) }
        }
        return parts.joined(separator: " · ")
    }
    static func specBadges(
        variant: PlayVariant?, streamInfo: PlayerShelfStreamInfo? = nil, hasSubtitles: Bool = false
    ) -> [SpecBadge] {
        var badges: [SpecBadge] = []
        func appendUnique(_ label: String, filled: Bool = false) {
            if !badges.contains(where: { $0.label == label }) {
                badges.append(SpecBadge(label: label, filled: filled))
            }
        }
        if let variant {
            let width = variant.videoStream?.width ?? 0
            let height = variant.videoStream?.height ?? 0
            let maxEdge = max(width, height)
            let upperTitle = variant.title.uppercased()
            if variant.quality == 127 || maxEdge >= 7600 || upperTitle.contains("8K") {
                appendUnique("8K", filled: true)
            } else if variant.quality >= 120 || maxEdge >= 3800 || upperTitle.contains("4K") {
                appendUnique("4K", filled: true)
            } else if variant.quality >= 80 || maxEdge >= 1900 || upperTitle.contains("1080") {
                appendUnique("1080P", filled: true)
            }
            switch variant.dynamicRange {
            case .dolbyVision:
                appendUnique("杜比视界")
            case .hlg:
                appendUnique("HLG")
            case .hdr10:
                appendUnique(variant.quality == 129 || upperTitle.contains("VIVID") ? "HDR Vivid" : "HDR")
            case .sdr:
                if variant.quality == 129 || upperTitle.contains("VIVID") {
                    appendUnique("HDR Vivid")
                }
            }
            if let fps = DASHStream.numericFrameRate(from: variant.frameRate ?? streamInfo?.frameRate), fps >= 50 {
                let rounded = fps >= 100 ? "120fps" : "60fps"
                appendUnique(rounded)
            }
            if variant.audioStream?.id == 30250
                || variant.audioStream?.codecs?.lowercased().contains("ec-3") == true {
                appendUnique("杜比全景声")
            } else if variant.audioStream?.id == 30251
                || variant.audioStream?.codecs?.lowercased().contains("flac") == true {
                appendUnique("Hi-Res")
            }
        } else if let streamInfo {
            switch streamInfo.dynamicRange {
            case .dolbyVision: appendUnique("杜比视界")
            case .hlg: appendUnique("HLG")
            case .hdr10: appendUnique("HDR")
            case .sdr: break
            }
            if let fps = DASHStream.numericFrameRate(from: streamInfo.frameRate), fps >= 50 {
                appendUnique(fps >= 100 ? "120fps" : "60fps")
            }
            if streamInfo.audioCodecIdentifier?.lowercased().contains("flac") == true {
                appendUnique("Hi-Res")
            }
        }
        if hasSubtitles {
            appendUnique("CC")
        }
        return badges
    }
}

private struct PlayerShelfTabGlassModifier: ViewModifier {
    let isSelected: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
#if os(iOS)
    @Environment(\.liquidGlassStylePreference) private var liquidGlassStylePreference
#endif
    private var prefersOpaqueGlass: Bool {
#if os(iOS)
        liquidGlassStylePreference == .opaqueHighContrast
#else
        false
#endif
    }
    @ViewBuilder func body(content: Content) -> some View {
        let shape = Capsule()
        if prefersOpaqueGlass || reduceTransparency || colorSchemeContrast == .increased {
            content
                .background(
                    isSelected
                        ? Color.white
                        : Color.black.opacity(PlayerClearGlassLegibilityPolicy.reducedTransparencyBackingOpacity),
                    in: shape)
                .overlay {
                    if !isSelected {
                        shape.stroke(
                            Color.white.opacity(PlayerClearGlassLegibilityPolicy.reducedTransparencyBorderOpacity),
                            lineWidth: 0.75)
                    }
                }
        } else if #available(macOS 26, iOS 26, *) {
            content
                .background(
                    isSelected
                        ? Color.white
                        : Color.black.opacity(PlayerClearGlassLegibilityPolicy.dimmingBackingOpacity),
                    in: shape)
                .glassEffect(
                    isSelected ? .regular.tint(.white).interactive(true) : .clear.interactive(true),
                    in: shape)
        } else {
            if isSelected {
                content.background(Color.white, in: shape)
            } else {
                content
                    .background(.regularMaterial, in: shape)
                    .overlay { shape.stroke(.white.opacity(0.24), lineWidth: 0.75) }
            }
        }
    }
}

struct PlayerNativeShelfTabs: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.playerNativeControlMetrics) private var controlMetrics
    let availableSections: [VideoDetailFullscreenShelfSection]
    let selection: VideoDetailFullscreenShelfSection?
    let chapterTitle: String?
    let showsCards: Bool
    let onSelect: (VideoDetailFullscreenShelfSection) -> Void
    var onClose: () -> Void = {}
    private var tabAnimation: Animation? {
        reduceMotion ? nil : .snappy(duration: 0.22)
    }
    var body: some View {
        let tabHeight = PlayerShelfTabAlignmentPolicy.resolvedTabHeight(controlHeight: controlMetrics.controlHeight)
        let horizontalPadding = PlayerShelfTabAlignmentPolicy.resolvedTabHorizontalPadding(for: tabHeight)
        let verticalHalo = max((44 - tabHeight) / 2, 0)
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: PlayerShelfTabAlignmentPolicy.tabSpacing) {
                ForEach(availableSections) { section in
                    let isSelected = PlayerShelfTabAlignmentPolicy.usesSolidWhiteSelectionPill(
                        isSelected: section == selection)
                    let title = section == .chapters ? (chapterTitle ?? section.rawValue) : section.rawValue
                    Button { onSelect(section) } label: {
                        // Fixed font weight keeps tab widths stable so neighbors never jitter during switches.
                        Text(title)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: section == .chapters ? PlayerShelfTabAlignmentPolicy.chapterTabMaxTitleWidth : nil)
                            .fixedSize(horizontal: section != .chapters, vertical: false)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(isSelected ? Color.black : Color.white.opacity(0.92))
                            .padding(.horizontal, horizontalPadding)
                            .frame(minWidth: max(44, tabHeight), minHeight: tabHeight)
                            .contentShape(Capsule().inset(by: -verticalHalo))
                    }
                    .buttonStyle(.plain)
                    .modifier(PlayerShelfTabGlassModifier(isSelected: isSelected))
                    .biliLiquidGlassForeground(shadowOpacity: isSelected ? 0 : 0.26)
                    .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                    .accessibilityLabel(section == .chapters ? "查看章节，\(title)" : title)
                    .accessibilityIdentifier(section == .chapters ? "ui.player.chapters.show"
                        : "ui.player.shelf." + section.rawValue)
                }
            }
            .animation(tabAnimation, value: selection)
            // Keep the 44pt press area inside the scroll viewport when controlHeight < 44.
            .padding(.vertical, verticalHalo)
        }
        .scrollClipDisabled()
        .defaultScrollAnchor(.leading)
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: max(44, tabHeight), alignment: .leading)
    }
}

/// Namespaced scroll identity avoids collisions between UGC episodes, PGC episodes,
/// and parts. Only selection identity drives scroll, never playback time or scrolling.
nonisolated enum PlayerShelfEpisodeIdentity: Hashable, Sendable {
    case part(Int), collection(String), pgc(Int)
    static func current(detail: VideoItem, selectedCID: Int?, pages: [VideoPage],
                        seasonItems: [VideoItem], pgcItems: [VideoItem]) -> Self? {
        let resolvedCID = selectedCID ?? detail.cid
        if pgcItems.count > 1, let ep = detail.pgcEpisodeID,
           pgcItems.contains(where: { $0.pgcEpisodeID == ep }) { return .pgc(ep) }
        if pages.count > 1, let cid = resolvedCID, pages.contains(where: { $0.cid == cid }) {
            return .part(cid)
        }
        if seasonItems.count > 1, seasonItems.contains(where: { $0.bvid == detail.bvid }) {
            return .collection(detail.bvid)
        }
        if seasonItems.count <= 1, pgcItems.count <= 1,
           let cid = resolvedCID, pages.contains(where: { $0.cid == cid }) { return .part(cid) }
        return nil
    }
}

/// Strongly-typed chapter scroll identity so ForEach `.id(...)` and
/// ScrollViewProxy `scrollTo(...)` always share the exact same Hashable type.
nonisolated enum PlayerShelfChapterIdentity: Hashable, Sendable {
    case chapter(TimeInterval)
    static func id(for chapter: VideoChapterTimeline.Chapter) -> Self { .chapter(chapter.id) }
    static func current(in timeline: VideoChapterTimeline?, at time: TimeInterval) -> Self? {
        guard let chapter = timeline?.current(at: time) else { return nil }
        return .chapter(chapter.id)
    }
}

struct PlayerNativeShelfCards<Chapters: View, Artwork: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
#if os(macOS)
    private var appTintColor: Color { .accentColor }
#else
    @Environment(\.appThemeTintColor) private var appTintColor
#endif
    private struct ScrollTrigger: Equatable {
        let selection: VideoDetailFullscreenShelfSection
        let episode: PlayerShelfEpisodeIdentity?
        let chapterID: TimeInterval?
        let itemCount: Int
    }
    let selection: VideoDetailFullscreenShelfSection
    let detail: VideoItem
    let selectedCID: Int?
    let pages: [VideoPage]
    let seasonItems, nextItems: [VideoItem]
    var pgcItems: [VideoItem] = []
    var currentChapterID: TimeInterval? = nil
    var chapterCount: Int = 0
    var activePlayVariant: PlayVariant? = nil
    var streamInfo: PlayerShelfStreamInfo? = nil
    var hasSubtitles: Bool = false
    let height: CGFloat
    let onComments: (() -> Void)?
    var onRestartPlayback: (() -> Void)? = nil
    var onOpenDetail: (() -> Void)? = nil
    let onPage: (VideoPage) -> Void
    let onSeasonEpisode, onRelated: (VideoItem) -> Void
    @ViewBuilder let chapters: () -> Chapters
    @ViewBuilder let artwork: (String?, Bool) -> Artwork
    @State private var lastScrolledTarget: AnyHashable? = nil
    @State private var infoDescriptionOverflowsBottom = false
    private var resolvedCID: Int? { selectedCID ?? detail.cid }
    private var currentEpisode: PlayerShelfEpisodeIdentity? {
        guard selection == .episodes else { return nil }
        return PlayerShelfEpisodeIdentity.current(detail: detail, selectedCID: resolvedCID,
            pages: pages, seasonItems: seasonItems, pgcItems: pgcItems)
    }
    private var currentChapterTarget: PlayerShelfChapterIdentity? {
        guard selection == .chapters, let currentChapterID else { return nil }
        return .chapter(currentChapterID)
    }
    private var scrollItemCount: Int {
        switch selection {
        case .episodes:
            let primary = pgcItems.count > 1 ? pgcItems.count : (seasonItems.count > 1 ? seasonItems.count : 0)
            let secondary = (pages.count > 1 || (seasonItems.count <= 1 && pgcItems.count <= 1)) ? pages.count : 0
            return primary + secondary
        case .chapters:
            return max(chapterCount, currentChapterID == nil ? 0 : 1)
        case .info, .watching:
            return 0
        }
    }
    private var scrollTrigger: ScrollTrigger {
        ScrollTrigger(
            selection: selection,
            episode: currentEpisode,
            chapterID: selection == .chapters ? currentChapterID : nil,
            itemCount: scrollItemCount)
    }
    private var activeHighlightColor: Color {
        (reduceTransparency || colorSchemeContrast == .increased) ? .white : appTintColor
    }
    private var cardWidth: CGFloat {
        PlayerShelfTabAlignmentPolicy.cardWidth(for: height)
    }
    var body: some View {
        Group {
            if selection == .info {
                infoLayout
            } else {
                cardsCarousel
            }
        }
        .id(selection)
    }
    private var infoLayout: some View {
        GeometryReader { geometry in
            let containerWidth = max(0, geometry.size.width)
            let coverSize = PlayerShelfInfoPresentationPolicy.resolvedCoverSize(
                containerWidth: containerWidth, shelfHeight: height)
            let actionWidth = PlayerShelfInfoPresentationPolicy.resolvedActionPillWidth(
                containerWidth: containerWidth)
            let hasPrimaryAction = onRestartPlayback != nil
            let hasSecondaryAction = onOpenDetail != nil || onComments != nil
            let showsRightColumn = hasPrimaryAction || hasSecondaryAction
            let coverShape = RoundedRectangle(
                cornerRadius: PlayerShelfInfoPresentationPolicy.coverCornerRadius, style: .continuous)
            let trimmedDesc = detail.desc?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let metadata = PlayerShelfInfoPresentationPolicy.metadataLine(
                ownerName: detail.owner?.name,
                duration: detail.duration,
                viewCount: detail.stat?.view,
                pubdate: detail.pubdate)
            let badges = PlayerShelfInfoPresentationPolicy.specBadges(
                variant: activePlayVariant, streamInfo: streamInfo, hasSubtitles: hasSubtitles)
            HStack(alignment: .center, spacing: PlayerShelfInfoPresentationPolicy.columnSpacing) {
                artwork(detail.pic, false)
                    .frame(width: coverSize.width, height: coverSize.height)
                    .clipped()
                    .clipShape(coverShape)
                    .overlay {
                        coverShape.strokeBorder(Color.white.opacity(0.20), lineWidth: 0.75)
                            .allowsHitTesting(false)
                    }
                    .shadow(color: .black.opacity(0.32), radius: 10, y: 4)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    Text(detail.title)
                        .font(height >= 136 ? .title3.weight(.bold) : .headline.weight(.bold))
                        .foregroundStyle(.white)
                        .lineLimit(height >= 136 ? 2 : 1)
                        .fixedSize(horizontal: false, vertical: true)
                    ScrollView(.vertical, showsIndicators: false) {
                        Text(trimmedDesc.isEmpty ? "暂无简介" : trimmedDesc)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(trimmedDesc.isEmpty ? 0.56 : 0.85))
                            .lineSpacing(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.bottom, 6)
                    }
                    .onScrollGeometryChange(for: Bool.self) { geometry in
                        let overflow = geometry.contentSize.height > geometry.containerSize.height + 1
                        let atBottom = geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 2
                        return overflow && !atBottom
                    } action: { _, shouldFade in
                        if infoDescriptionOverflowsBottom != shouldFade {
                            infoDescriptionOverflowsBottom = shouldFade
                        }
                    }
                    .mask {
                        if infoDescriptionOverflowsBottom {
                            VStack(spacing: 0) {
                                Color.black
                                LinearGradient(
                                    colors: [.black, .clear],
                                    startPoint: .top, endPoint: .bottom)
                                    .frame(height: PlayerShelfInfoPresentationPolicy.descriptionBottomFadeHeight)
                            }
                        } else {
                            Color.black
                        }
                    }
                    .frame(maxHeight: .infinity, alignment: .topLeading)
                    if !metadata.isEmpty || !badges.isEmpty {
                        HStack(spacing: 6) {
                            if !metadata.isEmpty {
                                Text(metadata)
                                    .font(.caption.weight(.medium).monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.76))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                                    .truncationMode(.tail)
                                    .layoutPriority(0)
                            }
                            ForEach(badges) { badge in
                                infoSpecBadge(badge)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .layoutPriority(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .biliLiquidGlassForeground(shadowOpacity: 0.32)
                .frame(maxWidth: .infinity, maxHeight: height, alignment: .topLeading)
                if showsRightColumn {
                    VStack(spacing: PlayerShelfInfoPresentationPolicy.actionPillSpacing) {
                        if let onRestartPlayback {
                            infoActionPill(
                                title: "从头播放", systemImage: "play.fill",
                                width: actionWidth, action: onRestartPlayback
                            )
                            .accessibilityIdentifier("ui.player.shelf.restart")
                        }
                        if let onOpenDetail {
                            infoActionPill(
                                title: "完整详情", systemImage: "info.circle",
                                width: actionWidth, action: onOpenDetail
                            )
                            .accessibilityIdentifier("ui.player.shelf.detail")
                        } else if let onComments {
                            infoActionPill(
                                title: (detail.stat?.reply).map { "评论 \($0)" } ?? "评论",
                                systemImage: "bubble.left",
                                width: actionWidth, action: onComments
                            )
                            .accessibilityIdentifier("ui.player.shelf.comments")
                        }
                    }
                    .frame(width: actionWidth, alignment: .trailing)
                }
            }
            .frame(width: containerWidth, height: height, alignment: .leading)
        }
        .frame(height: height)
    }
    private func infoSpecBadge(_ badge: PlayerShelfInfoPresentationPolicy.SpecBadge) -> some View {
        Text(badge.label)
            .font(.system(size: 10, weight: .bold))
            .monospacedDigit()
            .foregroundStyle(badge.filled ? Color.black.opacity(0.88) : Color.white.opacity(0.88))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background {
                if badge.filled {
                    RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color.white.opacity(0.76))
                } else {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.55), lineWidth: 0.8)
                }
            }
    }
    private func infoActionPill(
        title: String, systemImage: String, width: CGFloat, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.system(size: 14, weight: .semibold))
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
            .frame(width: width, height: PlayerShelfInfoPresentationPolicy.actionPillHeight)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .biliPlayerLegibleClearGlass(interactive: true, in: Capsule())
        .biliLiquidGlassForeground(shadowOpacity: 0.24)
    }
    private var cardsCarousel: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: PlayerShelfTabAlignmentPolicy.cardSpacing) {
                    switch selection {
                    case .info:
                        EmptyView()
                    case .watching:
                        ForEach(nextItems) { video in
                            previewCard(video: video, subtitle: "继续观看") { onRelated(video) }
                        }
                    case .chapters:
                        chapters()
                    case .episodes:
                        if pgcItems.count > 1 {
                            ForEach(pgcItems, id: \.pgcEpisodeID) { video in
                                if let episodeID = video.pgcEpisodeID {
                                    let selected = detail.pgcEpisodeID == episodeID
                                    previewCard(video: video, subtitle: selected ? "正在播放" : "分集", selected: selected) {
                                        onSeasonEpisode(video)
                                    }.id(PlayerShelfEpisodeIdentity.pgc(episodeID))
                                }
                            }
                        } else if seasonItems.count > 1 {
                            ForEach(seasonItems) { video in
                                let selected = video.bvid == detail.bvid
                                previewCard(video: video, subtitle: selected ? "正在播放" : "合集", selected: selected) {
                                    onSeasonEpisode(video)
                                }.id(PlayerShelfEpisodeIdentity.collection(video.bvid))
                            }
                        }
                        if pages.count > 1 || (seasonItems.count <= 1 && pgcItems.count <= 1) {
                            ForEach(pages) { page in
                                let selected = PlayerShelfTabAlignmentPolicy.isPageSelected(
                                    pageCID: page.cid, selectedCID: selectedCID, detailCID: detail.cid)
                                let coverURL = page.normalizedFirstFrameURL ?? detail.pic
                                mediaCard(
                                    coverURL: coverURL,
                                    title: page.part ?? "P\(page.page ?? 1)",
                                    subtitle: selected ? "正在播放" : BiliFormatters.duration(page.duration ?? 0),
                                    selected: selected,
                                    action: { onPage(page) }
                                )
                                .accessibilityIdentifier("ui.player.shelf.page.\(page.cid)")
                                .id(PlayerShelfEpisodeIdentity.part(page.cid))
                            }
                        }
                    }
                }.frame(height: height)
            }.scrollClipDisabled().frame(height: height)
            .task(id: scrollTrigger) {
                let episodeTarget = selection == .episodes ? currentEpisode : nil
                let chapterTarget = selection == .chapters ? currentChapterTarget : nil
                let targetKey: AnyHashable? = episodeTarget.map { AnyHashable($0) }
                    ?? chapterTarget.map { AnyHashable($0) }
                guard let targetKey else { return }
                let shouldAnimate = lastScrolledTarget != nil && lastScrolledTarget != targetKey && !reduceMotion
                let scrollNow = {
                    if let episodeTarget {
                        proxy.scrollTo(episodeTarget, anchor: .center)
                    } else if let chapterTarget {
                        proxy.scrollTo(chapterTarget, anchor: .center)
                    }
                }
                // First turn lands directly once children register; follow-up settle handles
                // opening/switching LazyHStack geometry when the target sits far offscreen.
                await Task.yield()
                guard !Task.isCancelled else { return }
                if shouldAnimate {
                    withAnimation(.snappy(duration: 0.25)) { scrollNow() }
                } else {
                    scrollNow()
                }
                if lastScrolledTarget == nil {
                    try? await Task.sleep(for: .milliseconds(80))
                    guard !Task.isCancelled else { return }
                    scrollNow()
                }
                lastScrolledTarget = targetKey
            }
        }
    }
    private func mediaCard(
        coverURL: String?, title: String, subtitle: String, selected: Bool = false, action: @escaping () -> Void
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: PlayerShelfTabAlignmentPolicy.cardCornerRadius, style: .continuous)
        return Button(action: action) {
            ZStack(alignment: .bottomLeading) {
                artwork(coverURL, false)
                    .frame(width: cardWidth, height: height)
                    .clipped()
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.34),
                        .init(color: .black.opacity(0.42), location: 0.66),
                        .init(color: .black.opacity(0.84), location: 1.0),
                    ],
                    startPoint: .top, endPoint: .bottom)
                if selected {
                    shape.fill(activeHighlightColor.opacity(0.14))
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .shadow(color: .black.opacity(0.55), radius: 2, y: 1)
                    episodeStatus(subtitle, selected: selected)
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(width: cardWidth, height: height)
            .clipShape(shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .biliPlayerLegibleClearGlass(interactive: true, in: shape)
        .overlay {
            if selected {
                shape.strokeBorder(activeHighlightColor.opacity(0.95), lineWidth: 2.2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
    @ViewBuilder private func episodeStatus(_ text: String, selected: Bool) -> some View {
        if selected {
            let usesWhiteBadge = reduceTransparency || colorSchemeContrast == .increased
            Label(text, systemImage: "play.fill").font(.caption.weight(.semibold))
                .foregroundStyle(usesWhiteBadge ? Color.black : Color.white)
                .lineLimit(1).padding(.horizontal, 7).padding(.vertical, 2)
                .background(usesWhiteBadge ? Color.white : appTintColor.opacity(0.92), in: Capsule())
        } else {
            HStack(spacing: 4) {
                Image(systemName: "play.fill").font(.system(size: 8.5, weight: .bold))
                Text(text).font(.caption.weight(.medium).monospacedDigit())
            }
            .foregroundStyle(.white.opacity(0.86))
            .lineLimit(1)
            .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
        }
    }
    private func previewCard(video: VideoItem, subtitle: String, selected: Bool = false, action: @escaping () -> Void) -> some View {
        mediaCard(coverURL: video.pic, title: video.title, subtitle: subtitle, selected: selected, action: action)
            .accessibilityIdentifier("ui.player.shelf.video.\(video.bvid)")
    }
}

nonisolated enum LoadingPresentationPolicy {
    static let minimumIndicatorDelay: Duration = .milliseconds(300)
}


struct DelayedLoadingContent<Content: View>: View {
    @State private var isVisible = false
    @ViewBuilder let content: () -> Content
    var body: some View {
        ZStack {
            Color.clear.frame(height: 1).accessibilityHidden(true)
            if isVisible { content() }
        }.task {
            isVisible = false
            do { try await Task.sleep(for: LoadingPresentationPolicy.minimumIndicatorDelay) } catch { return }
            guard !Task.isCancelled else { return }
            isVisible = true
        }
    }
}


struct PlayerInlineLoadingIndicator: View {
    let message: String
    var body: some View {
        DelayedLoadingContent {
            HStack(spacing: 8) {
                ProgressView().progressViewStyle(.circular).controlSize(.small).tint(.white).accessibilityHidden(true)
                Text(message).font(.caption2.weight(.semibold))
            }.biliLiquidGlassForeground(shadowOpacity: 0.24).padding(.horizontal, 12).padding(.vertical, 8)
                .frame(height: 30).biliPlayerLegibleClearGlass(interactive: false, in: Capsule()).allowsHitTesting(false)
        }
    }
}

// The exact mobile idle bottom bar with host clock/tint/activation adapters.
nonisolated enum PlayerBottomProgressBarMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case inlineOnly
    case always
    case fullscreenOnly
    case never
    static let storageKey = "cc.bili.videoDetail.bottomProgressBarMode.v1"
    static let legacyPinnedKey = "cc.bili.videoDetail.showsPinnedProgressBar.v1"
    static func readStored(in defaults:UserDefaults = .standard) -> Self {
        if let raw=defaults.string(forKey:storageKey),let mode=Self(rawValue:raw){return mode}
        if let value=defaults.object(forKey:legacyPinnedKey) as? Bool{return value ? .always : .never}
        switch (defaults.object(forKey:legacyPinnedKey) as? String)?.trimmingCharacters(in:.whitespacesAndNewlines).lowercased(){
        case "1","true","yes","y":return .always
        case "0","false","no","n":return .never
        default:return .inlineOnly
        }
    }
    var id: String { rawValue }
    var title: String {
        switch self {
        case .inlineOnly: "仅非全屏"
        case .always: "始终显示"
        case .fullscreenOnly: "仅全屏"
        case .never: "始终隐藏"
        }
    }
    func showsIdleHairline(
        isFullscreen: Bool,
        isControlsContainerVisible: Bool,
        isLive: Bool,
        isAudioOnly: Bool,
        isScreenLocked: Bool,
        isCollapsedChrome: Bool,
        isLayoutTransitioning: Bool,
        isPictureInPicture: Bool,
        hasDuration: Bool
    ) -> Bool {
        guard !isControlsContainerVisible, !isLive, !isAudioOnly, !isScreenLocked,
            !isCollapsedChrome, !isLayoutTransitioning, !isPictureInPicture, hasDuration
        else { return false }
        return switch self {
        case .always: true
        case .inlineOnly: !isFullscreen
        case .fullscreenOnly: isFullscreen
        case .never: false
        }
    }
}

struct PlayerBottomEdgeIdleProgressBar: View {
    static let hitHeight: CGFloat = 22.0
    static let idleTrackHeight: CGFloat = 2.5
    static let highContrastIdleTrackHeight: CGFloat = 3.0
    static let draggingTrackHeight: CGFloat = 6.0
    static let thumbDiameter: CGFloat = 14.0
    static let haloDiameter: CGFloat = 36.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
#if os(macOS)
    private var appTintColor:Color { .accentColor }
#else
    @Environment(\.appThemeTintColor) private var appTintColor
#endif
    @Environment(\.playerChapterStops) private var chapterStops
    @ObservedObject var clock: NativeControlClock
    let canSeek: Bool
    var isFullscreen = false
    let onScrubStart: (Double) -> Void
    let onScrubChanged: (Double) -> Void
    let onScrubEnded: (Double) -> Void
    let onScrubCancelled: () -> Void
    var onFineScrubScaleChanged: ((Double) -> Void)? = nil
    var onDraggingChanged: ((Bool) -> Void)? = nil
    var onHoverProgressChanged: ((Double?) -> Void)? = nil
    @State private var scrubSession = PlayerProgressScrubSession()
    @State private var isDragging = false
    private static var willResignActiveNotification:Notification.Name {
#if os(macOS)
        NSApplication.willResignActiveNotification
#else
        UIApplication.willResignActiveNotification
#endif
    }
    private var effectiveCanSeek: Bool { canSeek && (clock.nativeControlDuration ?? 0) > 0 }
    private var highContrast: Bool { reduceTransparency || colorSchemeContrast == .increased }
    private var displayProgress: Double {
        PlayerNativeProgressSlider.clampedProgress(
            scrubSession.scrubbingState.isEditing ? scrubSession.scrubbingState.editingProgress : clock.displayProgress)
    }
    private var trackHeight: CGFloat {
        if isDragging { return Self.draggingTrackHeight }
        return highContrast ? Self.highContrastIdleTrackHeight : Self.idleTrackHeight
    }
    private var trackBottomLift: CGFloat {
        (isFullscreen && isDragging) ? 14 : 0
    }
    var body: some View {
        GeometryReader { proxy in
            let width = max(0, proxy.size.width)
            let clamped = displayProgress
            let duration = clock.nativeControlDuration ?? 0
            let height = trackHeight
            let thumbCenterX = min(
                max(width * CGFloat(clamped), Self.thumbDiameter / 2),
                max(Self.thumbDiameter / 2, width - Self.thumbDiameter / 2))
            let bufferedFill: Color = isFullscreen
                ? Color.white.opacity(highContrast ? 0.62 : 0.48)
                : appTintColor.opacity(0.38)
            let playedFill: Color = isFullscreen
                ? Color.white.opacity(highContrast ? 1.0 : 0.96)
                : appTintColor
            let haloFill: Color = isFullscreen
                ? Color.white.opacity(highContrast ? 0.30 : 0.24)
                : appTintColor.opacity(0.24)
            let thumbFill: Color = isFullscreen ? Color.white : appTintColor
            let thumbStroke: Color = isFullscreen
                ? Color.black.opacity(highContrast ? 0.65 : 0.45)
                : Color.white.opacity(0.92)
            ZStack(alignment: .bottomLeading) {
                ZStack(alignment: .leading) {
                    if isFullscreen {
                        Capsule()
                            .fill(Color.black.opacity(highContrast ? 0.40 : 0.26))
                            .frame(width: width, height: height)
                    }
                    Capsule()
                        .fill(Color.white.opacity(highContrast ? 0.42 : (isFullscreen ? 0.30 : 0.28)))
                        .frame(width: width, height: height)
#if !os(macOS)
                    if duration.isFinite, duration > 0 {
                        ForEach(Array(clock.bufferedRanges.enumerated()), id: \.offset) { _, range in
                            let startFraction = min(max(range.start / duration, 0), 1)
                            let endFraction = min(max(range.end / duration, startFraction), 1)
                            let segWidth = max(0, width * CGFloat(endFraction - startFraction))
                            if segWidth > 0.5 {
                                Capsule()
                                    .fill(bufferedFill)
                                    .frame(width: segWidth, height: height)
                                    .offset(x: width * CGFloat(startFraction))
                                    .animation(nil, value: startFraction)
                                    .animation(nil, value: segWidth)
                            }
                        }
                    }
#endif
                    Capsule()
                        .fill(playedFill)
                        .frame(width: max(0, width * CGFloat(clamped)), height: height)
                        .opacity(clamped > 0 ? 1 : 0)
                        .shadow(
                            color: isFullscreen ? .black.opacity(highContrast ? 0.62 : 0.42) : .clear,
                            radius: isFullscreen ? 1 : 0,
                            y: 0)
                        .animation(nil, value: clamped)
                }
                .frame(width: width, height: height, alignment: .leading)
                .overlay {
                    PlayerChapterMarks(
                        stops: chapterStops, isHairline: !isDragging, usesMonochromeHighContrast: isFullscreen)
                }
                .overlay(alignment: .leading) {
                    ZStack {
                        Circle()
                            .fill(haloFill)
                            .frame(width: Self.haloDiameter, height: Self.haloDiameter)
                        Circle()
                            .fill(thumbFill)
                            .frame(width: Self.thumbDiameter, height: Self.thumbDiameter)
                            .overlay { Circle().stroke(thumbStroke, lineWidth: isFullscreen ? 1.0 : 1.5) }
                            .shadow(color: .black.opacity(isFullscreen ? 0.38 : 0.28), radius: 3, y: 1)
                    }
                    .frame(width: Self.haloDiameter, height: Self.haloDiameter)
                    .opacity(isDragging ? 1 : 0)
                    .scaleEffect(isDragging ? 1 : 0.65)
                    .position(x: thumbCenterX, y: height / 2)
                }
                .padding(.bottom, trackBottomLift)
                .animation(reduceMotion ? nil : .snappy(duration: 0.16), value: isDragging)
                .allowsHitTesting(false)
                PlayerNativeProgressGestureCaptureLayer(
                    isEnabled: effectiveCanSeek,
                    verticalHitPadding: 0,
                    usesFineScrubbing: true,
                    requiresIntentionalDrag: true,
                    onScrubCancelled: cancelActiveScrub,
                    onScrubChanged: {
                        scrubSession.update(
                            at: $0, canSeek: effectiveCanSeek, updatesEditingProgress: true,
                            onBegin: { isDragging = true; onDraggingChanged?(true) },
                            onScrubStart: onScrubStart, onScrubChanged: onScrubChanged)
                    },
                    onScrubEnded: {
                        scrubSession.finish(
                            at: $0, canSeek: effectiveCanSeek, onScrubStart: onScrubStart, onScrubEnded: onScrubEnded,
                            onEnd: {
                                if isDragging {
                                    isDragging = false
                                    onDraggingChanged?(false)
                                }
                            })
                    },
                    onFineScrubScaleChanged: onFineScrubScaleChanged)
            }
            .frame(width: width, height: proxy.size.height, alignment: .bottomLeading)
            .playerProgressHover(
                width: width, canSeek: effectiveCanSeek,
                onHoverProgressChanged: onHoverProgressChanged)
        }
        .frame(height: Self.hitHeight)
        .padding(.horizontal, 0)
        .padding(.bottom, 0)
        .onChange(of: effectiveCanSeek) { _, enabled in
            if !enabled {
                onHoverProgressChanged?(nil)
                cancelActiveScrub()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.willResignActiveNotification)) { _ in
            onHoverProgressChanged?(nil)
            if isDragging || scrubSession.scrubbingState.isEditing {
                cancelActiveScrub()
            }
        }
        .onDisappear {
            onHoverProgressChanged?(nil)
            if isDragging || scrubSession.scrubbingState.isEditing {
                cancelActiveScrub()
            } else {
                scrubSession.hasDeliveredScrubStart = false
                scrubSession.slideDetents = nil
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("播放进度")
        .accessibilityValue(
            PlayerProgressAccessibilityFormatter.accessibilityValue(
                progress: displayProgress, duration: clock.nativeControlDuration))
        .accessibilityIdentifier("player.bottomIdleProgressBar")
        .playerProgressAccessibilityAdjustable(
            canSeek: effectiveCanSeek, duration: clock.nativeControlDuration, displayProgress: displayProgress,
            onScrubStart: onScrubStart, onScrubChanged: onScrubChanged, onScrubEnded: onScrubEnded)
    }
    private func cancelActiveScrub() {
        scrubSession.cancel(
            onEnd: {
                if isDragging {
                    isDragging = false
                    onDraggingChanged?(false)
                }
            },
            onScrubCancelled: onScrubCancelled)
    }
}

// Shared original mobile chapter card; only the actual image provider is host-specific.
struct PlayerNativeShelfChapterCard<Thumbnail:View>:View{
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
#if os(macOS)
    private var appTintColor: Color { .accentColor }
#else
    @Environment(\.appThemeTintColor) private var appTintColor
#endif
    let chapter:VideoChapterTimeline.Chapter
    let isCurrent:Bool
    let height:CGFloat
    let showsThumbnail:Bool
    let action:()->Void
    @ViewBuilder let thumbnail:()->Thumbnail
    private var activeHighlightColor: Color {
        (reduceTransparency || colorSchemeContrast == .increased) ? .white : appTintColor
    }
    var body:some View{
        let cardWidth = PlayerShelfTabAlignmentPolicy.cardWidth(for: height)
        let shape = RoundedRectangle(cornerRadius:PlayerShelfTabAlignmentPolicy.cardCornerRadius,style:.continuous)
        let usesWhiteBadge = reduceTransparency || colorSchemeContrast == .increased
        Button(action:action){
            ZStack(alignment:.bottomLeading){
                if showsThumbnail{
                    thumbnail().frame(width:cardWidth,height:height).clipped()
                    LinearGradient(
                        stops:[
                            .init(color:.clear,location:0.34),
                            .init(color:.black.opacity(0.42),location:0.66),
                            .init(color:.black.opacity(0.84),location:1.0),
                        ],
                        startPoint:.top,endPoint:.bottom)
                }
                if isCurrent{
                    shape.fill(activeHighlightColor.opacity(0.14))
                }
                VStack(alignment:.leading,spacing:3){
                    Text(chapter.title).font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                        .lineLimit(showsThumbnail ? 1 : 2)
                        .shadow(color:.black.opacity(0.55),radius:2,y:1)
                    HStack(spacing:5){
                        Text(BiliFormatters.timestamp(chapter.start)).monospacedDigit()
                            .font(.caption.weight(.medium)).foregroundStyle(.white.opacity(0.86))
                        if isCurrent{
                            Label("正在播放",systemImage:"play.fill").font(.caption.weight(.semibold))
                                .foregroundStyle(usesWhiteBadge ? Color.black : Color.white)
                                .padding(.horizontal,6).padding(.vertical,1.5)
                                .background(usesWhiteBadge ? Color.white : appTintColor.opacity(0.92),in:Capsule())
                        }
                    }.lineLimit(1)
                }.padding(.horizontal,10).padding(.bottom,9)
                    .frame(maxWidth:.infinity,alignment:.leading)
            }.frame(width:cardWidth,height:height)
                .clipShape(shape)
                .contentShape(shape)
        }.buttonStyle(.plain).biliPlayerLegibleClearGlass(interactive:true,in:shape)
            .overlay {
                if isCurrent {
                    shape.strokeBorder(activeHighlightColor.opacity(0.95), lineWidth: 2.2)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityAddTraits(isCurrent ? .isSelected : [])
            .accessibilityIdentifier("ui.player.shelf.chapter.\(chapter.start)")
    }
}


enum VideoSubtitleCaptionStyle {
    enum Layout {
        static let horizontalPadding: CGFloat = 24
        static let bottomPadding: CGFloat = 24
        static let portraitBottomPaddingWithControls: CGFloat = 48
        static let fullscreenBottomPaddingWithControls: CGFloat = 70
        static let portraitFontSize: CGFloat = 16
        static let fullscreenFontScale: CGFloat = 1.5
        static let backgroundOpacity: Double = 0.67
    }
    static func resolvedBottomPadding(
        controlsVisible: Bool, isFullscreen: Bool, contentBottomInset: CGFloat, extraControlsClearance: CGFloat = 0
    ) -> CGFloat {
        let controlsClearance =
            isFullscreen ? Layout.fullscreenBottomPaddingWithControls : Layout.portraitBottomPaddingWithControls
        let base = controlsVisible
            ? max(Layout.bottomPadding, controlsClearance + max(0, extraControlsClearance)) : Layout.bottomPadding
        return base + max(0, contentBottomInset)
    }
    static func resolvedCaptionScale(for relativeCharacterSize: CGFloat) -> CGFloat {
        guard relativeCharacterSize.isFinite, relativeCharacterSize > 0 else { return 1.0 }
        return min(max(relativeCharacterSize, 0.75), 1.75)
    }
    static func resolvedFontSize(isFullscreen: Bool, relativeCharacterSize: CGFloat) -> CGFloat {
        let base = Layout.portraitFontSize * (isFullscreen ? Layout.fullscreenFontScale : 1)
        return (base * resolvedCaptionScale(for: relativeCharacterSize)).rounded()
    }
}

/// Shared exact caption presentation; host supplies its actual playback clock and visible chrome state.
struct SharedVideoSubtitleCueOverlay:View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var cueState:VideoDetailSubtitleStore.CueState
    let controlsVisible:Bool
    let isFullscreen:Bool
    var contentInsets=EdgeInsets()
    var extraControlsClearance:CGFloat=0
    private var fontSize:CGFloat{
        VideoSubtitleCaptionStyle.resolvedFontSize(isFullscreen:isFullscreen,
            relativeCharacterSize:MACaptionAppearanceGetRelativeCharacterSize(.user,nil))
    }
    private var bottomPadding:CGFloat{
        VideoSubtitleCaptionStyle.resolvedBottomPadding(controlsVisible:controlsVisible,isFullscreen:isFullscreen,
            contentBottomInset:contentInsets.bottom,extraControlsClearance:extraControlsClearance)
    }
    private var horizontalPadding:CGFloat{
        VideoSubtitleCaptionStyle.Layout.horizontalPadding+max(0,max(contentInsets.leading,contentInsets.trailing))
    }
    var body:some View{
        VStack(spacing:0){
            Spacer(minLength:0)
            if let cue=cueState.currentCue{
                Text(cue.content).font(.system(size:fontSize,weight:.semibold)).foregroundStyle(.white)
                    .multilineTextAlignment(.center).lineLimit(3).padding(.horizontal,10).padding(.vertical,5)
                    .background(Color.black.opacity(VideoSubtitleCaptionStyle.Layout.backgroundOpacity),
                        in:RoundedRectangle(cornerRadius:6,style:.continuous))
                    .padding(.horizontal,horizontalPadding).shadow(color:.black.opacity(0.55),radius:3,x:0,y:1)
                    .padding(.bottom,bottomPadding).animation(reduceMotion ? nil : .easeOut(duration:0.2),value:bottomPadding)
            }
        }.allowsHitTesting(false)
    }
}
