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
                lines.stroke(.white.opacity(0.55), lineWidth: 3)
                lines.stroke(.black.opacity(0.84), lineWidth: 2)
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

    @MainActor static func applyPresentation(_ layout: Self?, to layers: [CALayer]) {
        let transform = layout?.presentationTransform ?? .identity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layers.forEach { $0.setAffineTransform(transform) }
        CATransaction.commit()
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

/// Pure motion policy for the landscape chapter panel's content-only open/close transition.
/// The opaque column and compositor layer transform remain un-animated to avoid dragging video or danmaku.
nonisolated struct VideoChapterPanelMotion: Equatable, Sendable {
    static let openDuration: TimeInterval = 0.28
    static let closeDuration: TimeInterval = 0.26
    static let travelDistance: CGFloat = 14

    enum Phase: Equatable, Sendable {
        case hidden
        case visible
        case dismissing
    }

    private(set) var phase: Phase = .hidden
    private(set) var generation: UInt64 = 0

    var isDismissing: Bool { phase == .dismissing }

    static func visualProgress(phase: Phase, isRevealed: Bool, reduceMotion: Bool) -> Double {
        if reduceMotion { return phase == .visible ? 1 : 0 }
        return isRevealed ? 1 : 0
    }

    static func offsetX(phase: Phase, isRevealed: Bool, reduceMotion: Bool) -> CGFloat {
        travelDistance * CGFloat(1 - visualProgress(phase: phase, isRevealed: isRevealed, reduceMotion: reduceMotion))
    }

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

/// The opaque column and its compositor layout stay un-animated; only the list content slides and fades.
struct VideoChapterPanelTransition: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let phase: VideoChapterPanelMotion.Phase
    @State private var isRevealed = false

    func body(content: Content) -> some View {
        let progress = VideoChapterPanelMotion.visualProgress(
            phase: phase, isRevealed: isRevealed, reduceMotion: reduceMotion)
        let offsetX = VideoChapterPanelMotion.offsetX(
            phase: phase, isRevealed: isRevealed, reduceMotion: reduceMotion)
        content.offset(x: offsetX).opacity(progress)
            .allowsHitTesting(phase == .visible)
            .task {
                guard phase == .visible else { return }
                if reduceMotion {
                    isRevealed = true
                    return
                }
                await Task.yield()
                guard !Task.isCancelled, phase == .visible else { return }
                withAnimation(.easeOut(duration: VideoChapterPanelMotion.openDuration)) {
                    isRevealed = true
                }
            }
            .onChange(of: phase) { _, next in
                if reduceMotion {
                    isRevealed = next == .visible
                    return
                }
                switch next {
                case .visible:
                    withAnimation(.easeOut(duration: VideoChapterPanelMotion.openDuration)) {
                        isRevealed = true
                    }
                case .dismissing:
                    withAnimation(.easeInOut(duration: VideoChapterPanelMotion.closeDuration)) {
                        isRevealed = false
                    }
                case .hidden:
                    isRevealed = false
                }
            }
    }
}

struct VideoChapterList: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AccessibilityFocusState(for: .voiceOver) private var isHeadingFocused: Bool
    @ObservedObject var clock: PlayerPlaybackClock
    let timeline: VideoChapterTimeline
    let select: (VideoChapterTimeline.Chapter) -> Void
    let close: () -> Void

    var body: some View {
        let currentID = timeline.current(at: clock.currentTime)?.id
        let rowLayout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
        VStack(spacing: 0) {
            HStack {
                Text("章节").font(.headline).accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($isHeadingFocused)
                Spacer()
                Button(action: close) {
                    Image(systemName: "xmark.circle.fill").font(.title2).foregroundStyle(.secondary)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }.accessibilityLabel("关闭章节")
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
        }.accessibilityIdentifier("ui.player.chapters.list").task {
            await Task.yield()
            if !Task.isCancelled { isHeadingFocused = true }
        }.accessibilityAction(.escape) { close() }
    }
}

nonisolated struct VideoChapterPresentationIdentity: Equatable {
    let cid: Int
    let clock: ObjectIdentifier
    let isLandscape: Bool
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
