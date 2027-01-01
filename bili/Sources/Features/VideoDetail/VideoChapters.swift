import Combine
import Foundation
import SwiftUI
import UIKit

/// The chapter is the flexible control: never squeeze the established
/// playback, quality, danmaku or fullscreen controls to fit a long title.
nonisolated enum VideoChapterBottomPlacementPolicy {
    enum Placement: Equatable {
        case controlsRow(maxWidth: CGFloat)
        case progressRow(maxWidth: CGFloat)

        var progressSlotWidth: CGFloat? {
            if case .progressRow(let width) = self { return width }
            return nil
        }

        func additionalSubtitleClearance(progressRowHeight: CGFloat) -> CGFloat {
            if case .progressRow = self { return max(0, 44 - progressRowHeight) }
            return 0
        }
    }

    static func resolve(availableWidth: CGFloat, reservedWidth: CGFloat, spacing: CGFloat,
        reservedGroups: Int) -> Placement {
        let remaining = max(0, availableWidth - reservedWidth - spacing * CGFloat(reservedGroups + 1))
        if remaining >= 44 {
            return .controlsRow(maxWidth: min(remaining, 144))
        }
        // A very narrow split still gets a chapter control next to its existing
        // progress track; the bottom play/quality/fullscreen row is untouched.
        return .progressRow(maxWidth: min(max(availableWidth * 0.20, 44), 72))
    }
}

struct VideoChapterButton: View {
    static let subtitleClearance: CGFloat = 16
    @Environment(\.playerNativeControlMetrics) private var metrics
    let clock: PlayerPlaybackClock
    let timeline: VideoChapterTimeline
    let maxWidth: CGFloat
    let open: () -> Void
    @State private var currentID: TimeInterval? = nil

    private var title: String {
        let id = currentID ?? timeline.current(at: clock.currentTime)?.id
        return timeline.chapters.first { $0.id == id }?.title ?? "章节"
    }
    var body: some View {
        Button(action: open) {
            Group {
                if maxWidth < 54 {
                    compactIcon
                } else {
                    ViewThatFits(in: .horizontal) {
                        label(title, hugsContent: true)
                        label(title, maxWidth: maxWidth)
                        label(title, maxWidth: maxWidth, showsChevron: false)
                        compactIcon
                    }
                }
            }
            .foregroundStyle(.white)
            .frame(minWidth: metrics.controlHeight, minHeight: metrics.controlHeight)
            .biliPlayerLegibleClearGlass(interactive: true, in: Capsule())
            .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .frame(maxWidth: maxWidth, alignment: .leading)
            .accessibilityLabel("查看章节，\(title)")
            .accessibilityIdentifier("ui.player.chapters.show")
            .onReceive(clock.$currentTime.map { timeline.current(at: $0)?.id }.removeDuplicates()) { id in
                if currentID != id { currentID = id }
            }
    }

    private var compactIcon: some View {
        Image(systemName: "list.bullet.rectangle")
            .font(.system(size: metrics.iconSize, weight: .semibold))
            .frame(width: metrics.controlHeight, height: metrics.controlHeight)
    }

    private func label(_ title: String, maxWidth: CGFloat? = nil, showsChevron: Bool = true, hugsContent: Bool = false) -> some View {
        HStack(spacing: 4) {
            Text(title).lineLimit(1).truncationMode(.tail)
            if showsChevron { Image(systemName: "chevron.right").font(.caption2.bold()).layoutPriority(1) }
        }.font(.footnote.weight(.medium)).padding(.horizontal, 8)
            .fixedSize(horizontal: hugsContent, vertical: false)
            .frame(minWidth: metrics.controlHeight, maxWidth: maxWidth,
                minHeight: metrics.controlHeight, maxHeight: metrics.controlHeight)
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

/// Compatibility no-op host retained while VideoDetailSwiftUIContainer still mounts it.
struct VideoChapterInlinePanelHost: View {
    @ObservedObject var source: VideoDetailSplitColumnOverlayController
    let frame: CGRect
    let bottomInset: CGFloat
    let isAllowed: Bool
    var body: some View { EmptyView() }
}

/// Unified 16:9 chapter thumbnail prioritizing official `chapter.imgURL`,
/// falling back to `videoshot` cropped sprite frame, then clean placeholder.
struct VideoChapterThumbnailView: View {
    private struct VideoShotRequestKey: Hashable {
        let context: PlayerSeekPreviewContext
        let time: TimeInterval
    }
    let chapter: VideoChapterTimeline.Chapter
    let previewContext: PlayerSeekPreviewContext?
    let loadVideoShotFrame: @MainActor (PlayerSeekPreviewContext, TimeInterval) async -> UIImage?
    var fallbackCoverURL: String? = nil
    var iconSize: CGFloat = 16
    @State private var loadedKey: VideoShotRequestKey? = nil
    @State private var videoShotImage: UIImage? = nil

    private var resolution: PlayerChapterThumbnailResolution.Source {
        PlayerChapterThumbnailResolution.resolve(chapter: chapter, hasVideoShotContext: previewContext != nil)
    }

    private var resolvedFallbackCoverURL: URL? {
        PlayerChapterThumbnailResolution.normalizedCoverURL(fallbackCoverURL)
    }

    private var prefersFallbackCover: Bool {
        PlayerChapterThumbnailResolution.prefersFallbackCover(for: chapter, fallbackCoverURL: fallbackCoverURL)
    }

    private var videoShotKey: VideoShotRequestKey? {
        previewContext.map { VideoShotRequestKey(context: $0, time: chapter.start) }
    }

    var body: some View {
        switch resolution {
        case .officialURL(let url):
            CachedRemoteImage(url: url, targetPixelSize: 320, animatesAppearance: false) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                videoShotFallbackView
            }
            .accessibilityHidden(true)
        case .videoShot:
            if prefersFallbackCover, let coverURL = resolvedFallbackCoverURL {
                fallbackCoverImageView(coverURL)
                    .accessibilityHidden(true)
            } else {
                videoShotFallbackView
                    .accessibilityHidden(true)
            }
        case .none:
            if let coverURL = resolvedFallbackCoverURL {
                fallbackCoverImageView(coverURL)
                    .accessibilityHidden(true)
            } else {
                BiliMediaPlaceholder(style: .video, iconSize: iconSize)
                    .accessibilityHidden(true)
            }
        }
    }

    private func fallbackCoverImageView(_ url: URL) -> some View {
        CachedRemoteImage(url: url, targetPixelSize: 480, animatesAppearance: false) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            BiliMediaPlaceholder(style: .video, iconSize: iconSize)
        }
    }

    private var videoShotFallbackView: some View {
        ZStack {
            if let coverURL = resolvedFallbackCoverURL {
                fallbackCoverImageView(coverURL)
            } else {
                BiliMediaPlaceholder(style: .video, iconSize: iconSize)
            }
            if let videoShotImage, loadedKey == videoShotKey, videoShotKey != nil {
                Image(uiImage: videoShotImage).resizable().scaledToFill()
            }
        }
        .task(id: videoShotKey) {
            videoShotImage = nil
            loadedKey = nil
            guard let key = videoShotKey,
                  let frame = await loadVideoShotFrame(key.context, key.time),
                  !Task.isCancelled
            else { return }
            videoShotImage = frame
            loadedKey = key
        }
        .onDisappear {
            videoShotImage = nil
            loadedKey = nil
        }
    }
}

/// Unified native Liquid Glass Chapter & Episode switcher for iPhone & iPad non-fullscreen.
/// Uses `NavigationStack` + `.appNativeSheetRootChrome` + `.applyManagedStackedBelowVideoDetents()`
/// and adapts automatically to 2 columns on wide iPad layouts while never obscuring the 16:9 video.
struct VideoDetailUnifiedChapterEpisodeSheet: View {
    enum Tab: String, CaseIterable, Identifiable {
        case chapters = "章节"
        case episodes = "选集"
        var id: String { rawValue }
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.videoDetailSplitSheetDismiss) private var splitSheetDismiss
    @Environment(\.appThemeTintColor) private var appTintColor
    @Environment(\.appThemeSoftBadgeTextColor) private var softBadgeTextColor
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isSplitPlayerSelectionSheet) private var isSplitPlayerSelectionSheet
    @Environment(\.isSplitPlayerTwoColumnGridEnabled) private var isSplitPlayerTwoColumnGridEnabled
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let clock: PlayerPlaybackClock
    let timeline: VideoChapterTimeline
    let previewContext: PlayerSeekPreviewContext?
    let fallbackCoverURL: String?
    let loadChapterFrame: @MainActor (PlayerSeekPreviewContext, TimeInterval) async -> UIImage?
    var episodeSectionTitle: String = "选集"
    var episodeItems: [VideoDetailCompactSelectionItem] = []
    var episodeSections: [VideoDetailSelectionSection] = []
    let onSelectChapter: (VideoChapterTimeline.Chapter) -> Void
    let onSelectEpisode: (VideoDetailCompactSelectionItem) -> Void
    let onClose: () -> Void

    @State private var activeTab: Tab = .chapters
    @State private var currentChapterID: TimeInterval?
    @State private var searchQuery = ""
    @State private var isReverseOrder = false
    @State private var selectedEpisodeSectionID: String?
    @State private var locateTriggerToken = 0
    @State private var highlightedChapterID: TimeInterval?
    @State private var highlightedEpisodeID: Int?
    @State private var sheetWidth: CGFloat = 0

    init(
        clock: PlayerPlaybackClock,
        timeline: VideoChapterTimeline,
        previewContext: PlayerSeekPreviewContext?,
        fallbackCoverURL: String? = nil,
        loadChapterFrame: @escaping @MainActor (PlayerSeekPreviewContext, TimeInterval) async -> UIImage?,
        episodeSectionTitle: String = "选集",
        episodeItems: [VideoDetailCompactSelectionItem] = [],
        episodeSections: [VideoDetailSelectionSection] = [],
        onSelectChapter: @escaping (VideoChapterTimeline.Chapter) -> Void,
        onSelectEpisode: @escaping (VideoDetailCompactSelectionItem) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.clock = clock
        self.timeline = timeline
        self.previewContext = previewContext
        self.fallbackCoverURL = fallbackCoverURL
        self.loadChapterFrame = loadChapterFrame
        self.episodeSectionTitle = episodeSectionTitle
        self.episodeItems = episodeItems
        self.episodeSections = episodeSections
        self.onSelectChapter = onSelectChapter
        self.onSelectEpisode = onSelectEpisode
        self.onClose = onClose
        _currentChapterID = State(initialValue: timeline.current(at: clock.currentTime)?.id)
    }

    private var hasEpisodes: Bool { episodeItems.count > 1 }

    private var filteredChapters: [VideoChapterTimeline.Chapter] {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return timeline.chapters }
        return timeline.chapters.filter { chapter in
            chapter.title.localizedStandardContains(trimmed)
                || BiliFormatters.timestamp(chapter.start).localizedStandardContains(trimmed)
        }
    }

    private var filteredEpisodes: [VideoDetailCompactSelectionItem] {
        VideoDetailSelectionPresentationPolicy.filterAndOrder(
            items: episodeItems,
            sectionID: selectedEpisodeSectionID,
            query: searchQuery,
            isReverseOrder: isReverseOrder)
    }

    private var activeItemCount: Int {
        activeTab == .chapters ? filteredChapters.count : filteredEpisodes.count
    }

    private var showsSearchBar: Bool {
        let total = activeTab == .chapters ? timeline.chapters.count : episodeItems.count
        return VideoDetailSelectionPresentationPolicy.showsInlineSearch(itemCount: total)
    }

    private var usesTwoColumnGrid: Bool {
        PlayerChapterEpisodeSheetPlacementPolicy.usesTwoColumnGrid(
            sheetWidth: sheetWidth,
            isSplitPlayerSelectionSheet: isSplitPlayerSelectionSheet,
            isSplitPlayerTwoColumnGridEnabled: isSplitPlayerTwoColumnGridEnabled,
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize,
            itemCount: activeItemCount)
    }

    private var hasLocateTarget: Bool {
        switch activeTab {
        case .chapters:
            return currentChapterID != nil
        case .episodes:
            return episodeItems.contains(where: \.isSelected)
        }
    }

    private var navigationTitle: String {
        if hasEpisodes { return "" }
        return VideoDetailSelectionPresentationPolicy.resolvedSheetTitle(
            sectionTitle: "章节", itemCount: timeline.chapters.count)
    }

    private func closeSheet() {
        onClose()
        if let splitSheetDismiss { splitSheetDismiss() } else { dismiss() }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if showsSearchBar {
                    searchFieldBar
                        .padding(.horizontal, 14)
                        .padding(.top, 4)
                        .padding(.bottom, 6)
                }
                if activeTab == .episodes, episodeSections.count >= 2 {
                    episodeSectionStrip
                }
                if activeTab == .chapters {
                    chapterListContent
                } else {
                    episodeListContent
                }
            }
            .scrollContentBackground(.hidden)
            .applyManagedStackedBelowVideoDetents()
            .appNativeSheetRootChrome(
                title: navigationTitle,
                closeAccessibilityIdentifier: "ui.player.chapters.close"
            ) {
                closeSheet()
            } trailing: {
                HStack(spacing: 4) {
                    if hasLocateTarget {
                        locateCurrentButton
                    }
                    if activeTab == .episodes {
                        reverseOrderButton
                    }
                }
            }
            .toolbar {
                if hasEpisodes {
                    ToolbarItem(placement: .principal) {
                        Picker("切换内容", selection: $activeTab) {
                            Text("章节 (\(timeline.chapters.count))").tag(Tab.chapters)
                            Text("\(episodeSectionTitle) (\(episodeItems.count))").tag(Tab.episodes)
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 240)
                        .accessibilityIdentifier("ui.player.chapters.segmented")
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { _, width in
                if abs(sheetWidth - width) > 0.5 { sheetWidth = width }
            }
            .onReceive(clock.$currentTime.map { timeline.current(at: $0)?.id }.removeDuplicates()) { id in
                if currentChapterID != id { currentChapterID = id }
            }
            .onChange(of: activeTab) { _, _ in
                searchQuery = ""
            }
        }
        .accessibilityIdentifier("ui.player.chapters.list")
        .accessibilityAction(.escape) { closeSheet() }
    }

    private var searchFieldBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(activeTab == .chapters ? "搜索章节" : "搜索\(episodeSectionTitle)", text: $searchQuery)
                .textFieldStyle(.plain)
                .font(.subheadline)
                .submitLabel(.search)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier("ui.player.chapters.search")
            if !searchQuery.isEmpty {
                Button {
                    Haptics.light()
                    searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, minHeight: 40)
        .biliRegularGlassEffect(interactive: true, in: Capsule())
    }

    private var locateCurrentButton: some View {
        Button {
            Haptics.light()
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            searchQuery = ""
            selectedEpisodeSectionID = nil
            locateTriggerToken &+= 1
            if activeTab == .chapters, let targetID = currentChapterID {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { highlightedChapterID = targetID }
                Task {
                    try? await Task.sleep(for: .milliseconds(700))
                    guard !Task.isCancelled else { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                        if highlightedChapterID == targetID { highlightedChapterID = nil }
                    }
                }
            } else if activeTab == .episodes, let targetID = episodeItems.first(where: \.isSelected)?.id {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { highlightedEpisodeID = targetID }
                Task {
                    try? await Task.sleep(for: .milliseconds(700))
                    guard !Task.isCancelled else { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                        if highlightedEpisodeID == targetID { highlightedEpisodeID = nil }
                    }
                }
            }
        } label: {
            Label("定位当前", systemImage: "scope")
                .font(.body.weight(.semibold))
        }
        .tint(.primary)
        .foregroundStyle(.primary)
        .accessibilityLabel("定位到当前播放")
        .accessibilityIdentifier("ui.player.chapters.locate")
    }

    private var reverseOrderButton: some View {
        Button {
            UISelectionFeedbackGenerator().selectionChanged()
            if reduceMotion { isReverseOrder.toggle() }
            else { withAnimation(.smooth(duration: 0.2)) { isReverseOrder.toggle() } }
        } label: {
            Label(isReverseOrder ? "正序" : "倒序", systemImage: isReverseOrder ? "arrow.down" : "arrow.up")
                .font(.body.weight(.semibold))
        }
        .tint(.primary)
        .foregroundStyle(.primary)
        .accessibilityLabel(isReverseOrder ? "切换为正序" : "切换为倒序")
        .accessibilityIdentifier("ui.player.chapters.order")
    }

    private var chapterListContent: some View {
        ScrollViewReader { scrollProxy in
            ScrollView {
                if filteredChapters.isEmpty {
                    emptySearchPlaceholder(title: "未找到匹配章节")
                } else if usesTwoColumnGrid {
                    let columns = [
                        GridItem(.flexible(minimum: 150), spacing: 10, alignment: .top),
                        GridItem(.flexible(minimum: 150), spacing: 10, alignment: .top),
                    ]
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 10) {
                        ForEach(filteredChapters) { chapter in
                            chapterCard(chapter, compactGrid: true)
                                .id(chapter.id)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
                    .padding(.bottom, 16)
                } else {
                    LazyVStack(spacing: 4) {
                        ForEach(filteredChapters) { chapter in
                            chapterCard(chapter, compactGrid: false)
                                .id(chapter.id)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 4)
                    .padding(.bottom, 16)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .onAppear {
                if let target = currentChapterID {
                    DispatchQueue.main.async { scrollProxy.scrollTo(target, anchor: .center) }
                }
            }
            .onChange(of: locateTriggerToken) { _, _ in
                if activeTab == .chapters, let target = currentChapterID {
                    if reduceMotion { scrollProxy.scrollTo(target, anchor: .center) }
                    else { withAnimation(.smooth(duration: 0.2)) { scrollProxy.scrollTo(target, anchor: .center) } }
                }
            }
        }
    }

    private func chapterCard(_ chapter: VideoChapterTimeline.Chapter, compactGrid: Bool) -> some View {
        let isCurrent = currentChapterID == chapter.id
        let isHighlighted = highlightedChapterID == chapter.id
        let isAX = dynamicTypeSize.isAccessibilitySize
        let thumbSize: CGSize = compactGrid
            ? CGSize(width: 84, height: 47)
            : VideoDetailSelectionPresentationPolicy.singleColumnCoverSize(isAccessibilitySize: isAX)
        let cardShape = RoundedRectangle(cornerRadius: compactGrid ? 11 : 12, style: .continuous)
        return Button {
            onSelectChapter(chapter)
        } label: {
            HStack(alignment: .center, spacing: compactGrid ? 8 : 10) {
                VideoChapterThumbnailView(
                    chapter: chapter,
                    previewContext: previewContext,
                    loadVideoShotFrame: loadChapterFrame,
                    fallbackCoverURL: fallbackCoverURL,
                    iconSize: compactGrid ? 14 : 16
                )
                .frame(width: thumbSize.width, height: thumbSize.height)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: compactGrid ? 7 : 8, style: .continuous))
                .overlay(alignment: .bottomTrailing) {
                    Text(BiliFormatters.timestamp(chapter.start))
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .padding(3)
                }

                VStack(alignment: .leading, spacing: compactGrid ? 3 : 5) {
                    Text(chapter.title)
                        .appTypography(.videoDetailEntryValue, fallback: (compactGrid ? Font.footnote : Font.subheadline).weight(.medium))
                        .fontWeight(isCurrent ? .semibold : .medium)
                        .foregroundStyle(isCurrent ? softBadgeTextColor : Color.primary)
                        .lineLimit(isAX ? 3 : 2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 6) {
                        if isCurrent {
                            HStack(spacing: 3) {
                                Image(systemName: "waveform")
                                    .font(.caption2.weight(.semibold))
                                    .accessibilityHidden(true)
                                Text("正在播放")
                            }
                        } else {
                            let span = max(0, Int((chapter.end - chapter.start).rounded()))
                            if span > 0 {
                                Text(BiliFormatters.duration(span))
                            }
                        }
                    }
                    .appTypography(.commentMeta, fallback: .caption)
                    .monospacedDigit()
                    .foregroundStyle(isCurrent ? softBadgeTextColor.opacity(0.9) : CommentPalette.secondaryMeta)
                    .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, compactGrid ? 8 : 10)
            .padding(.vertical, compactGrid ? 7 : 8)
            .frame(maxWidth: .infinity, minHeight: compactGrid ? 60 : 68, alignment: .leading)
            .background(
                isCurrent
                    ? appTintColor.opacity(0.12)
                    : (compactGrid ? Color(uiColor: .secondarySystemFill).opacity(0.55) : Color.clear),
                in: cardShape
            )
            .overlay {
                if isHighlighted || isCurrent || compactGrid {
                    cardShape.strokeBorder(
                        isHighlighted
                            ? appTintColor
                            : (isCurrent ? appTintColor.opacity(0.36) : Color.primary.opacity(0.06)),
                        lineWidth: isHighlighted ? 1.5 : (isCurrent ? 1 : 0.5)
                    )
                }
            }
            .contentShape(cardShape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(BiliFormatters.timestamp(chapter.start))，\(chapter.title)")
        .accessibilityValue(isCurrent ? "当前播放" : "")
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .accessibilityIdentifier("ui.player.chapters.item.\(chapter.start)")
    }

    private var episodeSectionStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                episodeSectionPill(id: nil, title: "全部", count: episodeItems.count)
                ForEach(episodeSections) { section in
                    episodeSectionPill(id: section.id, title: section.title, count: section.count)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }

    private func episodeSectionPill(id: String?, title: String, count: Int) -> some View {
        let isSelected = selectedEpisodeSectionID == id
        return Button {
            Haptics.light()
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) { selectedEpisodeSectionID = id }
        } label: {
            HStack(spacing: 4) {
                Text(title).font(.footnote.weight(isSelected ? .semibold : .medium)).lineLimit(1)
                Text("\(count)").font(.caption2.weight(.medium)).monospacedDigit()
                    .foregroundStyle(isSelected ? softBadgeTextColor.opacity(0.85) : .secondary)
            }
            .foregroundStyle(isSelected ? softBadgeTextColor : .primary)
            .padding(.horizontal, 11)
            .frame(minHeight: 32)
            .background(
                isSelected ? appTintColor.opacity(0.13) : Color(uiColor: .tertiarySystemFill),
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
    }

    private var episodeListContent: some View {
        ScrollViewReader { scrollProxy in
            ScrollView {
                if filteredEpisodes.isEmpty {
                    emptySearchPlaceholder(title: "未找到匹配\(episodeSectionTitle)")
                } else if usesTwoColumnGrid {
                    let columns = [
                        GridItem(.flexible(minimum: 150), spacing: 10, alignment: .top),
                        GridItem(.flexible(minimum: 150), spacing: 10, alignment: .top),
                    ]
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 10) {
                        ForEach(filteredEpisodes) { item in
                            episodeRow(item, compactGrid: true)
                                .id(item.id)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
                    .padding(.bottom, 16)
                } else {
                    LazyVStack(spacing: 4) {
                        ForEach(filteredEpisodes) { item in
                            episodeRow(item, compactGrid: false)
                                .id(item.id)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 4)
                    .padding(.bottom, 16)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .onAppear {
                if let target = filteredEpisodes.first(where: \.isSelected)?.id {
                    DispatchQueue.main.async { scrollProxy.scrollTo(target, anchor: .center) }
                }
            }
            .onChange(of: locateTriggerToken) { _, _ in
                if activeTab == .episodes, let target = filteredEpisodes.first(where: \.isSelected)?.id {
                    if reduceMotion { scrollProxy.scrollTo(target, anchor: .center) }
                    else { withAnimation(.smooth(duration: 0.2)) { scrollProxy.scrollTo(target, anchor: .center) } }
                }
            }
        }
    }

    private func episodeRow(_ item: VideoDetailCompactSelectionItem, compactGrid: Bool) -> some View {
        let isHighlighted = highlightedEpisodeID == item.id
        let isAX = dynamicTypeSize.isAccessibilitySize
        let thumbSize: CGSize = compactGrid
            ? CGSize(width: 84, height: 47)
            : VideoDetailSelectionPresentationPolicy.singleColumnCoverSize(isAccessibilitySize: isAX)
        let cardShape = RoundedRectangle(cornerRadius: compactGrid ? 11 : 12, style: .continuous)
        return Button {
            guard item.isSelectable else { return }
            closeSheet()
            if !item.isSelected { onSelectEpisode(item) }
        } label: {
            HStack(alignment: .center, spacing: compactGrid ? 8 : 10) {
                episodeThumbnail(item.coverURLString)
                    .frame(width: thumbSize.width, height: thumbSize.height)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: compactGrid ? 7 : 8, style: .continuous))
                    .overlay(alignment: .bottomTrailing) {
                        if let duration = item.durationText, !duration.isEmpty {
                            Text(duration)
                                .font(.caption2.weight(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Color.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                .padding(3)
                        }
                    }

                VStack(alignment: .leading, spacing: compactGrid ? 3 : 5) {
                    Text(item.displayTitle)
                        .appTypography(.videoDetailEntryValue, fallback: (compactGrid ? Font.footnote : Font.subheadline).weight(.medium))
                        .fontWeight(item.isSelected ? .semibold : .medium)
                        .foregroundStyle(item.isSelected ? softBadgeTextColor : Color.primary)
                        .lineLimit(isAX ? 3 : 2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 6) {
                        if item.isSelected {
                            HStack(spacing: 3) {
                                Image(systemName: "waveform")
                                    .font(.caption2.weight(.semibold))
                                    .accessibilityHidden(true)
                                Text("正在播放")
                            }
                        }
                        if let numberLabel = item.numberLabel, numberLabel != item.displayTitle {
                            Text(numberLabel)
                        }
                    }
                    .appTypography(.commentMeta, fallback: .caption)
                    .monospacedDigit()
                    .foregroundStyle(item.isSelected ? softBadgeTextColor.opacity(0.9) : CommentPalette.secondaryMeta)
                    .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, compactGrid ? 8 : 10)
            .padding(.vertical, compactGrid ? 7 : 8)
            .frame(maxWidth: .infinity, minHeight: compactGrid ? 60 : 68, alignment: .leading)
            .videoSelectionCardSurface(
                isSelected: item.isSelected, isHighlighted: isHighlighted,
                showsUnselectedBorder: compactGrid, cardShape: cardShape,
                appTintColor: appTintColor, selectedOpacity: 0.12,
                unselectedFill: compactGrid ? Color(uiColor: .secondarySystemFill).opacity(0.55) : Color.clear)
        }
        .buttonStyle(.plain)
        .opacity(item.isSelectable ? 1 : 0.55)
        .accessibilityAddTraits(item.isSelected ? .isSelected : [])
        .accessibilityIdentifier("ui.player.chapters.episode.\(item.id)")
    }

    @ViewBuilder private func episodeThumbnail(_ urlString: String?) -> some View {
        if let normalized = urlString?.normalizedBiliURL(), let fallbackURL = URL(string: normalized) {
            let thumbnailURL = URL(string: normalized.biliCoverThumbnailURL(width: 320, height: 180)) ?? fallbackURL
            CachedRemoteImage(
                url: thumbnailURL, fallbackURL: thumbnailURL == fallbackURL ? nil : fallbackURL,
                targetPixelSize: 320, animatesAppearance: false
            ) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                BiliMediaPlaceholder(style: .video, iconSize: 16)
            }
        } else {
            BiliMediaPlaceholder(style: .video, iconSize: 16)
        }
    }

    private func emptySearchPlaceholder(title: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
            if !searchQuery.isEmpty || selectedEpisodeSectionID != nil {
                Button("清除筛选") {
                    Haptics.light()
                    searchQuery = ""
                    selectedEpisodeSectionID = nil
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .tint(.primary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
    }
}
