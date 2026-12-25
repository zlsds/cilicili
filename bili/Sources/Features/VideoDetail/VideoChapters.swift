import Combine
import Foundation
import QuartzCore
import SwiftUI
import UIKit

/// Official segments belong to one part (cid), not the video's page list or SponsorBlock.
@MainActor final class VideoChapterStore: ObservableObject {
    private var cid: Int?
    @Published private var chapters: [VideoChapterTimeline.Chapter] = []

    func reset() {
        cid = nil
        if !chapters.isEmpty { chapters = [] }
    }

    func replace(with points: [VideoViewPoint], forCID cid: Int) {
        self.cid = cid
        var starts = Set<TimeInterval>()
        chapters = points.compactMap { point -> VideoChapterTimeline.Chapter? in
            guard point.type == 2, point.from.isFinite, point.to.isFinite,
                point.from >= 0, point.to > point.from, point.from < Double(Int.max)
            else { return nil }
            let title = point.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, starts.insert(point.from).inserted else { return nil }
            return .init(start: point.from, end: point.to, title: title)
        }.sorted { $0.start < $1.start }
    }

    func timeline(forCID currentCID: Int?, duration: TimeInterval?) -> VideoChapterTimeline? {
        guard let cid, cid == currentCID, let duration, duration.isFinite, duration > 0,
            let first = chapters.first, first.start < duration
        else { return nil }
        // Bilibili rounds chapter endpoints to whole seconds, e.g. 670 for a 669.482 s video.
        var visible: [VideoChapterTimeline.Chapter] = []
        for (index, chapter) in chapters.enumerated() {
            guard chapter.start < duration else { break }
            let nextStart = index + 1 < chapters.count ? chapters[index + 1].start : duration
            visible.append(.init(start: chapter.start, end: min(chapter.end, nextStart, duration), title: chapter.title))
        }
        return VideoChapterTimeline(cid: cid, chapters: visible, duration: duration)
    }
}

nonisolated struct VideoChapterTimeline: Sendable {
    nonisolated struct Chapter: Identifiable, Equatable, Sendable {
        let start, end: TimeInterval
        let title: String
        var id: TimeInterval { start }
    }
    let cid: Int
    let chapters: [Chapter]
    let duration: TimeInterval
    var stops: [Double] { chapters.compactMap { $0.start > 0 ? $0.start / duration : nil } }

    func current(at time: TimeInterval) -> Chapter? {
        chapters.last { $0.start <= time && (time < $0.end || (time == duration && $0.end == duration)) }
    }

    func progress(for chapter: Chapter) -> Double? {
        guard chapters.contains(where: { $0.start == chapter.start && $0.title == chapter.title }),
            chapter.start < duration else { return nil }
        return chapter.start / duration
    }
}

extension EnvironmentValues {
    @Entry var playerChapterStops: [Double] = []
}

/// Overlays only; the original continuous slider owns every gesture and all scrub math.
struct PlayerChapterMarks: View {
    let stops: [Double]
    var isHairline = false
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
                if isHairline {
                    lines.stroke(.white.opacity(0.85), lineWidth: 1.5)
                } else {
                    lines.stroke(.white.opacity(0.55), lineWidth: 3)
                    lines.stroke(.black.opacity(0.84), lineWidth: 2)
                }
            }.allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

nonisolated struct VideoChapterSplitLayout: Equatable {
    let canvasSize: CGSize
    let playerWidth, panelWidth: CGFloat
    let videoFrame: CGRect
    let scale: CGFloat

    static func resolve(size: CGSize, safeArea: UIEdgeInsets) -> Self? {
        guard size.width.isFinite, size.height.isFinite, size.width > size.height, size.height >= 280 else {
            return nil
        }
        let panelWidth = min(max((size.width * 0.37).rounded(), 220), 448)
        let playerWidth = size.width - panelWidth
        let availableWidth = playerWidth - safeArea.left
        let availableHeight = size.height - safeArea.top - safeArea.bottom - 132
        guard availableWidth.isFinite, availableHeight.isFinite, availableWidth >= 300, availableHeight >= 100 else {
            return nil
        }

        // Fit the complete existing drawable, including its original letterbox. Do not infer MPV's actual picture
        // bounds from raw video metadata or resize its render surface; a drawable resize can send an implicit seek.
        let scale = min(availableWidth / size.width, availableHeight / size.height)
        let width = size.width * scale
        let height = size.height * scale
        let frame = CGRect(
            x: safeArea.left + (availableWidth - width) / 2,
            y: safeArea.top + (availableHeight - height) / 2,
            width: width, height: height)
        return Self(canvasSize: size, playerWidth: playerWidth, panelWidth: panelWidth, videoFrame: frame, scale: scale)
    }

    var presentationTransform: CGAffineTransform {
        CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
            tx: videoFrame.midX - canvasSize.width / 2, ty: videoFrame.midY - canvasSize.height / 2)
    }

    func matchesCanvas(_ size: CGSize) -> Bool {
        abs(size.width - canvasSize.width) <= 0.5 && abs(size.height - canvasSize.height) <= 0.5
    }

    func containsPanelPoint(_ point: CGPoint) -> Bool {
        point.x >= playerWidth && point.x <= canvasSize.width && point.y >= 0 && point.y <= canvasSize.height
    }

    @MainActor static func applyPresentation(
        _ layout: Self?, to layers: [CALayer], timing: VideoChapterPanelMotion.Timing? = nil
    ) {
        let target = CATransform3DMakeAffineTransform(layout?.presentationTransform ?? .identity)
        // The live picture is first. Start the snapshot from that same transform even when it was hidden.
        let source = layers.first
        let from = source?.presentation()?.transform ?? source?.transform ?? CATransform3DIdentity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in layers {
            layer.removeAnimation(forKey: VideoChapterPanelMotion.Timing.layerKey)
            layer.transform = target
            if let timing, !CATransform3DEqualToTransform(from, target) {
                let animation = CABasicAnimation(keyPath: "transform")
                animation.fromValue = NSValue(caTransform3D: from)
                animation.toValue = NSValue(caTransform3D: target)
                animation.duration = timing.duration
                animation.timingFunction = timing.mediaTimingFunction
                layer.add(animation, forKey: VideoChapterPanelMotion.Timing.layerKey)
            }
        }
        CATransaction.commit()
    }
}

/// Visual clip for the moving picture; the actual player and controls still use their fixed layout sizes.
struct VideoChapterPictureClip: Shape {
    var width: CGFloat
    var animatableData: CGFloat {
        get { width }
        set { width = newValue }
    }

    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX, y: rect.minY, width: max(0, min(width, rect.width)), height: rect.height))
    }
}

struct VideoChapterButton: View {
    // Timeline header: 44 pt button + existing 8 pt accessory padding + 2 pt stage spacing.
    static let subtitleClearance: CGFloat = 54
    @ObservedObject var clock: PlayerPlaybackClock
    let timeline: VideoChapterTimeline
    let open: () -> Void
    var body: some View {
        let title = timeline.current(at: clock.displayCurrentTime)?.title ?? "章节"
        Button(action: open) {
            ViewThatFits(in: .horizontal) {
                label(title).fixedSize(horizontal: true, vertical: false)
                label(title)
            }
        }.buttonStyle(.plain).frame(maxWidth: 240, alignment: .leading)
            .accessibilityLabel("查看章节，\(title)")
            .accessibilityIdentifier("ui.player.chapters.show")
    }

    private func label(_ title: String) -> some View {
        HStack(spacing: 6) {
            Text(title).lineLimit(1).truncationMode(.tail)
            Image(systemName: "chevron.right").font(.caption2.bold()).layoutPriority(1)
        }.font(.subheadline.weight(.medium)).foregroundStyle(.white)
            .padding(.horizontal, 12).frame(height: 28)
            .biliPlayerLegibleClearGlass(interactive: true, in: Capsule())
            .frame(minHeight: 44).contentShape(Rectangle())
    }
}

/// The sidebar and the picture compositor share a curve. Neither changes the renderer or danmaku bounds.
nonisolated struct VideoChapterPanelMotion: Equatable, Sendable {
    enum Timing: Equatable, Sendable {
        case open
        case close

        static let layerKey = "videoChapterSplit.transform"

        var duration: TimeInterval { self == .open ? 0.32 : 0.30 }

        private var curve: (Double, Double, Double, Double) {
            // Accelerate briefly, then settle; no overshoot across the moving sidebar edge.
            self == .open ? (0.20, 0.72, 0.32, 1) : (0.32, 0, 0.24, 1)
        }

        var swiftUIAnimation: Animation {
            let (x1, y1, x2, y2) = curve
            return .timingCurve(x1, y1, x2, y2, duration: duration)
        }

        var mediaTimingFunction: CAMediaTimingFunction {
            let (x1, y1, x2, y2) = curve
            return CAMediaTimingFunction(controlPoints: Float(x1), Float(y1), Float(x2), Float(y2))
        }
    }

    enum Phase: Equatable, Sendable {
        case hidden
        case visible
        case dismissing
    }

    private(set) var phase: Phase = .hidden
    private(set) var generation: UInt64 = 0

    var isDismissing: Bool { phase == .dismissing }

    mutating func beginOpen() -> UInt64 {
        generation &+= 1
        phase = .visible
        return generation
    }

    /// Returns a dismissal token when an animated close should run, or `nil` when closing immediately or already dismissing.
    mutating func beginClose(animated: Bool, reduceMotion: Bool) -> UInt64? {
        guard phase != .hidden else { return nil }
        if !animated || reduceMotion {
            generation &+= 1
            phase = .hidden
            return nil
        }
        if phase == .dismissing { return nil }
        generation &+= 1
        phase = .dismissing
        return generation
    }

    mutating func finishClose(generation token: UInt64) -> Bool {
        guard phase == .dismissing, generation == token else { return false }
        phase = .hidden
        return true
    }

    mutating func resetImmediate() {
        guard phase != .hidden else { return }
        generation &+= 1
        phase = .hidden
    }
}

struct VideoChapterList: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AccessibilityFocusState(for: .voiceOver) private var isHeadingFocused: Bool
    @State private var currentID: TimeInterval?
    let clock: PlayerPlaybackClock
    let timeline: VideoChapterTimeline
    let select: (VideoChapterTimeline.Chapter) -> Void
    let close: () -> Void

    init(
        clock: PlayerPlaybackClock, timeline: VideoChapterTimeline,
        select: @escaping (VideoChapterTimeline.Chapter) -> Void, close: @escaping () -> Void
    ) {
        self.clock = clock
        self.timeline = timeline
        self.select = select
        self.close = close
        _currentID = State(initialValue: timeline.current(at: clock.currentTime)?.id)
    }

    var body: some View {
        let rowLayout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
        VStack(spacing: 0) {
            HStack {
                Text("章节").font(.headline).accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($isHeadingFocused)
                Spacer()
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 34, height: 34)
                        .biliRegularGlassEffect(interactive: true, in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭章节")
                .accessibilityIdentifier("ui.player.chapters.close")
            }.padding(.leading, 16).padding(.trailing, 6).padding(.top, 8)
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(timeline.chapters) { chapter in
                            let isCurrent = currentID == chapter.id
                            Button { select(chapter) } label: {
                                rowLayout {
                                    Text(BiliFormatters.duration(Int(chapter.start)))
                                        .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                                    Text(chapter.title).font(.body).multilineTextAlignment(.leading)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    if isCurrent { Image(systemName: "waveform").accessibilityHidden(true) }
                                }.padding(.horizontal, 12).padding(.vertical, 10).frame(minHeight: 48)
                                    .background(Color.primary.opacity(isCurrent ? 0.12 : 0),
                                        in: RoundedRectangle(cornerRadius: 12))
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityAddTraits(isCurrent ? .isSelected : [])
                                .id(chapter.id)
                        }
                    }.padding(6)
                }.onAppear {
                    if let currentID { reader.scrollTo(currentID, anchor: .center) }
                }
            }
        }.onReceive(clock.$currentTime.map { timeline.current(at: $0)?.id }.removeDuplicates()) { id in
            // Highlight changes only at chapter boundaries, not at every playback clock tick.
            if currentID != id { currentID = id }
        }.accessibilityIdentifier("ui.player.chapters.list").task {
            await Task.yield()
            if !Task.isCancelled { isHeadingFocused = true }
        }.accessibilityAction(.escape) { close() }
    }
}

nonisolated struct VideoChapterPresentationIdentity: Equatable, Identifiable {
    let cid: Int
    let clock: ObjectIdentifier
    let isLandscape: Bool
    var id: String { "\(cid)-\(isLandscape ? "L" : "P")" }
}

nonisolated enum VideoChapterInlinePanelPolicy {
    static func allowsPresentation(
        height: CGFloat, usesFullscreenLayout: Bool, isRotating: Bool, hasSheet: Bool
    ) -> Bool {
        height >= 132 && !usesFullscreenLayout && !isRotating && !hasSheet
    }
}

struct VideoChapterInlinePanel {
    let id: VideoChapterPresentationIdentity
    let ownerID: ObjectIdentifier
    let content: AnyView
    let close: () -> Void
}

/// Child of the detail page, not the player's independent hosting controller.
/// This view owns only the panel's actual below-player rectangle. No modal or scrim.
struct VideoChapterInlinePanelHost: View {
    @ObservedObject var source: VideoDetailSplitColumnOverlayController
    let frame: CGRect
    let bottomInset: CGFloat
    let isAllowed: Bool

    var body: some View {
        Group {
            if isAllowed, let panel = source.chapterInlinePanel {
                panel.content
                    .padding(.bottom, bottomInset)
                    .frame(width: frame.width, height: frame.height)
                    .background(Color(uiColor: .systemBackground))
                    .contentShape(Rectangle()).clipped()
                    .position(x: frame.midX, y: frame.midY)
            }
        }.onChange(of: isAllowed, initial: true) { _, _ in dismissIfUnavailable() }
            .onChange(of: source.chapterInlinePanel?.id) { _, _ in dismissIfUnavailable() }
    }

    private func dismissIfUnavailable() {
        if !isAllowed { source.chapterInlinePanel?.close() }
    }
}
